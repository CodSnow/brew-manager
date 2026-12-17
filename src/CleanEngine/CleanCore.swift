import Foundation
import AppKit
import Darwin

/// 综合垃圾与缓存清理核心（四级安全分层 + 六重闸门 + 骨架保留叶清理 + 事务隔离区）
final class CleanCore {

    static let shared = CleanCore()

    private let fm = FileManager.default
    private let core = BrewCore.shared
    private let guarder = CleanSafetyGuard.shared
    private let quarantine = CleanQuarantineManager.shared

    private let stateQueue = DispatchQueue(label: "com.brewmanager.cleancore.state")
    private var lastItemsById: [String: CleanCategoryItem] = [:]
    private var lastChildrenByParentId: [String: [String: CleanChildItem]] = [:]
    private var lastBundlePathByItemId: [String: String] = [:]
    private var lastBundlePathByAppId: [String: String] = [:]
    private static let iconCacheLock = NSLock()
    private static var iconCacheByBundlePath: [String: String] = [:]

    /// 仅读取内存图标缓存，绝不在扫描热路径中同步触发 NSWorkspace / PNG 渲染
    static func cachedAppIconIfPresent(forBundlePath bundlePath: String?) -> String? {
        guard let bp = bundlePath, !bp.isEmpty else { return nil }
        iconCacheLock.lock()
        let hit = iconCacheByBundlePath[bp]
        iconCacheLock.unlock()
        guard let hit, !hit.isEmpty else { return nil }
        return hit
    }

    /// 异步/按需批量解析缺失的应用图标（48px PNG，按 bundlePath 去重并单次主线程切换）
    func resolveMissingIcons(appIds: [String]) -> [String: String] {
        var bpByAppId: [String: String] = [:]
        stateQueue.sync {
            for aid in appIds {
                if let bp = self.lastBundlePathByAppId[aid], !bp.isEmpty {
                    bpByAppId[aid] = bp
                }
            }
        }
        guard !bpByAppId.isEmpty else { return [:] }

        var result: [String: String] = [:]
        var missingPaths: [String] = []
        Self.iconCacheLock.lock()
        for (aid, bp) in bpByAppId {
            if let hit = Self.iconCacheByBundlePath[bp] {
                if !hit.isEmpty { result[aid] = hit }
            } else {
                missingPaths.append(bp)
            }
        }
        Self.iconCacheLock.unlock()

        if !missingPaths.isEmpty {
            let rendered = Scanner.iconDataURLs(forAppPaths: missingPaths, size: 48)
            Self.iconCacheLock.lock()
            for bp in Set(missingPaths) {
                Self.iconCacheByBundlePath[bp] = rendered[bp] ?? ""
            }
            Self.iconCacheLock.unlock()
            for (aid, bp) in bpByAppId where result[aid] == nil {
                if let url = rendered[bp], !url.isEmpty {
                    result[aid] = url
                }
            }
        }
        return result
    }

    // 分级冷却期常量（秒）
    static let tier0CacheCooldown: TimeInterval = 72 * 3600       // 72 小时
    static let tier1LogCooldown: TimeInterval = 14 * 86400        // 14 天
    static let brewDownloadCooldown: TimeInterval = 30 * 86400    // 30 天
    static let minTier0RecommendBytes: Int64 = 1024 * 1024        // 1 MB

    private init() {}

    // MARK: - 扫描入口

    func scan(brewSnapshot: ScanSnapshot?) -> CleanScanOverview {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let userLib = "\(home)/Library"

        let installedApps = guarder.discoverInstalledApps(home: home)
        let runtime = guarder.captureRuntimeSnapshot(includeMountedImages: true, checkSpotlight: true)

        var items: [CleanCategoryItem] = []
        var bundlePathsById: [String: String] = [:]
        var brewSkipped: [String] = []
        var coveredPaths = Set<String>()

        func registerDirItem(
            id: String,
            category: String,
            name: String,
            detail: String,
            path: String,
            tier: Int,
            cleanKind: String = "skeleton-leaf-clean",
            cooldown: TimeInterval = CleanCore.tier0CacheCooldown,
            appId: String? = nil,
            appName: String? = nil,
            displayGroup: String? = nil,
            bundlePath: String? = nil,
            extraProcs: Set<String> = [],
            minSize: Int64 = 1,
            subType: String = ""
        ) {
            let cleanPath = URL(fileURLWithPath: path).standardizedFileURL.path
            let lowerPath = cleanPath.lowercased()
            guard !coveredPaths.contains(lowerPath) else { return }
            guard fm.fileExists(atPath: cleanPath),
                  guarder.isSafeCleanPath(cleanPath),
                  !guarder.isDangerousFileObject(cleanPath) else { return }

            let metrics = guarder.inspectDirectoryMetrics(at: cleanPath)
            guard metrics.totalSize >= minSize else { return }
            coveredPaths.insert(lowerPath)

            let topMod = itemTopModifiedAt(cleanPath)
            let isOpenFD = runtime.hasOpenHandle(under: cleanPath)
            let isRunning = guarder.isAppOrToolRunning(
                appId: appId,
                bundlePath: bundlePath,
                itemPath: cleanPath,
                extraProcessNames: extraProcs,
                runtime: runtime
            )
            let safetyLabel = (tier == 0) ? "safe" : (tier == 1 ? "review" : "caution")

            var item = CleanCategoryItem(
                id: id,
                category: category,
                name: name,
                detail: detail,
                path: cleanPath,
                size: metrics.totalSize,
                safety: safetyLabel,
                tier: tier,
                defaultChecked: false,
                cleanKind: cleanKind,
                extraFormulae: [],
                subType: subType,
                recommended: false,
                modifiedAt: topMod,
                latestLeafModifiedAt: metrics.latestLeafModifiedAt ?? topMod,
                cooldownSeconds: cooldown,
                appId: appId,
                appName: appName,
                displayGroup: displayGroup,
                isRunning: isRunning,
                hasOpenFileHandle: isOpenFD || metrics.containsSocketOrDataless || metrics.hitScanLimit,
                isMountedImage: false,
                canQuitAndClean: (bundlePath != nil || (appId?.contains(".") == true)),
                score: 0,
                skipReason: metrics.containsSocketOrDataless
                    ? "含活跃 Socket 或云占位符"
                    : (metrics.hitScanLimit ? "目录过大（保守跳过自动推荐）" : nil)
            )
            if metrics.hitScanLimit {
                item.latestLeafModifiedAt = Date().timeIntervalSince1970
            }
            if let bp = bundlePath {
                bundlePathsById[id] = bp
            }
            items.append(item)
        }

        // 1. Homebrew 拆分：Tier 0 过期下载归档 / Tier 1 旧版 Cellar 与全部缓存 / Tier 2 孤立依赖
        if core.isInstalled {
            let preview = ActionRunner.shared.previewCleanup(snapshot: brewSnapshot)
            brewSkipped = preview.skippedFormulae

            let downloadsCache = core.downloadsCacheDir
            if fm.fileExists(atPath: downloadsCache) {
                let (oldBytes, latestOldMtime) = measureExpiredBrewDownloads(at: downloadsCache, cooldown: Self.brewDownloadCooldown)
                if oldBytes >= Self.minTier0RecommendBytes {
                    items.append(CleanCategoryItem(
                        id: "brew:downloads-old",
                        category: "brew",
                        name: "Homebrew 过期下载归档（>30 天）",
                        detail: "仅清理 30 天前已下载的压缩包缓存，绝不触碰 Cellar 旧版本与依赖树，100% 可撤销",
                        path: downloadsCache,
                        size: oldBytes,
                        safety: "safe",
                        tier: 0,
                        defaultChecked: false,
                        cleanKind: "skeleton-leaf-clean",
                        extraFormulae: [],
                        subType: "brew-downloads",
                        recommended: false,
                        modifiedAt: latestOldMtime,
                        latestLeafModifiedAt: latestOldMtime,
                        cooldownSeconds: Self.brewDownloadCooldown,
                        appId: "homebrew",
                        appName: "Homebrew",
                        displayGroup: nil,
                        isRunning: runtime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil),
                        hasOpenFileHandle: runtime.hasOpenHandle(under: downloadsCache),
                        isMountedImage: false,
                        canQuitAndClean: false,
                        score: 0,
                        skipReason: nil
                    ))
                }
            }

            let reclaimable = ActionRunner.parseCleanupReclaimableBytes(preview.cleanupOutput)
            let totalBrewCache = Scanner.directorySize(core.cacheDir)

            if reclaimable > 0 {
                items.append(CleanCategoryItem(
                    id: "brew:cleanup",
                    category: "brew",
                    name: "Homebrew 旧版本 Cellar 与过期缓存",
                    detail: "执行 HOMEBREW_NO_AUTOREMOVE=1 brew cleanup；清理旧版 Cellar 不可逆，可能影响指向旧路径的 Python venv",
                    path: core.cacheDir,
                    size: reclaimable,
                    safety: "review",
                    tier: 1,
                    defaultChecked: false,
                    cleanKind: "brew-cleanup",
                    extraFormulae: [],
                    subType: "",
                    recommended: false,
                    modifiedAt: nil,
                    latestLeafModifiedAt: nil,
                    cooldownSeconds: 0,
                    appId: "homebrew",
                    appName: "Homebrew",
                    displayGroup: nil,
                    isRunning: runtime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil),
                    hasOpenFileHandle: false,
                    isMountedImage: false,
                    canQuitAndClean: false,
                    score: 0,
                    skipReason: "涉及旧版 Cellar（需按需勾选）"
                ))
            }

            if totalBrewCache > reclaimable {
                items.append(CleanCategoryItem(
                    id: "brew:cleanup-all",
                    category: "brew",
                    name: "Homebrew 全部下载缓存 (--prune=all)",
                    detail: "连同近期已安装软件的安装包缓存一并清空（离线重装需重新下载）",
                    path: core.cacheDir,
                    size: totalBrewCache,
                    safety: "review",
                    tier: 1,
                    defaultChecked: false,
                    cleanKind: "brew-cleanup-all",
                    extraFormulae: [],
                    subType: "",
                    recommended: false,
                    modifiedAt: itemTopModifiedAt(core.cacheDir),
                    latestLeafModifiedAt: nil,
                    cooldownSeconds: 0,
                    appId: "homebrew",
                    appName: "Homebrew",
                    displayGroup: nil,
                    isRunning: runtime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil),
                    hasOpenFileHandle: false,
                    isMountedImage: false,
                    canQuitAndClean: false,
                    score: 0,
                    skipReason: "需按需手动勾选"
                ))
            }

            if !preview.autoremoveFormulae.isEmpty {
                items.append(CleanCategoryItem(
                    id: "brew:autoremove",
                    category: "brew",
                    name: "Homebrew 孤立依赖（\(preview.autoremoveFormulae.count) 个）",
                    detail: "⚠ 不可逆卸载，请核对是否被外部脚本或虚拟环境引用：" + preview.autoremoveFormulae.prefix(8).joined(separator: "、")
                        + (preview.autoremoveFormulae.count > 8 ? " 等" : ""),
                    path: "",
                    size: preview.autoremoveSize,
                    safety: "caution",
                    tier: 2,
                    defaultChecked: false,
                    cleanKind: "brew-autoremove",
                    extraFormulae: preview.autoremoveFormulae,
                    subType: "",
                    recommended: false,
                    modifiedAt: nil,
                    latestLeafModifiedAt: nil,
                    cooldownSeconds: 0,
                    appId: "homebrew",
                    appName: "Homebrew",
                    displayGroup: nil,
                    isRunning: runtime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil),
                    hasOpenFileHandle: false,
                    isMountedImage: false,
                    canQuitAndClean: false,
                    score: 0,
                    skipReason: "高敏感依赖移除（需人工核对）"
                ))
            }
        }

        // 2. 主流非 Safari 浏览器纯 HTTP 缓存（Tier 0 候选，强制骨架保留叶清理）
        for spec in CleanSafetyGuard.tier0BrowserSpecs {
            let full = "\(userLib)/\(spec.relPath)"
            let idInfo = guarder.resolveAppIdentity(for: spec.appId, installed: installedApps)
            registerDirItem(
                id: spec.id,
                category: "apps",
                name: spec.name,
                detail: "仅清理过期网页与图片缓存叶文件，保留目录骨架、书签、密码与登录态",
                path: full,
                tier: 0,
                cleanKind: "skeleton-leaf-clean",
                cooldown: Self.tier0CacheCooldown,
                appId: spec.appId,
                appName: spec.appName,
                bundlePath: idInfo.bundlePath
            )
        }

        // 3. 微信 / 企业微信高敏感数据（Tier 2，严格叶目录去重，消除父子目录重叠双算）
        Self.collectWeChatAndWeComLeafData(userLib: userLib) { id, appId, appName, name, detail, path in
            let idInfo = guarder.resolveAppIdentity(for: appId, installed: installedApps)
            registerDirItem(
                id: id,
                category: "apps",
                name: name,
                detail: detail,
                path: path,
                tier: 2,
                cleanKind: "skeleton-leaf-clean",
                cooldown: 0,
                appId: appId,
                appName: appName,
                bundlePath: idInfo.bundlePath
            )
        }

        // 4. 全应用缓存、沙盒、Application Support、WebKit 与窗口状态（严格四级分流）
        coveredPaths.insert(URL(fileURLWithPath: core.cacheDir).standardizedFileURL.path.lowercased())
        coveredPaths.insert("\(userLib)/Caches/google".lowercased())
        coveredPaths.insert("\(userLib)/Caches/pip".lowercased())
        coveredPaths.insert("\(userLib)/Caches/jetbrains".lowercased())

        collectJetBrainsCaches(userLib: userLib, installedApps: installedApps) { cand in
            registerDirItem(
                id: cand.id, category: cand.category, name: cand.name, detail: cand.detail,
                path: cand.path, tier: cand.tier, cleanKind: cand.cleanKind,
                cooldown: cand.cooldown, appId: cand.appId, appName: cand.appName,
                displayGroup: cand.displayGroup, bundlePath: cand.bundlePath,
                extraProcs: cand.extraProcs, minSize: cand.minSize, subType: cand.subType
            )
        }

        collectCategorizedAppCaches(
            userLib: userLib,
            installedApps: installedApps,
            runtime: runtime,
            register: registerDirItem
        )

        // 5. 开发缓存（Xcode DerivedData 按项目展开 + 绑定进程检测；pip 绑定进程检测）→ Tier 1
        let derivedRoot = "\(userLib)/Developer/Xcode/DerivedData"
        if let projects = try? fm.contentsOfDirectory(atPath: derivedRoot) {
            for proj in projects where !proj.hasPrefix(".") && proj != "ModuleCache.noindex" {
                let full = (derivedRoot as NSString).appendingPathComponent(proj)
                registerDirItem(
                    id: "sys:xcode-derived:\(proj)",
                    category: "system",
                    name: "Xcode 编译缓存 · \(proj)",
                    detail: "按项目清理可再生构建产物（含 SourcePackages 依赖检出，离线重建耗时）",
                    path: full,
                    tier: 1,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: Self.tier0CacheCooldown,
                    appId: "com.apple.dt.Xcode",
                    appName: "Xcode",
                    displayGroup: "Xcode 编译缓存 (DerivedData)",
                    extraProcs: ["xcode", "xcodebuild", "sourcekitservice", "swift-frontend", "clang"],
                    minSize: 1024 * 1024
                )
            }
        }

        registerDirItem(
            id: "sys:pip",
            category: "system",
            name: "pip 下载缓存",
            detail: "Python pip 安装包本地缓存（重装需重新拉取 PyPI）",
            path: "\(userLib)/Caches/pip",
            tier: 1,
            cleanKind: "skeleton-leaf-clean",
            cooldown: Self.tier0CacheCooldown,
            appId: "dev:pip",
            appName: "Python pip",
            extraProcs: ["pip", "pip3", "python", "python3"],
            minSize: 1024 * 1024
        )

        // 6. ~/Library/Logs（Tier 1，排除 BrewManager 自身与 com.apple.*，保留每个应用真实 appId）
        let logsRoot = "\(userLib)/Logs"
        if let logEntries = try? fm.contentsOfDirectory(atPath: logsRoot) {
            for entry in logEntries where !guarder.isHardBlacklistedName(entry) {
                let full = URL(fileURLWithPath: (logsRoot as NSString).appendingPathComponent(entry)).standardizedFileURL.path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !guarder.isDangerousFileObject(full) else { continue }
                let identity = guarder.resolveAppIdentity(for: entry, installed: installedApps)
                let label = identity.appName.lowercased() == entry.lowercased()
                    ? "\(entry) 历史日志"
                    : "\(identity.appName) (\(entry)) 历史日志"
                registerDirItem(
                    id: "sys:log:\(entry)",
                    category: "system",
                    name: label,
                    detail: isDir.boolValue
                        ? "仅清理超过 14 天的历史日志叶文件，永久保留目录骨架 (~/Library/Logs/\(entry))"
                        : "运行日志文件 (~/Library/Logs/\(entry))",
                    path: full,
                    tier: 1,
                    cleanKind: isDir.boolValue ? "skeleton-leaf-clean" : "trash-file",
                    cooldown: Self.tier1LogCooldown,
                    appId: identity.appId,
                    appName: identity.appName,
                    displayGroup: "用户应用运行日志 (~/Library/Logs)",
                    bundlePath: identity.bundlePath,
                    minSize: 100 * 1024
                )
            }
        }

        // 7. 下载文件夹（~/Downloads）：全部归为 Tier 2（永不自动勾选），已挂载 DMG/ISO 自动锁定
        collectDownloadsItems(
            home: home,
            runtime: runtime,
            into: &items
        )

        // 8. 统一运行 Fail-Closed 推荐引擎
        applyRecommendationEngine(to: &items)

        // 9. 线程安全更新状态快照
        let itemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        stateQueue.sync {
            self.lastItemsById = itemMap
            self.lastChildrenByParentId.removeAll()
            self.lastBundlePathByItemId = bundlePathsById
        }

        let totalSafe = items.filter { $0.tier == 0 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let totalReview = items.filter { $0.tier == 1 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let totalCaution = items.filter { $0.tier == 2 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let qSummary = quarantine.summary()

        return CleanScanOverview(
            items: items,
            brewSkipped: brewSkipped,
            totalSafeSize: totalSafe,
            totalReviewSize: totalReview,
            totalCautionSize: totalCaution,
            quarantineSize: qSummary.totalSize,
            quarantineBatchCount: qSummary.activeBatchCount,
            expiredQuarantineCount: qSummary.expiredBatchCount,
            hasFullDiskAccess: quarantine.hasTrashDirectAccess(),
            permissionDeniedCount: 0,
            permissionDeniedPaths: [],
            datalessFileCount: 0,
            sharedCloneBytes: 0,
            downloadsIncluded: true,
            scanDurationMs: 0,
            scanGeneration: 0
        )
    }

    // MARK: - 分级扫描实现细节

    private func measureExpiredBrewDownloads(at dirPath: String, cooldown: TimeInterval) -> (Int64, Double?) {
        guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { return (0, nil) }
        let now = Date().timeIntervalSince1970
        var total: Int64 = 0
        var latest: Double? = nil
        for name in entries where !name.hasPrefix(".") && !name.hasSuffix(".incomplete") {
            let full = (dirPath as NSString).appendingPathComponent(name)
            guard !guarder.isDangerousFileObject(full) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            let vals = try? URL(fileURLWithPath: full).resourceValues(forKeys: [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            guard let mtime = vals?.contentModificationDate?.timeIntervalSince1970,
                  (now - mtime) >= cooldown else { continue }
            let sz = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
            total += sz
            if latest == nil || mtime > latest! { latest = mtime }
        }
        return (total, latest)
    }

    /// 微信与企业微信去重扫描：仅收录互不重叠的叶数据目录，杜绝父子目录双算与联删冲突
    static func collectWeChatAndWeComLeafData(
        userLib: String,
        add: (_ id: String, _ appId: String, _ appName: String, _ name: String, _ detail: String, _ path: String) -> Void
    ) {
        let fm = FileManager.default
        let engine = UnifiedFastSearchEngine.shared
        let wxId = "com.tencent.xinwechat"
        let wxName = "微信 (WeChat)"
        let wecomId = "com.tencent.weworkmac"
        let wecomName = "企业微信 (WeCom)"

        let wechatAppSup = "\(userLib)/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat"
        for verEntry in engine.listImmediateSubdirectories(at: wechatAppSup) {
            for acctEntry in engine.listImmediateSubdirectories(at: verEntry.path) where acctEntry.name.count >= 8 {
                let acct = acctEntry.name
                let acctPath = acctEntry.path
                let shortAcct = String(acct.prefix(6))
                let targets: [(sub: String, name: String, detail: String)] = [
                    ("Message/MessageTemp", "微信 (\(shortAcct)) 自动下载与临时媒体", "含群聊自动下载的图片、视频与文件，请展开人工核对（不动聊天数据库）"),
                    ("Backup", "微信 (\(shortAcct)) 手机聊天备份", "⚠ 本地备份的手机微信聊天记录，删除后不可恢复")
                ]
                for t in targets {
                    let p = (acctPath as NSString).appendingPathComponent(t.sub)
                    if fm.fileExists(atPath: p) {
                        add("social:wx3:\(acct):\(t.sub)", wxId, wxName, t.name, t.detail, p)
                    }
                }
            }
        }

        let xwechatRoot = "\(userLib)/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
        for acctEntry in engine.listImmediateSubdirectories(at: xwechatRoot) {
            let acct = acctEntry.name
            let acctPath = acctEntry.path
            let targets: [(sub: String, name: String, detail: String)] = [
                ("msg/file", "微信 (\(acct)) 自动下载与接收文件", "接收与自动下载的各类文件，请展开逐项核对"),
                ("msg/attach", "微信 (\(acct)) 图片与视频附件", "聊天中自动下载的图片、视频与缩略图"),
                ("cache", "微信 (\(acct)) 账号临时缓存", "该账号下的本地临时缓存")
            ]
            for t in targets {
                let p = (acctPath as NSString).appendingPathComponent(t.sub)
                if fm.fileExists(atPath: p) {
                    add("social:wx4:\(acct):\(t.sub)", wxId, wxName, t.name, t.detail, p)
                }
            }
        }

        let wecomProfiles = "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Documents/Profiles"
        for profEntry in engine.listImmediateSubdirectories(at: wecomProfiles) {
            let prof = profEntry.name
            let profPath = profEntry.path
            let shortProf = String(prof.prefix(8))
            let targets: [(sub: String, name: String, detail: String)] = [
                ("Caches/Files", "企业微信 (\(shortProf)) 自动下载与接收文件", "聊天中自动下载的文件与文档，请展开核对"),
                ("Caches/Images", "企业微信 (\(shortProf)) 聊天图片缓存", "会话自动下载的图片缓存")
            ]
            for t in targets {
                let p = (profPath as NSString).appendingPathComponent(t.sub)
                if fm.fileExists(atPath: p) {
                    add("social:wecom:\(prof):\(t.sub)", wecomId, wecomName, t.name, t.detail, p)
                }
            }
        }
    }

    private func collectCategorizedAppCaches(
        userLib: String,
        installedApps: InstalledAppIndex,
        runtime: RuntimeActivitySnapshot,
        register: (
            _ id: String, _ category: String, _ name: String, _ detail: String,
            _ path: String, _ tier: Int, _ cleanKind: String, _ cooldown: TimeInterval,
            _ appId: String?, _ appName: String?, _ displayGroup: String?,
            _ bundlePath: String?, _ extraProcs: Set<String>, _ minSize: Int64, _ subType: String
        ) -> Void
    ) {
        // A. ~/Library/Application Support/<AppFolder>（严格按 Tier 0 / Tier 1 / Tier 2 分流）
        let appSupportRoot = "\(userLib)/Application Support"
        if let folders = try? fm.contentsOfDirectory(atPath: appSupportRoot) {
            for folder in folders where !guarder.isHardBlacklistedName(folder) {
                let folderPath = (appSupportRoot as NSString).appendingPathComponent(folder)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue else { continue }
                let identity = guarder.resolveAppIdentity(for: folder, installed: installedApps)

                for sub in CleanSafetyGuard.tier0ElectronCacheSubdirs {
                    let subPath = (folderPath as NSString).appendingPathComponent(sub)
                    guard fm.fileExists(atPath: subPath) else { continue }
                    let targetTier = identity.matchedInstalled ? 0 : 1
                    register(
                        "app:appsup:t0:\(folder):\(sub)", "apps",
                        "\(identity.appName) \(sub)",
                        "纯可再生渲染/字节码缓存，仅清理过期叶文件并保留目录骨架 (\(folder)/\(sub))",
                        subPath, targetTier, "skeleton-leaf-clean", Self.tier0CacheCooldown,
                        identity.appId, identity.appName, nil, identity.bundlePath, [], 256 * 1024, ""
                    )
                }

                for sub in CleanSafetyGuard.tier1AppSupportSubdirs {
                    let subPath = (folderPath as NSString).appendingPathComponent(sub)
                    guard fm.fileExists(atPath: subPath) else { continue }
                    let extra: Set<String> = sub.hasPrefix("Crashpad") ? ["crashpad_handler", "chrome_crashpad_handler"] : []
                    register(
                        "app:appsup:t1:\(folder):\(sub)", "apps",
                        "\(identity.appName) \(sub)",
                        "仅清理超过 14 天的历史叶文件，永久保留目录骨架，需退出应用后清理 (\(folder)/\(sub))",
                        subPath, 1, "skeleton-leaf-clean", Self.tier1LogCooldown,
                        identity.appId, identity.appName, nil, identity.bundlePath, extra, 256 * 1024, ""
                    )
                }

                for sub in CleanSafetyGuard.tier2SensitiveAppSupportSubdirs {
                    let subPath = (folderPath as NSString).appendingPathComponent(sub)
                    guard fm.fileExists(atPath: subPath) else { continue }
                    register(
                        "app:appsup:t2:\(folder):\(sub)", "apps",
                        "\(identity.appName) \(sub)（含网页状态）",
                        "⚠ 可能包含内嵌登录态、离线存储或插件 WebView 数据，清理后需重新登录 (\(folder)/\(sub))",
                        subPath, 2, "skeleton-leaf-clean", 0,
                        identity.appId, identity.appName, nil, identity.bundlePath, [], 512 * 1024, ""
                    )
                }
            }
        }

        // B. ~/Library/Caches/<entry>
        let cachesRoot = "\(userLib)/Caches"
        if let entries = try? fm.contentsOfDirectory(atPath: cachesRoot) {
            for entry in entries where !guarder.isHardBlacklistedName(entry) {
                let full = (cachesRoot as NSString).appendingPathComponent(entry)
                let identity = guarder.resolveAppIdentity(for: entry, installed: installedApps)
                let isHighCost = guarder.isHighCostDevCache(entry)

                let looksReverseDNS = entry.contains(".") && !entry.hasPrefix(".")
                let isVerifiedOrphan = runtime.spotlightHealthy
                    && looksReverseDNS
                    && !identity.matchedInstalled
                    && !installedApps.allBundleIds.contains(entry.lowercased())
                    && !isHighCost
                    && !runtime.hasOpenHandle(under: full)

                let tier = isVerifiedOrphan ? 0 : 1
                let detail = isVerifiedOrphan
                    ? "已卸载应用遗留的孤儿缓存 (~/Library/Caches/\(entry))，可安全移入隔离区"
                    : (isHighCost
                        ? "开发工具/高重建成本缓存 (~/Library/Caches/\(entry))，按需手动清理"
                        : "第三方应用本地缓存，仅清理过期叶文件并保留目录骨架 (~/Library/Caches/\(entry))")

                register(
                    "app:cache:\(entry)", "apps",
                    isVerifiedOrphan ? "\(identity.appName) 孤儿缓存" : "\(identity.appName) 本地缓存",
                    detail, full, tier, "skeleton-leaf-clean", Self.tier0CacheCooldown,
                    identity.appId, identity.appName, nil, identity.bundlePath, [], 256 * 1024, ""
                )
            }
        }

        // C. ~/Library/Containers/<bundleId>/Data/Library/Caches 与 Data/tmp → 全部 Tier 1
        let containersRoot = "\(userLib)/Containers"
        if let containers = try? fm.contentsOfDirectory(atPath: containersRoot) {
            for bid in containers where !guarder.isHardBlacklistedName(bid) {
                let identity = guarder.resolveAppIdentity(for: bid, installed: installedApps)
                let base = (containersRoot as NSString).appendingPathComponent(bid)
                register(
                    "app:container-cache:\(bid)", "apps",
                    "\(identity.appName) 沙盒缓存",
                    "仅清理沙盒 Caches 内部过期叶文件，保留 containermanagerd 目录骨架",
                    "\(base)/Data/Library/Caches", 1, "skeleton-leaf-clean", Self.tier0CacheCooldown,
                    identity.appId, identity.appName, nil, identity.bundlePath, [], 256 * 1024, ""
                )
                register(
                    "app:container-tmp:\(bid)", "apps",
                    "\(identity.appName) 沙盒临时文件",
                    "仅清理过期普通临时文件，自动跳过活跃 Socket 与单实例锁文件",
                    "\(base)/Data/tmp", 1, "skeleton-leaf-clean", Self.tier0CacheCooldown,
                    identity.appId, identity.appName, nil, identity.bundlePath, [], 256 * 1024, ""
                )
            }
        }

        // D. ~/Library/WebKit/<bundleId> → 全部降级为 Tier 2
        let webkitRoot = "\(userLib)/WebKit"
        if let entries = try? fm.contentsOfDirectory(atPath: webkitRoot) {
            for entry in entries where !guarder.isHardBlacklistedName(entry) {
                let full = (webkitRoot as NSString).appendingPathComponent(entry)
                let identity = guarder.resolveAppIdentity(for: entry, installed: installedApps)
                register(
                    "app:webkit:\(entry)", "apps",
                    "\(identity.appName) WebKit 站点数据",
                    "⚠ 包含 WKWebView LocalStorage、IndexedDB 与登录态，删除可能导致账号退出",
                    full, 2, "skeleton-leaf-clean", 0,
                    identity.appId, identity.appName, nil, identity.bundlePath, [], 256 * 1024, ""
                )
            }
        }

        // E. ~/Library/Saved Application State/<bundleId>.savedState → 全部降级为 Tier 1
        let savedStateRoot = "\(userLib)/Saved Application State"
        if let entries = try? fm.contentsOfDirectory(atPath: savedStateRoot) {
            for entry in entries where entry.hasSuffix(".savedState") {
                let rawBid = String(entry.dropLast(".savedState".count))
                guard !guarder.isHardBlacklistedName(rawBid) else { continue }
                let full = (savedStateRoot as NSString).appendingPathComponent(entry)
                let identity = guarder.resolveAppIdentity(for: rawBid, installed: installedApps)
                register(
                    "app:savedstate:\(rawBid)", "apps",
                    "\(identity.appName) 窗口恢复状态",
                    "清除后应用下次打开不会恢复上次的标签页与窗口位置（需按需手动勾选）",
                    full, 1, "skeleton-leaf-clean", Self.tier0CacheCooldown,
                    identity.appId, identity.appName, nil, identity.bundlePath, [], 100 * 1024, ""
                )
            }
        }
    }

    private static let downloadInstallerExts: Set<String> = ["dmg", "pkg", "iso", "xip", "app"]
    private static let downloadArchiveExts: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "rar", "7z"]
    private static let downloadMediaExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "mp4", "mov", "mkv", "avi", "mp3", "wav", "flac", "m4a"]
    private static let downloadDocExts: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "csv", "json", "xml", "html", "log"]

    static func classifyDownloadSubType(entry: String, isDir: Bool) -> (subType: String, kindLabel: String) {
        let ext = (entry as NSString).pathExtension.lowercased()
        if downloadInstallerExts.contains(ext) {
            return ("installer", "安装包/磁盘映像")
        } else if isDir {
            return ("folder", "文件夹")
        } else if downloadArchiveExts.contains(ext) {
            return ("archive", "压缩包")
        } else if downloadMediaExts.contains(ext) {
            return ("media", "图片/音视频")
        } else if downloadDocExts.contains(ext) {
            return ("document", "文档")
        } else {
            return ("other", ext.isEmpty ? "其他文件" : "\(ext.uppercased()) 文件")
        }
    }

    private func collectDownloadsItems(
        home: String,
        runtime: RuntimeActivitySnapshot,
        into items: inout [CleanCategoryItem]
    ) {
        let downloadsDir = "\(home)/Downloads"
        guard let dlEntries = try? fm.contentsOfDirectory(atPath: downloadsDir) else { return }

        for entry in dlEntries where !entry.hasPrefix(".") {
            let full = (downloadsDir as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !guarder.isDangerousFileObject(full) else { continue }

            let ext = (entry as NSString).pathExtension.lowercased()
            let metrics = guarder.inspectDirectoryMetrics(at: full)
            let realLower = URL(fileURLWithPath: full).resolvingSymlinksInPath().path.lowercased()
            let isMounted = runtime.mountedImagePaths.contains(realLower)
                || runtime.mountedImagePaths.contains(full.lowercased())
            let isRunningPortableApp = (ext == "app") && runtime.hasRunningExecutable(matchingTokens: [], bundlePath: full)

            let (subType, kindLabel) = Self.classifyDownloadSubType(entry: entry, isDir: isDir.boolValue)

            let skipReason: String
            if isMounted {
                skipReason = "磁盘映像正在挂载中（已锁定）"
            } else if isRunningPortableApp {
                skipReason = "便携应用正在运行（已锁定）"
            } else {
                skipReason = "人工核对"
            }

            items.append(CleanCategoryItem(
                id: "dl:\(entry)",
                category: "downloads",
                name: entry,
                detail: isMounted ? "⚠ 当前已挂载，请先在访达推出该磁盘映像" : "下载文件夹 · \(kindLabel)（个人文件，绝不自动推荐）",
                path: full,
                size: metrics.totalSize,
                safety: "caution",
                tier: 2,
                defaultChecked: false,
                cleanKind: isDir.boolValue ? "trash-dir" : "trash-file",
                extraFormulae: [],
                subType: subType,
                recommended: false,
                modifiedAt: itemTopModifiedAt(full),
                latestLeafModifiedAt: metrics.latestLeafModifiedAt,
                cooldownSeconds: 0,
                appId: nil,
                appName: nil,
                displayGroup: nil,
                isRunning: isRunningPortableApp,
                hasOpenFileHandle: runtime.hasOpenHandle(under: full),
                isMountedImage: isMounted,
                canQuitAndClean: false,
                score: 0,
                skipReason: skipReason
            ))
        }
    }

    // MARK: - Fail-Closed 推荐引擎（仅 Tier 0 且全通过 6 重闸门才可自动推荐）

    func applyRecommendationEngine(to items: inout [CleanCategoryItem]) {
        SafetyGatePipeline.standard.apply(to: &items)
    }

    // MARK: - 展开目录子项（线程安全）

    func listChildren(parentId: String) -> [CleanChildItem] {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let parent: CleanCategoryItem? = stateQueue.sync { lastItemsById[parentId] }
        guard let parent,
              (parent.cleanKind == "skeleton-leaf-clean" || parent.cleanKind == "trash-dir"),
              guarder.isSafeCleanPath(parent.path),
              let entries = try? fm.contentsOfDirectory(atPath: parent.path) else {
            return []
        }

        let runtime = guarder.captureRuntimeSnapshot(includeMountedImages: false, checkSpotlight: false)
        var children: [CleanChildItem] = []
        var byPath: [String: CleanChildItem] = [:]

        for entry in entries where entry != ".DS_Store" {
            let full = URL(fileURLWithPath: (parent.path as NSString).appendingPathComponent(entry)).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            let isDanger = guarder.isDangerousFileObject(full)
            let isOpen = runtime.hasOpenHandle(under: full)
            let metrics = isDanger
                ? DirectoryMetrics(totalSize: 0, latestLeafModifiedAt: nil, leafFileCount: 0, containsSocketOrDataless: true, hitScanLimit: false)
                : guarder.inspectDirectoryMetrics(at: full)

            let child = CleanChildItem(
                id: full,
                name: entry,
                path: full,
                size: metrics.totalSize,
                isDir: isDir.boolValue,
                modifiedAt: itemTopModifiedAt(full),
                latestLeafModifiedAt: metrics.latestLeafModifiedAt,
                hasOpenFileHandle: isOpen,
                isProtectedObject: isDanger,
                skipReason: isDanger ? "软链/Socket/云占位符（已锁定）" : (isOpen ? "正在被进程占用" : nil)
            )
            children.append(child)
            byPath[full] = child
        }

        stateQueue.sync {
            self.lastChildrenByParentId[parentId] = byPath
        }
        return children.sorted { $0.size > $1.size }
    }

    // MARK: - 运行中应用前置预检与安全退出引导

    func precheckRunningApps(for targetIds: [String]) -> [CleanPrecheckRunningApp] {
        let itemsSnapshot: [CleanCategoryItem] = stateQueue.sync {
            targetIds.compactMap { lastItemsById[$0] }
        }
        let runtime = guarder.captureRuntimeSnapshot(includeMountedImages: false, checkSpotlight: false)
        let runningApps: [NSRunningApplication] = Thread.isMainThread
            ? NSWorkspace.shared.runningApplications
            : DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }

        var grouped: [String: CleanPrecheckRunningApp] = [:]
        for item in itemsSnapshot {
            guard let aid = item.appId?.lowercased(), !aid.isEmpty else { continue }
            let matched = runningApps.filter { app in
                guard let bid = app.bundleIdentifier?.lowercased() else { return false }
                return bid == aid || bid.hasPrefix(aid + ".")
            }
            let hasFD = !item.path.isEmpty && runtime.hasOpenHandle(under: item.path)
            guard !matched.isEmpty || hasFD else { continue }

            let bid = matched.first?.bundleIdentifier ?? item.appId ?? aid
            let pids = matched.map { $0.processIdentifier }
            if var existing = grouped[aid] {
                existing.affectedItemIds.append(item.id)
                grouped[aid] = existing
            } else {
                grouped[aid] = CleanPrecheckRunningApp(
                    appId: aid,
                    appName: item.appName ?? aid,
                    bundleId: bid,
                    pids: pids,
                    affectedItemIds: [item.id],
                    canGracefullyQuit: !matched.isEmpty
                )
            }
        }
        return Array(grouped.values).sorted { $0.appName < $1.appName }
    }

    func gracefullyQuitApps(bundleIds: [String], timeout: TimeInterval = 5.0) -> [String: Bool] {
        let targets = Set(bundleIds.map { $0.lowercased() })
        let collectAndTerminate: () -> [NSRunningApplication] = {
            let apps = NSWorkspace.shared.runningApplications.filter { app in
                guard let bid = app.bundleIdentifier?.lowercased() else { return false }
                return targets.contains(bid) || targets.contains(where: { bid.hasPrefix($0 + ".") })
            }
            for app in apps { _ = app.terminate() }
            return apps
        }
        let matched: [NSRunningApplication] = Thread.isMainThread
            ? collectAndTerminate()
            : DispatchQueue.main.sync(execute: collectAndTerminate)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && matched.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.15)
        }

        var result: [String: Bool] = [:]
        for bid in bundleIds {
            let lower = bid.lowercased()
            let stillAlive = matched.contains {
                guard let b = $0.bundleIdentifier?.lowercased() else { return false }
                return (b == lower || b.hasPrefix(lower + ".")) && !$0.isTerminated
            }
            result[bid] = !stillAlive
        }
        return result
    }

    // MARK: - 执行清理（全局互斥锁 + 闸门 6 TOCTOU 二次复检 + 骨架保留 + 隔离区落盘）

    struct CleanTarget {
        var id: String
        var childPaths: [String]?
    }

    func cleanSelected(
        targets: [CleanTarget],
        brewSnapshot: ScanSnapshot?,
        storageMode: CleanStorageMode = .quarantine,
        runningPolicy: String = "skip",
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32, String?) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1, nil)
            return
        }

        let snapshotPair: ([(CleanCategoryItem, [String]?)], [String: String]) = stateQueue.sync {
            let valid = targets.compactMap { t -> (CleanCategoryItem, [String]?)? in
                guard let item = lastItemsById[t.id] else { return nil }
                return (item, t.childPaths)
            }
            return (valid, lastBundlePathByItemId)
        }

        let validTargets = snapshotPair.0
        let bundlePathsById = snapshotPair.1

        guard !validTargets.isEmpty else {
            ActionRunner.shared.releaseLock()
            onLine("未选择任何清理项目")
            completion(0, nil)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ActionRunner.shared.releaseLock() }

            if runningPolicy == "quitAndClean" {
                let runningList = self.precheckRunningApps(for: validTargets.map { $0.0.id })
                let quittable = runningList.filter { $0.canGracefullyQuit }.map { $0.bundleId }
                if !quittable.isEmpty {
                    onLine("正在安全退出运行中的应用（\(quittable.joined(separator: "、"))）…")
                    let quitResults = self.gracefullyQuitApps(bundleIds: quittable, timeout: 6.0)
                    for (bid, ok) in quitResults {
                        onLine(ok ? "✓ 已安全退出：\(bid)" : "⚠ 应用未能在超时内退出，将自动跳过其缓存：\(bid)")
                    }
                }
            }

            let liveFastRuntime = self.guarder.captureFastRuntimeSnapshot(
                includeMountedImages: true,
                checkSpotlight: false,
                forceRefresh: true
            )
            let liveRuntime = liveFastRuntime.toLegacySnapshot()

            var execContext = CleanExecutionContext(
                batch: self.quarantine.beginBatch(storageMode: storageMode),
                storageMode: storageMode,
                brewSnapshot: brewSnapshot,
                liveFastRuntime: liveFastRuntime,
                liveRuntime: liveRuntime,
                bundlePathsById: bundlePathsById,
                childrenByParentId: [:],
                onLine: onLine
            )
            var failed = 0

            for (item, childPaths) in validTargets {
                let allowedChildren: [String: CleanChildItem] = self.stateQueue.sync {
                    self.lastChildrenByParentId[item.id] ?? [:]
                }
                var itemCtx = CleanExecutionContext(
                    batch: execContext.batch,
                    storageMode: execContext.storageMode,
                    brewSnapshot: execContext.brewSnapshot,
                    liveFastRuntime: execContext.liveFastRuntime,
                    liveRuntime: execContext.liveRuntime,
                    bundlePathsById: execContext.bundlePathsById,
                    childrenByParentId: allowedChildren,
                    onLine: execContext.onLine
                )
                let ok = CleanExecutorDispatcher.shared.execute(item: item, childPaths: childPaths, context: &itemCtx)
                execContext.batch = itemCtx.batch
                if !ok { failed += 1 }
            }

            var batch = execContext.batch

            let modeHint = (storageMode == .quarantine)
                ? "已安全移入隔离区（可在「恢复中心」免权限一键撤销；清空隔离区后释放物理磁盘空间）"
                : "已移入系统废纸篓"
            batch.summary = "共处理 \(batch.items.count) 项文件" + (batch.brewRemovedFormulae.isEmpty ? "" : "，卸载 \(batch.brewRemovedFormulae.count) 个 Brew 依赖")
            self.quarantine.commitBatch(batch)

            if !batch.items.isEmpty {
                onLine("ℹ 批次号：\(batch.batchId) · \(modeHint)")
            }

            // 清理完成后立即同步失效涉及路径的 FSEvents 体积缓存，消除 500ms 防抖窗口期竞态
            var affectedPaths: [String] = []
            for (item, childPaths) in validTargets {
                if !item.path.isEmpty { affectedPaths.append(item.path) }
                if let childPaths { affectedPaths.append(contentsOf: childPaths) }
                if item.cleanKind.hasPrefix("brew-") {
                    affectedPaths.append(contentsOf: [self.core.cellar, self.core.caskroom, self.core.cacheDir])
                }
            }
            CleanScanCache.shared.invalidatePaths(affectedPaths)

            completion(failed == 0 ? 0 : 1, batch.batchId)
        }
    }

    func cleanDirectoryPreservingSkeleton(
        item: CleanCategoryItem,
        batchId: String,
        storageMode: CleanStorageMode,
        runtime: RuntimeActivitySnapshot,
        onLine: @escaping (String) -> Void
    ) -> (staged: [CleanTransactionItem], failedCount: Int) {
        guard guarder.isSafeCleanPath(item.path), !guarder.isDangerousFileObject(item.path) else {
            onLine("⚠ 安全拦截：目录未通过路径防火墙 \(item.path)")
            return ([], 1)
        }

        let rootURL = URL(fileURLWithPath: item.path).standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return ([], 0)
        }

        let now = Date().timeIntervalSince1970
        let enforceCooldown = (item.tier == 0 || item.id.contains(":log:") || item.id.contains(":logs") || item.id == "brew:downloads-old")
        var staged: [CleanTransactionItem] = []
        var failed = 0
        var skippedRecent = 0

        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if name == ".DS_Store" || name == "SingletonLock" || name == "SingletonSocket" || name == "SingletonCookie" {
                continue
            }
            if item.id == "brew:downloads-old" && name.hasSuffix(".incomplete") {
                continue
            }
            if guarder.isDangerousFileObject(fileURL.path) {
                enumerator.skipDescendants()
                continue
            }

            let vals = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            if vals?.isDirectory == true {
                continue
            }

            if runtime.hasOpenHandle(under: fileURL.path) {
                skippedRecent += 1
                continue
            }

            if enforceCooldown && item.cooldownSeconds > 0 {
                if let mtime = vals?.contentModificationDate?.timeIntervalSince1970,
                   (now - mtime) < item.cooldownSeconds {
                    skippedRecent += 1
                    continue
                }
            }

            guard guarder.isSafeCleanPath(fileURL.path) else { continue }
            let sz = Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
            do {
                let tx = try quarantine.stageEntry(
                    batchId: batchId,
                    originalPath: fileURL.path,
                    itemId: item.id,
                    appId: item.appId,
                    appName: item.appName,
                    category: item.category,
                    size: sz,
                    storageMode: storageMode
                )
                staged.append(tx)
            } catch {
                failed += 1
                onLine("✗ 隔离叶文件失败 \(fileURL.path)：\(error.localizedDescription)")
            }
        }

        let totalBytes = staged.reduce(Int64(0)) { $0 + $1.size }
        if !staged.isEmpty {
            let pretty = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            let skipNote = skippedRecent > 0 ? "（已自动保护 \(skippedRecent) 个活跃/近期文件并保留目录骨架）" : "（已保留目录骨架）"
            onLine("✓ \(item.name)：已安全隔离 \(staged.count) 个过期叶文件（\(pretty)）\(skipNote)")
            appendCleanAuditLog(batchId: batchId, id: item.id, path: item.path, stored: batchId, size: totalBytes, status: "skeleton-staged:\(staged.count)")
        } else if skippedRecent > 0 {
            onLine("· \(item.name)：目录内 \(skippedRecent) 个文件均在保护冷却期或占用中，已全部保留")
        }

        return (staged, failed)
    }

    // MARK: - 辅助工具

    private func itemTopModifiedAt(_ path: String) -> Double? {
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey])
        return (v?.contentModificationDate ?? v?.addedToDirectoryDate ?? v?.creationDate)?.timeIntervalSince1970
    }

    func appendCleanAuditLog(batchId: String, id: String, path: String, stored: String, size: Int64, status: String) {
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/BrewManager")
        try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logFile = (logDir as NSString).appendingPathComponent("clean-audit.log")
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] batch=\(batchId) status=\(status) id=\(id) size=\(size) path=\(path) stored=\(stored)\n"
        guard let data = line.data(using: .utf8) else { return }
        if fm.fileExists(atPath: logFile), let fh = FileHandle(forWritingAtPath: logFile) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: logFile), options: .atomic)
        }
    }

    /// 供扩展写入受 stateQueue 保护的私有状态字典的内部桥接方法
    fileprivate func commitScanSnapshot(items: [CleanCategoryItem], bundlePathsById: [String: String]) {
        let itemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        stateQueue.sync {
            self.lastItemsById = itemMap
            self.lastChildrenByParentId.removeAll()
            self.lastBundlePathByItemId = bundlePathsById
        }
    }

    fileprivate func registerCachedChildren(parentId: String, children: [CleanChildItem]) {
        let map = Dictionary(uniqueKeysWithValues: children.map { ($0.id, $0) })
        stateQueue.sync {
            self.lastChildrenByParentId[parentId] = map
        }
    }

    struct CleanPartialRefreshResult: Codable {
        var updatedItems: [CleanCategoryItem]
        var removedIds: [String]
        var childrenByParentId: [String: [CleanChildItem]]
        var totalSafeSize: Int64
        var totalReviewSize: Int64
        var totalCautionSize: Int64
        var quarantineSize: Int64
        var quarantineBatchCount: Int
        var expiredQuarantineCount: Int
    }

    /// 局部精准刷新指定的清理条目：仅重扫受影响路径，不重扫其余未变动应用与系统目录
    func refreshItems(ids: [String], expandedIds: [String] = []) -> CleanPartialRefreshResult {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

        let (existingItems, bundlePathsById): ([CleanCategoryItem], [String: String]) = stateQueue.sync {
            let list = ids.compactMap { self.lastItemsById[$0] }
            return (list, self.lastBundlePathByItemId)
        }

        let hasDownloads = existingItems.contains { $0.category == "downloads" }
        let fastRuntime = guarder.captureFastRuntimeSnapshot(
            includeMountedImages: hasDownloads,
            checkSpotlight: false,
            forceRefresh: true
        )
        let legacyRuntime = fastRuntime.toLegacySnapshot()
        let expandedSet = Set(expandedIds)

        var updatedItems: [CleanCategoryItem] = []
        var removedIds: [String] = []
        var topChildrenUpdates: [String: [TopLevelChildMetric]] = [:]

        for oldItem in existingItems {
            if !oldItem.path.isEmpty {
                CleanScanCache.shared.invalidatePaths([oldItem.path])
            }

            if oldItem.id == "brew:downloads-old" {
                let (expiredBytes, expiredLatestMtime) = measureExpiredBrewDownloads(
                    at: oldItem.path,
                    cooldown: Self.brewDownloadCooldown
                )
                if expiredBytes < Self.minTier0RecommendBytes {
                    removedIds.append(oldItem.id)
                    continue
                }
                var copy = oldItem
                copy.size = expiredBytes
                copy.modifiedAt = expiredLatestMtime
                copy.latestLeafModifiedAt = expiredLatestMtime
                copy.isRunning = legacyRuntime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil)
                updatedItems.append(copy)
                continue
            }

            guard !oldItem.path.isEmpty, fm.fileExists(atPath: oldItem.path) else {
                removedIds.append(oldItem.id)
                continue
            }

            let scanRes = FastAPFSScanner.shared.scanDirectory(
                at: oldItem.path,
                collectTopLevelChildren: (oldItem.cleanKind != "trash-file")
            )
            if scanRes.totalAllocatedSize <= 0 {
                removedIds.append(oldItem.id)
                continue
            }
            CleanScanCache.shared.store(path: oldItem.path, result: scanRes)

            let bp = bundlePathsById[oldItem.id]
            let isOpenFD = fastRuntime.hasOpenHandleFast(under: oldItem.path)
            let hasActiveWAL = (oldItem.category == "browser" || oldItem.category == "apps")
                && guarder.hasActiveSQLiteWAL(in: oldItem.path, withinSeconds: 120)
            let extraProcs: Set<String> = oldItem.id.hasPrefix("sys:xcode-derived")
                ? ["xcode", "xcodebuild", "sourcekitservice", "swift-frontend", "clang"]
                : (oldItem.id == "sys:pip" ? ["pip", "pip3", "python", "python3"] : [])
            let isRunning = guarder.isAppOrToolRunning(
                appId: oldItem.appId,
                bundlePath: bp,
                itemPath: oldItem.path,
                extraProcessNames: extraProcs,
                runtime: legacyRuntime
            )
            let topMod = (try? URL(fileURLWithPath: oldItem.path).resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970

            var copy = oldItem
            copy.size = scanRes.totalAllocatedSize
            copy.modifiedAt = topMod
            copy.latestLeafModifiedAt = scanRes.hitScanLimit ? Date().timeIntervalSince1970 : (scanRes.latestLeafModifiedAt ?? topMod)
            copy.isRunning = isRunning
            copy.hasOpenFileHandle = isOpenFD || hasActiveWAL || scanRes.containsSocketOrDataless || scanRes.hitScanLimit
            if hasActiveWAL {
                copy.skipReason = "SQLite WAL 日志近期活跃"
            } else if scanRes.containsSocketOrDataless {
                copy.skipReason = "含活跃 Socket 或云占位符"
            } else if scanRes.hitScanLimit {
                copy.skipReason = "目录过大（保守跳过自动推荐）"
            } else if oldItem.category != "downloads" {
                copy.skipReason = nil
            }
            updatedItems.append(copy)
            topChildrenUpdates[oldItem.id] = scanRes.topLevelChildren
        }

        if !updatedItems.isEmpty {
            applyRecommendationEngine(to: &updatedItems)
        }

        let st = CleanScanCoordinatorState.shared
        st.lock.lock()
        for rid in removedIds {
            st.cachedTopChildrenByItemId.removeValue(forKey: rid)
        }
        for (pid, kids) in topChildrenUpdates {
            st.cachedTopChildrenByItemId[pid] = kids
        }
        st.lock.unlock()

        var childrenOut: [String: [CleanChildItem]] = [:]
        for item in updatedItems where expandedSet.contains(item.id) {
            childrenOut[item.id] = listChildrenFast(parentId: item.id)
        }

        let (totalSafe, totalReview, totalCaution): (Int64, Int64, Int64) = stateQueue.sync {
            for rid in removedIds {
                self.lastItemsById.removeValue(forKey: rid)
                self.lastChildrenByParentId.removeValue(forKey: rid)
            }
            for item in updatedItems {
                self.lastItemsById[item.id] = item
                if !expandedSet.contains(item.id) {
                    self.lastChildrenByParentId.removeValue(forKey: item.id)
                }
            }
            let all = self.lastItemsById.values
            let s = all.filter { $0.tier == 0 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
            let r = all.filter { $0.tier == 1 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
            let c = all.filter { $0.tier == 2 }.reduce(Int64(0)) { $0 + max(0, $1.size) }
            return (s, r, c)
        }

        let qSummary = quarantine.summary()
        return CleanPartialRefreshResult(
            updatedItems: updatedItems,
            removedIds: removedIds,
            childrenByParentId: childrenOut,
            totalSafeSize: totalSafe,
            totalReviewSize: totalReview,
            totalCautionSize: totalCaution,
            quarantineSize: qSummary.totalSize,
            quarantineBatchCount: qSummary.activeBatchCount,
            expiredQuarantineCount: qSummary.expiredBatchCount
        )
    }
}

// MARK: - 6.10 高性能流式并发扫描与毫秒级 listChildren 升级扩展

private final class CleanScanCoordinatorState {
    static let shared = CleanScanCoordinatorState()
    let lock = NSLock()
    var generation: UInt64 = 0
    var activeToken: ScanCancellationToken?
    var cachedTopChildrenByItemId: [String: [TopLevelChildMetric]] = [:]
}

extension CleanCore {

    /// 扫描候选项描述（阶段 1 毫秒级发现，阶段 2 并行计量）
    private struct ScanCandidate {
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

    /// 取消当前正在进行的扫描任务（用户切走页面或连续点击刷新时调用）
    func cancelCurrentScan() {
        let st = CleanScanCoordinatorState.shared
        st.lock.lock()
        st.activeToken?.cancel()
        st.lock.unlock()
    }

    /// 两阶段并行流式扫描：
    /// - 阶段 1 (<150ms)：轻量枚举候选骨架并立即流式推送给 UI；
    /// - 阶段 2：5 并发工作池（getattrlistbulk + FSEvents 缓存 + setiopolicy_np）与 Brew / libproc 异步并行；
    /// - includeDownloads 默认 false 实现 TCC 懒加载，避免一进页面弹出 ~/Downloads 系统授权弹窗。
    func scanProgressive(
        brewSnapshot: ScanSnapshot?,
        includeDownloads: Bool = false,
        workspaceRoots: [String] = [],
        enabledPlugins: Set<String>? = nil,
        onEvent: ((CleanScanStreamEvent) -> Void)? = nil,
        completion: @escaping (CleanScanOverview?, Bool) -> Void
    ) {
        let startedAt = Date()
        let st = CleanScanCoordinatorState.shared

        // 1. 分配新一代数并立即取消旧扫描
        st.lock.lock()
        st.activeToken?.cancel()
        st.generation += 1
        let gen = st.generation
        let token = ScanCancellationToken(generation: gen)
        st.activeToken = token
        st.lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

            let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
            let userLib = "\(home)/Library"
            let installedApps = CleanSafetyGuard.shared.discoverInstalledApps(home: home)

            // 2. 启动独立并发任务：Runtime (libproc/hdiutil/mdfind) 与 Homebrew 预览不阻塞本地骨架发现
            let auxGroup = DispatchGroup()
            var fastRuntime: FastRuntimeActivitySnapshot?
            var brewItems: [CleanCategoryItem] = []
            var brewSkipped: [String] = []

            auxGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                fastRuntime = CleanSafetyGuard.shared.captureFastRuntimeSnapshot(
                    includeMountedImages: includeDownloads,
                    checkSpotlight: true,
                    forceRefresh: true
                )
                auxGroup.leave()
            }

            auxGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                FastAPFSScanner.configureThreadIOPolicy(isBackground: true)
                if BrewCore.shared.isInstalled, !token.isCancelled {
                    let (items, skipped) = self.buildBrewItemsConcurrent(brewSnapshot: brewSnapshot, token: token)
                    brewItems = items
                    brewSkipped = skipped
                }
                auxGroup.leave()
            }

            // 3. 阶段 1：通过插件编排器统一枚举全部特化与公共插件候选骨架（不递归统计体积，通常 <100ms）
            let candidates = self.discoverLocalCandidatesFast(
                home: home,
                userLib: userLib,
                installedApps: installedApps,
                includeDownloads: includeDownloads,
                workspaceRoots: workspaceRoots,
                enabledPlugins: enabledPlugins,
                token: token
            )
            if token.isCancelled {
                onEvent?(CleanScanStreamEvent(phase: "cancelled", generation: gen, done: 0, total: candidates.count, item: nil, skeletonItems: nil))
                completion(nil, true)
                return
            }

            let skeletons: [CleanCategoryItem] = candidates.map { c in
                CleanCategoryItem(
                    id: c.id, category: c.category, name: c.name, detail: c.detail, path: c.path,
                    size: -1, safety: c.tier == 0 ? "safe" : (c.tier == 1 ? "review" : "caution"),
                    tier: c.tier, defaultChecked: false, cleanKind: c.cleanKind, extraFormulae: [],
                    subType: c.subType, recommended: false, modifiedAt: nil, latestLeafModifiedAt: nil,
                    cooldownSeconds: c.cooldown, appId: c.appId, appName: c.appName,
                    displayGroup: c.displayGroup, isRunning: nil, hasOpenFileHandle: false,
                    isMountedImage: false, canQuitAndClean: c.bundlePath != nil, score: 0, skipReason: "扫描中…",
                    appIcon: Self.cachedAppIconIfPresent(forBundlePath: c.bundlePath)
                )
            }
            onEvent?(CleanScanStreamEvent(
                phase: "skeleton", generation: gen, done: 0, total: candidates.count,
                item: nil, skeletonItems: skeletons
            ))

            // 4. 阶段 2：5 并发工作池并行调用 FastAPFSScanner + CleanScanCache
            let pool = OperationQueue()
            pool.name = "com.brewmanager.clean.scanpool"
            pool.maxConcurrentOperationCount = 5
            pool.qualityOfService = .userInitiated

            let aggLock = NSLock()
            var finishedCount = 0
            var scanResultsById: [String: (ScanCandidate, FastScanResult)] = [:]
            var totalPermDenied = 0
            var permDeniedSamples: [String] = []
            var totalDataless = 0
            var totalSharedClones: Int64 = 0
            var pendingSizes: [String: Int64] = [:]
            var pendingDates: [String: Double] = [:]
            var pendingRemoved: [String] = []
            var lastEmit = Date().timeIntervalSince1970

            for cand in candidates {
                pool.addOperation {
                    guard !token.isCancelled else { return }
                    FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

                    let scanRes: FastScanResult
                    if let cached = CleanScanCache.shared.lookup(path: cand.path) {
                        scanRes = cached
                    } else {
                        let fresh = FastAPFSScanner.shared.scanDirectory(
                            at: cand.path,
                            token: token,
                            collectTopLevelChildren: (cand.cleanKind != "trash-file")
                        )
                        if !fresh.wasCancelled {
                            CleanScanCache.shared.store(path: cand.path, result: fresh)
                        }
                        scanRes = fresh
                    }

                    guard !scanRes.wasCancelled, !token.isCancelled else { return }

                    var emitPayload: CleanScanStreamEvent?
                    aggLock.lock()
                    finishedCount += 1
                    let doneNow = finishedCount
                    totalPermDenied += scanRes.permissionDeniedCount
                    totalDataless += scanRes.datalessFileCount
                    totalSharedClones += scanRes.sharedCloneBytes
                    for p in scanRes.permissionDeniedPaths where permDeniedSamples.count < 20 {
                        if !permDeniedSamples.contains(p) { permDeniedSamples.append(p) }
                    }
                    if scanRes.totalAllocatedSize >= cand.minSize {
                        scanResultsById[cand.id] = (cand, scanRes)
                        pendingSizes[cand.id] = scanRes.totalAllocatedSize
                        if let m = scanRes.latestLeafModifiedAt {
                            pendingDates[cand.id] = m
                        }
                    } else {
                        pendingRemoved.append(cand.id)
                    }
                    let now = Date().timeIntervalSince1970
                    if doneNow == candidates.count || (pendingSizes.count + pendingRemoved.count) >= 8 || (now - lastEmit) >= 0.10 {
                        lastEmit = now
                        emitPayload = CleanScanStreamEvent(
                            phase: "progress",
                            generation: gen,
                            done: doneNow,
                            total: candidates.count,
                            item: nil,
                            skeletonItems: nil,
                            partialSizes: pendingSizes.isEmpty ? nil : pendingSizes,
                            partialModifiedAt: pendingDates.isEmpty ? nil : pendingDates,
                            removedIds: pendingRemoved.isEmpty ? nil : pendingRemoved
                        )
                        pendingSizes.removeAll(keepingCapacity: true)
                        pendingDates.removeAll(keepingCapacity: true)
                        pendingRemoved.removeAll(keepingCapacity: true)
                    }
                    aggLock.unlock()

                    if let emitPayload {
                        onEvent?(emitPayload)
                    }
                }
            }

            pool.waitUntilAllOperationsAreFinished()
            auxGroup.wait()

            if token.isCancelled {
                onEvent?(CleanScanStreamEvent(phase: "cancelled", generation: gen, done: finishedCount, total: candidates.count, item: nil, skeletonItems: nil))
                completion(nil, true)
                return
            }

            let runtime = (fastRuntime ?? CleanSafetyGuard.shared.captureFastRuntimeSnapshot(
                includeMountedImages: includeDownloads, checkSpotlight: false, forceRefresh: false
            ))
            let legacyRuntime = runtime.toLegacySnapshot()

            // 5. 组装最终条目 + 应用 O(1) 活跃度与六重闸门推荐判定
            let brewRunning = legacyRuntime.hasRunningExecutable(matchingTokens: ["brew"], bundlePath: nil)
            var finalItems: [CleanCategoryItem] = brewItems.map { bi in
                var copy = bi
                copy.isRunning = brewRunning
                return copy
            }
            var topChildrenCache: [String: [TopLevelChildMetric]] = [:]
            var bundlePathsById: [String: String] = [:]
            var bundlePathsByAppId: [String: String] = [:]

            for (_, pair) in scanResultsById {
                let (c, res) = pair
                if let bp = c.bundlePath {
                    bundlePathsById[c.id] = bp
                    if let aid = c.appId, !aid.isEmpty {
                        bundlePathsByAppId[aid] = bp
                    }
                }
                let isOpenFD = runtime.hasOpenHandleFast(under: c.path)
                let hasActiveWAL = (c.category == "browser" || c.category == "apps")
                    && CleanSafetyGuard.shared.hasActiveSQLiteWAL(in: c.path, withinSeconds: 120)
                let isRunning = CleanSafetyGuard.shared.isAppOrToolRunning(
                    appId: c.appId, bundlePath: c.bundlePath, itemPath: c.path,
                    extraProcessNames: c.extraProcs, runtime: legacyRuntime
                )
                let realLower = URL(fileURLWithPath: c.path).resolvingSymlinksInPath().path.lowercased()
                let isMounted = (c.category == "downloads") && (
                    runtime.mountedImagePaths.contains(realLower)
                    || runtime.mountedImagePaths.contains(c.path.lowercased())
                )
                let isPortableApp = (c.category == "downloads") && c.path.lowercased().hasSuffix(".app")

                var tier = c.tier
                // 若 Spotlight 探针失败，原本判为孤儿的 Tier 0 项按 Fail-Closed 降级为 Tier 1
                if c.id.hasPrefix("app:cache:") && tier == 0 && !runtime.spotlightHealthy {
                    tier = 1
                }

                let topMod = (try? URL(fileURLWithPath: c.path).resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate?.timeIntervalSince1970

                let skipReason: String?
                if isMounted {
                    skipReason = "磁盘映像正在挂载中（已锁定）"
                } else if isPortableApp && isRunning {
                    skipReason = "便携应用正在运行（已锁定）"
                } else if res.containsSocketOrDataless {
                    skipReason = "含活跃 Socket 或云占位符"
                } else if hasActiveWAL {
                    skipReason = "SQLite WAL 日志近期活跃"
                } else if res.hitScanLimit {
                    skipReason = "目录过大（保守跳过自动推荐）"
                } else if c.category == "downloads" {
                    skipReason = "人工核对"
                } else {
                    skipReason = nil
                }

                var item = CleanCategoryItem(
                    id: c.id, category: c.category, name: c.name, detail: c.detail, path: c.path,
                    size: res.totalAllocatedSize,
                    safety: tier == 0 ? "safe" : (tier == 1 ? "review" : "caution"),
                    tier: tier, defaultChecked: false, cleanKind: c.cleanKind, extraFormulae: [],
                    subType: c.subType, recommended: false, modifiedAt: topMod,
                    latestLeafModifiedAt: res.hitScanLimit ? Date().timeIntervalSince1970 : (res.latestLeafModifiedAt ?? topMod),
                    cooldownSeconds: c.cooldown, appId: c.appId, appName: c.appName,
                    displayGroup: c.displayGroup, isRunning: isRunning,
                    hasOpenFileHandle: isOpenFD || hasActiveWAL || res.containsSocketOrDataless || res.hitScanLimit,
                    isMountedImage: isMounted,
                    canQuitAndClean: !isPortableApp && (c.bundlePath != nil || (c.appId?.contains(".") == true)),
                    score: 0,
                    skipReason: skipReason,
                    appIcon: Self.cachedAppIconIfPresent(forBundlePath: c.bundlePath)
                )
                if item.category == "downloads" && isMounted {
                    item.detail = "⚠ 当前已挂载，请先在访达推出该磁盘映像"
                }
                finalItems.append(item)
                if !res.topLevelChildren.isEmpty {
                    topChildrenCache[c.id] = res.topLevelChildren
                }
            }

            // 5b. 运行 6.17 插件化编排器（Telegram / Adobe / CoreSimulator / JetBrains / Deep Chromium / Git），并按实路径优先级去重
            let homeReal = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
            let userLibReal = URL(fileURLWithPath: userLib).resolvingSymlinksInPath().path
            let execCtx = ScanExecutionContext(
                homeReal: homeReal,
                userLibReal: userLibReal,
                installedApps: installedApps,
                runtime: runtime,
                legacyRuntime: legacyRuntime,
                brewSnapshot: brewSnapshot,
                includeDownloads: includeDownloads,
                workspaceRoots: workspaceRoots,
                token: token
            )
            let pluginTargets = CleanScanOrchestrator.shared.discoverAndEvaluatePlugins(
                context: execCtx,
                enabledPluginIds: enabledPlugins,
                skipFilesystemPlugins: true
            )
            if !pluginTargets.isEmpty {
                let pluginGuard = PathDeduplicationGuard()
                for pt in pluginTargets {
                    _ = pluginGuard.tryClaim(pt.canonicalPath)
                }
                finalItems = finalItems.filter { it in
                    it.path.isEmpty || pluginGuard.tryClaim(it.path)
                }
                for pt in pluginTargets {
                    finalItems.append(pt.item)
                    if !pt.topLevelChildren.isEmpty {
                        topChildrenCache[pt.item.id] = pt.topLevelChildren
                    }
                }
            }

            self.applyRecommendationEngine(to: &finalItems)
            finalItems.sort { ($0.tier, -($0.score ?? 0), -$0.size) < ($1.tier, -($1.score ?? 0), -$1.size) }

            // 6. 防脏覆盖校验：仅当代数仍为最新且未取消时，才写入共享缓存
            st.lock.lock()
            let stillLatest = (st.generation == gen) && !token.isCancelled
            if stillLatest {
                st.cachedTopChildrenByItemId = topChildrenCache
            }
            st.lock.unlock()
            guard stillLatest else {
                completion(nil, true)
                return
            }

            self.stateQueue.sync {
                self.lastBundlePathByAppId = bundlePathsByAppId
            }
            self.commitScanSnapshot(items: finalItems, bundlePathsById: bundlePathsById)

            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            let qSummary = CleanQuarantineManager.shared.summary()
            let overview = CleanScanOverview(
                items: finalItems,
                brewSkipped: brewSkipped,
                totalSafeSize: finalItems.filter { $0.tier == 0 }.reduce(0) { $0 + max(0, $1.size) },
                totalReviewSize: finalItems.filter { $0.tier == 1 }.reduce(0) { $0 + max(0, $1.size) },
                totalCautionSize: finalItems.filter { $0.tier == 2 }.reduce(0) { $0 + max(0, $1.size) },
                quarantineSize: qSummary.totalSize,
                quarantineBatchCount: qSummary.activeBatchCount,
                expiredQuarantineCount: qSummary.expiredBatchCount,
                hasFullDiskAccess: CleanQuarantineManager.shared.hasTrashDirectAccess(),
                permissionDeniedCount: totalPermDenied,
                permissionDeniedPaths: permDeniedSamples,
                datalessFileCount: totalDataless,
                sharedCloneBytes: totalSharedClones,
                downloadsIncluded: includeDownloads,
                scanDurationMs: elapsedMs,
                scanGeneration: gen
            )
            completion(overview, false)
        }
    }

    /// 毫秒级展开二级子项：优先直读单遍 getattrlistbulk 聚合好的一级子项缓存 + 2s TTL O(1) 句柄检测
    func listChildrenFast(parentId: String) -> [CleanChildItem] {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let st = CleanScanCoordinatorState.shared
        st.lock.lock()
        let cachedTop = st.cachedTopChildrenByItemId[parentId]
        st.lock.unlock()

        if let cachedTop, !cachedTop.isEmpty {
            let runtime = CleanSafetyGuard.shared.captureFastRuntimeSnapshot(
                includeMountedImages: false, checkSpotlight: false, forceRefresh: false
            )
            let children: [CleanChildItem] = cachedTop.map { m in
                let isOpen = runtime.hasOpenHandleFast(under: m.path)
                let reason: String? = m.isDangerousObject
                    ? "软链/Socket/云占位符（已锁定）"
                    : (isOpen ? "正在被进程占用" : (m.permissionDeniedCount > 0 ? "含 \(m.permissionDeniedCount) 项权限受限目录" : nil))
                return CleanChildItem(
                    id: m.path,
                    name: m.name,
                    path: m.path,
                    size: m.allocatedSize,
                    isDir: m.isDir,
                    modifiedAt: m.topModifiedAt,
                    latestLeafModifiedAt: m.latestLeafModifiedAt,
                    hasOpenFileHandle: isOpen,
                    isProtectedObject: m.isDangerousObject,
                    skipReason: reason
                )
            }.sorted { $0.size > $1.size }
            registerCachedChildren(parentId: parentId, children: children)
            return children
        }

        return listChildren(parentId: parentId)
    }

    // MARK: - 轻量骨架发现与并发 Brew 辅助

    private func discoverLocalCandidatesFast(
        home: String,
        userLib: String,
        installedApps: InstalledAppIndex,
        includeDownloads: Bool,
        workspaceRoots: [String],
        enabledPlugins: Set<String>?,
        token: ScanCancellationToken
    ) -> [ScanCandidate] {
        let homeReal = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let userLibReal = URL(fileURLWithPath: userLib).resolvingSymlinksInPath().path
        let placeholderFastRt = FastRuntimeActivitySnapshot(
            runningBundleIds: [], runningExecPaths: [], openVnodePaths: [],
            activeAncestorDirs: [], mountedImagePaths: [], spotlightHealthy: true
        )
        let execCtx = ScanExecutionContext(
            homeReal: homeReal,
            userLibReal: userLibReal,
            installedApps: installedApps,
            runtime: placeholderFastRt,
            legacyRuntime: placeholderFastRt.toLegacySnapshot(),
            brewSnapshot: nil,
            includeDownloads: includeDownloads,
            workspaceRoots: workspaceRoots,
            token: token
        )
        let specs = CleanScanOrchestrator.shared.collectFilesystemSpecs(
            context: execCtx,
            enabledPluginIds: enabledPlugins
        )
        return specs.map { spec in
            ScanCandidate(
                id: spec.id,
                category: spec.category,
                name: spec.name,
                detail: spec.detail,
                path: URL(fileURLWithPath: spec.path).standardizedFileURL.path,
                tier: spec.tier,
                cleanKind: spec.cleanKind,
                cooldown: spec.cooldown,
                appId: spec.appId,
                appName: spec.appName,
                displayGroup: spec.displayGroup,
                bundlePath: spec.bundlePath,
                extraProcs: spec.extraProcs,
                minSize: spec.minSize,
                subType: spec.subType
            )
        }
    }

    private func buildBrewItemsConcurrent(brewSnapshot: ScanSnapshot?, token: ScanCancellationToken) -> ([CleanCategoryItem], [String]) {
        guard !token.isCancelled else { return ([], []) }
        let preview = ActionRunner.shared.previewCleanup(snapshot: brewSnapshot)
        guard !token.isCancelled else { return ([], []) }
        var items: [CleanCategoryItem] = []

        let downloadsCache = BrewCore.shared.downloadsCacheDir
        if FileManager.default.fileExists(atPath: downloadsCache) {
            let (expiredBytes, expiredLatestMtime) = self.measureExpiredBrewDownloads(
                at: downloadsCache,
                cooldown: Self.brewDownloadCooldown
            )
            if expiredBytes >= Self.minTier0RecommendBytes {
                items.append(CleanCategoryItem(
                    id: "brew:downloads-old", category: "brew",
                    name: "Homebrew 过期下载归档（>30 天）",
                    detail: "仅清理 30 天前压缩包缓存，不触碰 Cellar 与依赖树，100% 可撤销",
                    path: downloadsCache, size: expiredBytes, safety: "safe", tier: 0,
                    defaultChecked: false, cleanKind: "skeleton-leaf-clean", extraFormulae: [],
                    subType: "brew-downloads", recommended: false, modifiedAt: expiredLatestMtime,
                    latestLeafModifiedAt: expiredLatestMtime, cooldownSeconds: Self.brewDownloadCooldown,
                    appId: "homebrew", appName: "Homebrew", displayGroup: nil, isRunning: false,
                    hasOpenFileHandle: false, isMountedImage: false, canQuitAndClean: false, score: 0, skipReason: nil
                ))
            }
        }
        let reclaimable = ActionRunner.parseCleanupReclaimableBytes(preview.cleanupOutput)
        if reclaimable > 0 {
            items.append(CleanCategoryItem(
                id: "brew:cleanup", category: "brew",
                name: "Homebrew 旧版本 Cellar 与过期缓存",
                detail: "执行 HOMEBREW_NO_AUTOREMOVE=1 brew cleanup（按需手动勾选）",
                path: BrewCore.shared.cacheDir, size: reclaimable, safety: "review", tier: 1,
                defaultChecked: false, cleanKind: "brew-cleanup", extraFormulae: [], subType: "",
                recommended: false, modifiedAt: nil, latestLeafModifiedAt: nil, cooldownSeconds: 0,
                appId: "homebrew", appName: "Homebrew", displayGroup: nil, isRunning: false,
                hasOpenFileHandle: false, isMountedImage: false, canQuitAndClean: false, score: 0,
                skipReason: "涉及旧版 Cellar（需按需勾选）"
            ))
        }
        let totalBrewCache = FastAPFSScanner.shared.scanDirectory(
            at: BrewCore.shared.cacheDir,
            token: token,
            collectTopLevelChildren: false
        ).totalAllocatedSize
        if !token.isCancelled && totalBrewCache > reclaimable {
            items.append(CleanCategoryItem(
                id: "brew:cleanup-all", category: "brew",
                name: "Homebrew 全部下载缓存 (--prune=all)",
                detail: "连同近期已安装软件的安装包缓存一并清空（离线重装需重新下载）",
                path: BrewCore.shared.cacheDir, size: totalBrewCache, safety: "review", tier: 1,
                defaultChecked: false, cleanKind: "brew-cleanup-all", extraFormulae: [], subType: "",
                recommended: false, modifiedAt: itemTopModifiedAt(BrewCore.shared.cacheDir),
                latestLeafModifiedAt: nil, cooldownSeconds: 0,
                appId: "homebrew", appName: "Homebrew", displayGroup: nil, isRunning: false,
                hasOpenFileHandle: false, isMountedImage: false, canQuitAndClean: false, score: 0,
                skipReason: "需按需手动勾选"
            ))
        }
        if !preview.autoremoveFormulae.isEmpty {
            items.append(CleanCategoryItem(
                id: "brew:autoremove", category: "brew",
                name: "Homebrew 孤立依赖（\(preview.autoremoveFormulae.count) 个）",
                detail: "⚠ 不可逆卸载：" + preview.autoremoveFormulae.prefix(8).joined(separator: "、"),
                path: "", size: preview.autoremoveSize, safety: "caution", tier: 2,
                defaultChecked: false, cleanKind: "brew-autoremove", extraFormulae: preview.autoremoveFormulae,
                subType: "", recommended: false, modifiedAt: nil, latestLeafModifiedAt: nil, cooldownSeconds: 0,
                appId: "homebrew", appName: "Homebrew", displayGroup: nil, isRunning: false,
                hasOpenFileHandle: false, isMountedImage: false, canQuitAndClean: false, score: 0,
                skipReason: "高敏感依赖移除（需人工核对）"
            ))
        }
        return (items, preview.skippedFormulae)
    }

    /// 精细化扫描 ~/Library/Caches/JetBrains/<IDE+Version> 下的安全缓存子目录，
    /// 绝不将整个 JetBrains 或 PyCharm 目录（含 LocalHistory、projects 等）作为整体清理。
    private func collectJetBrainsCaches(
        userLib: String,
        installedApps: InstalledAppIndex,
        emit: (ScanCandidate) -> Void
    ) {
        let jbRoot = "\(userLib)/Caches/JetBrains"
        guard let ideDirs = try? fm.contentsOfDirectory(atPath: jbRoot) else { return }
        for ideDir in ideDirs where !ideDir.hasPrefix(".") && !guarder.isHardBlacklistedName(ideDir) {
            let idePath = (jbRoot as NSString).appendingPathComponent(ideDir)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: idePath, isDirectory: &isDir), isDir.boolValue else { continue }
            let identity = guarder.resolveJetBrainsIDEIdentity(dirName: ideDir, installed: installedApps)
            for spec in CleanSafetyGuard.jetbrainsSafeCacheSubdirs {
                let subPath = (idePath as NSString).appendingPathComponent(spec.subdir)
                var subIsDir: ObjCBool = false
                guard fm.fileExists(atPath: subPath, isDirectory: &subIsDir), subIsDir.boolValue else { continue }
                emit(ScanCandidate(
                    id: "app:jetbrains:\(ideDir):\(spec.subdir)",
                    category: "apps",
                    name: "\(identity.appName) \(spec.label) (\(ideDir))",
                    detail: "\(spec.detail) (~/Library/Caches/JetBrains/\(ideDir)/\(spec.subdir))",
                    path: subPath,
                    tier: spec.tier,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: spec.tier == 2 ? 0 : Self.tier0CacheCooldown,
                    appId: identity.appId,
                    appName: identity.appName,
                    displayGroup: nil,
                    bundlePath: identity.bundlePath,
                    extraProcs: [],
                    minSize: 256 * 1024,
                    subType: ""
                ))
            }
        }
    }
}
