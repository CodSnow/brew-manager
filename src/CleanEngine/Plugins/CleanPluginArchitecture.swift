import Foundation

// MARK: - CleanPluginArchitecture.swift：插件协议 + 模板基类 + 优先级去重 + 责任链门禁

/// 所有扫描插件共享的不可变执行上下文（消除多插件重复构建应用索引与 libproc 快照）
struct ScanExecutionContext {
    let homeReal: String
    let userLibReal: String
    let installedApps: InstalledAppIndex
    let runtime: FastRuntimeActivitySnapshot
    let legacyRuntime: RuntimeActivitySnapshot
    let brewSnapshot: ScanSnapshot?
    let includeDownloads: Bool
    let workspaceRoots: [String]
    let token: ScanCancellationToken
}

/// 插件发现的标准化目标（附带插件来源、优先级与自定义执行元数据）
struct DiscoveredCleanTarget {
    let pluginId: String
    let priority: Int
    let canonicalPath: String           // 实解析路径（用于跨插件优先级去重与父子包含仲裁）
    var item: CleanCategoryItem
    var topLevelChildren: [TopLevelChildMetric] = []
    var metadata: [String: String] = [:]
}

/// 统一清理插件协议（Strategy + Plugin）
protocol CleanDiscoveryPlugin: AnyObject {
    var id: String { get }
    var displayName: String { get }
    /// 优先级越高越优先抢占路径：特化应用插件 800–950 > 公共深度插件 200–400 > 通用兜底插件 100
    var priority: Int { get }
    var category: String { get }

    func discover(context: ScanExecutionContext) -> [DiscoveredCleanTarget]

    /// 自定义 CLI 执行钩子（文件系统类插件使用默认 false，统一交由骨架保留隔离区执行器处理）
    func executeCustomTarget(
        _ target: DiscoveredCleanTarget,
        batch: inout CleanTransactionBatch,
        liveRuntime: FastRuntimeActivitySnapshot,
        onLine: @escaping (String) -> Void
    ) -> Bool
}

extension CleanDiscoveryPlugin {
    func executeCustomTarget(
        _ target: DiscoveredCleanTarget,
        batch: inout CleanTransactionBatch,
        liveRuntime: FastRuntimeActivitySnapshot,
        onLine: @escaping (String) -> Void
    ) -> Bool {
        return false
    }
}

/// 跨插件路径去重与父子包含仲裁器：
/// 确保高优先级特化插件（如 Telegram / 微信 / Adobe）抢占深层子目录后，
/// 低优先级公共插件不会重复收录同一路径或其父/子目录造成体积双算。
final class PathDeduplicationGuard {
    private let lock = NSLock()
    private var claimedPaths: [String] = [] // 已按优先级降序抢占的实解析路径（小写）

    func tryClaim(_ rawPath: String) -> Bool {
        guard !rawPath.isEmpty else { return true }
        let norm = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path.lowercased()
        let normSlash = norm.hasSuffix("/") ? norm : norm + "/"

        lock.lock()
        defer { lock.unlock() }
        for existing in claimedPaths {
            let existSlash = existing.hasSuffix("/") ? existing : existing + "/"
            if norm == existing || norm.hasPrefix(existSlash) || existing.hasPrefix(normSlash) {
                return false
            }
        }
        claimedPaths.append(norm)
        return true
    }
}

// MARK: - 责任链模式（Chain of Responsibility）：可组合、可单测的六重安全门禁流水线

struct SafetyGateVerdict {
    let passed: Bool
    let skipReason: String?
    static let allow = SafetyGateVerdict(passed: true, skipReason: nil)
    static func block(_ reason: String) -> SafetyGateVerdict {
        SafetyGateVerdict(passed: false, skipReason: reason)
    }
}

protocol SafetyGate {
    var name: String { get }
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict
}

struct FilesystemFlagGate: SafetyGate {
    let name = "FilesystemFlagGate"
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        guard !item.path.isEmpty, item.cleanKind != "plugin-custom-exec" else { return .allow }
        if FileManager.default.fileExists(atPath: item.path),
           CleanSafetyGuard.shared.isDangerousFileObject(item.path) {
            return .block("含危险文件系统标志（软链/云占位符/不可变/Socket）")
        }
        return .allow
    }
}

struct MountedImageGate: SafetyGate {
    let name = "MountedImageGate"
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        item.isMountedImage ? .block("磁盘映像挂载中（已锁定）") : .allow
    }
}

struct OpenHandleAndDangerGate: SafetyGate {
    let name = "OpenHandleAndDangerGate"
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        item.hasOpenFileHandle ? .block(item.skipReason ?? "进程正在读写句柄或含危险对象") : .allow
    }
}

struct RuntimeProcessGate: SafetyGate {
    let name = "RuntimeProcessGate"
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        item.isRunning == true ? .block("应用/后台进程运行中") : .allow
    }
}

struct StrictTier0PolicyGate: SafetyGate {
    let name = "StrictTier0PolicyGate"
    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        guard item.tier == 0 else {
            return .block(item.skipReason ?? (item.tier == 1 ? "按需深度清理（不默认勾选）" : "高敏感项（需人工核对）"))
        }
        guard item.cleanKind == "skeleton-leaf-clean" || item.cleanKind == "trash-file" else {
            return .block("非自动推荐执行类型")
        }
        return .allow
    }
}

struct LeafCooldownAndMinSizeGate: SafetyGate {
    let name = "LeafCooldownAndMinSizeGate"
    let minRecommendBytes: Int64

    func evaluate(item: CleanCategoryItem, now: Double) -> SafetyGateVerdict {
        guard let leafMtime = item.latestLeafModifiedAt ?? item.modifiedAt else {
            return .block("无法确认叶文件活跃时间（保守跳过）")
        }
        if (now - leafMtime) < item.cooldownSeconds {
            let hours = max(1, Int(item.cooldownSeconds / 3600))
            return .block("\(hours)h 内有叶文件写入")
        }
        if item.size < minRecommendBytes {
            return .block("体积较小 (<1MB)")
        }
        return .allow
    }
}

/// 统一责任链安全裁决器（Fail-Closed：必须串行通过全部闸门才允许 recommended = true）
final class SafetyGatePipeline {
    static let standard = SafetyGatePipeline(gates: [
        FilesystemFlagGate(),
        MountedImageGate(),
        OpenHandleAndDangerGate(),
        RuntimeProcessGate(),
        StrictTier0PolicyGate(),
        LeafCooldownAndMinSizeGate(minRecommendBytes: CleanCore.minTier0RecommendBytes)
    ])

    let gates: [SafetyGate]

    init(gates: [SafetyGate]) {
        self.gates = gates
    }

    func apply(to items: inout [CleanCategoryItem], now: Double = Date().timeIntervalSince1970) {
        for i in items.indices {
            var item = items[i]
            let sizeMB = Double(max(0, item.size)) / (1024.0 * 1024.0)
            let sizeScore = min(log10(sizeMB + 1.0) / log10(2049.0), 1.0) * 60.0
            let effectiveMtime = item.latestLeafModifiedAt ?? item.modifiedAt
            let ageDays = effectiveMtime.map { max(0.0, (now - $0) / 86400.0) } ?? 0.0
            let ageScore = min(ageDays / 30.0, 1.0) * 40.0
            item.score = (sizeScore + ageScore).rounded()

            var allPassed = true
            var blockReason: String? = nil
            for gate in gates {
                let verdict = gate.evaluate(item: item, now: now)
                if !verdict.passed {
                    allPassed = false
                    blockReason = verdict.skipReason
                    break
                }
            }

            item.recommended = allPassed
            item.defaultChecked = allPassed
            item.skipReason = allPassed ? nil : blockReason
            items[i] = item
        }
    }
}

// MARK: - 模板方法模式（Template Method）：文件系统类清理插件公共基类

struct FilesystemCandidateSpec {
    let id: String
    let category: String
    let name: String
    let detail: String
    let path: String
    let tier: Int
    let cleanKind: String
    let cooldown: TimeInterval
    let appId: String?
    let appName: String?
    let displayGroup: String?
    let bundlePath: String?
    let extraProcs: Set<String>
    let minSize: Int64
    let subType: String
}

/// 所有目录/文件清理插件的公共抽象基类
class BaseFilesystemCleanPlugin: CleanDiscoveryPlugin {
    let id: String
    let displayName: String
    let priority: Int
    let category: String

    init(id: String, displayName: String, priority: Int, category: String) {
        self.id = id
        self.displayName = displayName
        self.priority = priority
        self.category = category
    }

    func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        return []
    }

    final func discover(context: ScanExecutionContext) -> [DiscoveredCleanTarget] {
        let specs = locateCandidates(context: context)
        guard !specs.isEmpty else { return [] }

        let lock = NSLock()
        var output: [DiscoveredCleanTarget] = []
        let guarder = CleanSafetyGuard.shared
        let engine = UnifiedFastSearchEngine.shared

        let tasks: [() -> Void] = specs.map { spec in
            return {
                guard !context.token.isCancelled else { return }
                let cleanPath = URL(fileURLWithPath: spec.path).standardizedFileURL.path
                guard FileManager.default.fileExists(atPath: cleanPath),
                      guarder.isSafeCleanPath(cleanPath),
                      !guarder.isDangerousFileObject(cleanPath) else { return }

                let scanRes = engine.measureDirectory(
                    at: cleanPath,
                    token: context.token,
                    collectTopLevelChildren: (spec.cleanKind != "trash-file")
                )
                guard !scanRes.wasCancelled, scanRes.totalAllocatedSize >= spec.minSize else { return }

                let isOpenFD = context.runtime.hasOpenHandleFast(under: cleanPath)
                let hasActiveWAL = (spec.category == "browser" || spec.category == "apps")
                    && guarder.hasActiveSQLiteWAL(in: cleanPath, withinSeconds: 120)
                let isMounted = (spec.category == "downloads") && context.runtime.mountedImagePaths.contains(cleanPath.lowercased())
                let isPortableApp = (spec.category == "downloads") && cleanPath.lowercased().hasSuffix(".app")
                let isRunning = guarder.isAppOrToolRunning(
                    appId: spec.appId,
                    bundlePath: spec.bundlePath,
                    itemPath: cleanPath,
                    extraProcessNames: spec.extraProcs,
                    runtime: context.legacyRuntime
                )
                let topMod = (try? URL(fileURLWithPath: cleanPath).resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate?.timeIntervalSince1970

                let skipReason: String?
                if isMounted {
                    skipReason = "磁盘映像正在挂载中（已锁定）"
                } else if isPortableApp && isRunning {
                    skipReason = "便携应用正在运行中"
                } else if scanRes.containsSocketOrDataless {
                    skipReason = "含活跃 Socket 或云占位符"
                } else if scanRes.hitScanLimit {
                    skipReason = "目录过大（保守跳过自动推荐）"
                } else {
                    skipReason = nil
                }

                var item = CleanCategoryItem(
                    id: spec.id,
                    category: spec.category,
                    name: spec.name,
                    detail: spec.detail,
                    path: cleanPath,
                    size: scanRes.totalAllocatedSize,
                    safety: spec.tier == 0 ? "safe" : (spec.tier == 1 ? "review" : "caution"),
                    tier: spec.tier,
                    defaultChecked: false,
                    cleanKind: spec.cleanKind,
                    extraFormulae: [],
                    subType: spec.subType,
                    recommended: false,
                    modifiedAt: topMod,
                    latestLeafModifiedAt: scanRes.hitScanLimit ? Date().timeIntervalSince1970 : (scanRes.latestLeafModifiedAt ?? topMod),
                    cooldownSeconds: spec.cooldown,
                    appId: spec.appId,
                    appName: spec.appName,
                    displayGroup: spec.displayGroup,
                    isRunning: isRunning,
                    hasOpenFileHandle: isOpenFD || hasActiveWAL || scanRes.containsSocketOrDataless || scanRes.hitScanLimit,
                    isMountedImage: isMounted,
                    canQuitAndClean: !isPortableApp && (spec.bundlePath != nil || (spec.appId?.contains(".") == true)),
                    score: 0,
                    skipReason: skipReason,
                    appIcon: CleanCore.cachedAppIconIfPresent(forBundlePath: spec.bundlePath)
                )
                if item.category == "downloads" && isMounted {
                    item.detail = "⚠ 当前已挂载，请先在访达推出该磁盘映像"
                }

                let realPath = URL(fileURLWithPath: cleanPath).resolvingSymlinksInPath().path
                let discovered = DiscoveredCleanTarget(
                    pluginId: self.id,
                    priority: self.priority,
                    canonicalPath: realPath,
                    item: item,
                    topLevelChildren: scanRes.topLevelChildren
                )
                lock.lock()
                output.append(discovered)
                lock.unlock()
            }
        }

        SharedScanPool.shared.runAll(tasks, token: context.token)
        return output
    }
}
