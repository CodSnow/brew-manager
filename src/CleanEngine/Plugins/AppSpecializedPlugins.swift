import Foundation

// MARK: - 1. CleanSafetyGuard 深度特化白名单路径防火墙精准扩充

extension CleanSafetyGuard {

    /// 校验深层特化应用路径是否属于严格放行的窄白名单（绝不放行父容器、数据库或配置文件）
    func isSafeDeepSpecializedPath(_ effectiveReal: String, homeReal: String) -> Bool {
        // 1. Telegram Group Container：严格仅放行 .../postbox/media（严禁放行 postbox/db 与父容器！）
        let tgPrefix = "\(homeReal)/Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram/"
        if effectiveReal.hasPrefix(tgPrefix) {
            let rel = String(effectiveReal.dropFirst(tgPrefix.count))
            let parts = rel.split(separator: "/").map(String.init)
            if parts.count >= 4,
               parts[1].hasPrefix("account-"),
               parts[2] == "postbox",
               parts[3] == "media" {
                return true
            }
            return false
        }

        // 2. Adobe Common 媒体缓存：仅放行 Media Cache Files / Media Cache / Peak Files
        let adobeCommon = "\(homeReal)/Library/Application Support/Adobe/Common/"
        if effectiveReal.hasPrefix(adobeCommon) {
            let rel = String(effectiveReal.dropFirst(adobeCommon.count))
            let allowed = ["Media Cache Files", "Media Cache", "Peak Files"]
            return allowed.contains { rel == $0 || rel.hasPrefix($0 + "/") }
        }

        // 3. Xcode CoreSimulator 死容器与 iOS DeviceSupport
        let simDevices = "\(homeReal)/Library/Developer/CoreSimulator/Devices/"
        if effectiveReal.hasPrefix(simDevices) {
            return effectiveReal.contains("/data/Library/Caches/com.apple.containermanagerd/Dead")
        }
        let deviceSupport = "\(homeReal)/Library/Developer/Xcode/iOS DeviceSupport/"
        if effectiveReal.hasPrefix(deviceSupport) && effectiveReal != deviceSupport {
            return true
        }

        // 4. Application Support 深层多 Profile / Partition Chromium 纯渲染缓存（深度 2–4）
        let appSup = "\(homeReal)/Library/Application Support/"
        if effectiveReal.hasPrefix(appSup) {
            let rel = String(effectiveReal.dropFirst(appSup.count))
            let parts = rel.split(separator: "/").map(String.init)
            guard let top = parts.first, !isHardBlacklistedName(top), parts.count >= 2 else { return false }
            let pureCacheLeaves: Set<String> = [
                "GPUCache", "Code Cache", "ShaderCache", "DawnCache",
                "DawnGraphiteCache", "DawnWebGPUCache", "CachedData", "Cache_Data"
            ]
            let forbiddenSegments: Set<String> = [
                "webstorage", "local storage", "session storage", "indexeddb",
                "service worker", "cookies", "globalstorage", "databases"
            ]
            if parts.contains(where: { forbiddenSegments.contains($0.lowercased()) }) {
                return false
            }
            return parts.dropFirst().contains { pureCacheLeaves.contains($0) }
        }

        return false
    }
}

// MARK: - 2. 公共深度优化插件：多 Profile / Partition Chromium & Electron 深层缓存发现（priority = 260）

final class GenericDeepChromiumElectronPlugin: BaseFilesystemCleanPlugin {

    private static let targetLeafDirs: Set<String> = [
        "GPUCache", "Code Cache", "ShaderCache", "DawnCache",
        "DawnGraphiteCache", "DawnWebGPUCache", "CachedData", "Cache_Data"
    ]

    init() {
        super.init(
            id: "plugin.common.deep-electron",
            displayName: "公共深层 Chromium/Electron 分区缓存扫描",
            priority: 260,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        let appSupRoot = "\(context.userLibReal)/Application Support"
        let engine = UnifiedFastSearchEngine.shared
        let topFolders = engine.listImmediateSubdirectories(at: appSupRoot, token: context.token)
        guard !topFolders.isEmpty else { return [] }

        var specs: [FilesystemCandidateSpec] = []
        let guarder = CleanSafetyGuard.shared

        for dirEntry in topFolders where !guarder.isHardBlacklistedName(dirEntry.name) {
            guard !context.token.isCancelled else { break }
            let folder = dirEntry.name
            let folderPath = dirEntry.path
            let identity = guarder.resolveAppIdentity(for: folder, installed: context.installedApps)

            let matches = engine.findDirectories(
                under: folderPath,
                policy: .appSupportDeepDefault,
                token: context.token,
                matchDirPredicate: { _, dirName, _ in
                    Self.targetLeafDirs.contains(dirName)
                }
            )

            for m in matches {
                let relSub = String(m.path.dropFirst(folderPath.count + 1))
                let tier = identity.matchedInstalled ? 0 : 1
                specs.append(FilesystemCandidateSpec(
                    id: "deep-electron:\(folder):\(relSub)",
                    category: "apps",
                    name: "\(identity.appName) · \(relSub)",
                    detail: "深层分区/多配置纯可再生渲染与字节码缓存，保留目录骨架与登录态 (\(folder)/\(relSub))",
                    path: m.path,
                    tier: tier,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: CleanCore.tier0CacheCooldown,
                    appId: identity.appId,
                    appName: identity.appName,
                    displayGroup: nil,
                    bundlePath: identity.bundlePath,
                    extraProcs: [],
                    minSize: 512 * 1024,
                    subType: "deep-electron"
                ))
            }
        }
        return specs
    }
}



// MARK: - 3. 特化应用插件 A：Telegram Group Containers 深层云端媒体缓存（priority = 900）

final class TelegramMediaCleanPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.app.telegram",
            displayName: "Telegram 深层媒体缓存",
            priority: 900,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        let tgRoot = "\(context.userLibReal)/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram"
        guard FileManager.default.fileExists(atPath: tgRoot) else { return [] }

        let identity = CleanSafetyGuard.shared.resolveAppIdentity(for: "ru.keepcoder.Telegram", installed: context.installedApps)
        let policy = DirectoryPrunePolicy(
            maxDepth: 5,
            maxVisitedDirs: 2_000,
            skipDirNamesLower: ["db", "logs", "temp", "account-metadata"],
            skipHiddenDirsExcept: [],
            stopDescendingAfterMatch: true
        )

        let hits = UnifiedFastSearchEngine.shared.findDirectories(
            under: tgRoot,
            policy: policy,
            token: context.token,
            matchDirPredicate: { dirPath, dirName, _ in
                dirName == "media" && dirPath.hasSuffix("/postbox/media")
            }
        )

        return hits.map { hit in
            let parts = hit.path.split(separator: "/").map(String.init)
            let acctLabel = parts.first(where: { $0.hasPrefix("account-") }) ?? "default"
            return FilesystemCandidateSpec(
                id: "app:telegram:media:\(acctLabel)",
                category: "apps",
                name: "Telegram (\(acctLabel)) 聊天媒体缓存",
                detail: "仅清理可从云端重拉的 postbox/media 过期缓存，绝不触碰 postbox/db 聊天库与设置（建议先退出 Telegram）",
                path: hit.path,
                tier: 1,
                cleanKind: "skeleton-leaf-clean",
                cooldown: 7 * 86400,
                appId: "ru.keepcoder.Telegram",
                appName: "Telegram",
                displayGroup: nil,
                bundlePath: identity.bundlePath,
                extraProcs: ["telegram"],
                minSize: 5 * 1024 * 1024,
                subType: "telegram-media"
            )
        }
    }
}

// MARK: - 4. 特化应用插件 B：Adobe Creative Cloud 深层 Common 媒体缓存（priority = 880）

final class AdobeMediaCacheCleanPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.app.adobe-media",
            displayName: "Adobe Premiere / AE 深层媒体缓存",
            priority: 880,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        let adobeCommon = "\(context.userLibReal)/Application Support/Adobe/Common"
        guard FileManager.default.fileExists(atPath: adobeCommon) else { return [] }

        let targets: [(sub: String, label: String)] = [
            ("Media Cache Files", "Adobe 媒体转码缓存 (Media Cache Files)"),
            ("Media Cache", "Adobe 媒体索引缓存 (Media Cache)"),
            ("Peak Files", "Adobe 音频波形峰值缓存 (Peak Files)")
        ]

        return targets.compactMap { t in
            let full = (adobeCommon as NSString).appendingPathComponent(t.sub)
            guard FileManager.default.fileExists(atPath: full) else { return nil }
            return FilesystemCandidateSpec(
                id: "app:adobe:\(t.sub.lowercased().replacingOccurrences(of: " ", with: "-"))",
                category: "apps",
                name: t.label,
                detail: "Premiere Pro / After Effects 自动生成的媒体缓存，仅清理超过 30 天的叶文件并保留目录骨架",
                path: full,
                tier: 1,
                cleanKind: "skeleton-leaf-clean",
                cooldown: 30 * 86400,
                appId: "com.adobe.PremierePro",
                appName: "Adobe Creative Cloud",
                displayGroup: nil,
                bundlePath: nil,
                extraProcs: ["adobe premiere pro", "after effects", "adobe media encoder", "dynamiclinkmanager"],
                minSize: 10 * 1024 * 1024,
                subType: "adobe-media"
            )
        }
    }
}

// MARK: - 5. 特化应用插件 C：Xcode CoreSimulator 死容器、超大日志与旧版 DeviceSupport（priority = 860）

final class XcodeDeepSimulatorPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.dev.xcode-deep",
            displayName: "Xcode CoreSimulator 与 DeviceSupport 深层清理",
            priority: 860,
            category: "system"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let xcodeProcs: Set<String> = ["xcode", "xcodebuild", "simulator", "com.apple.coresimulator.coresimulatorservice"]

        let simDevicesRoot = "\(context.userLibReal)/Developer/CoreSimulator/Devices"
        if FileManager.default.fileExists(atPath: simDevicesRoot) {
            let policy = DirectoryPrunePolicy(
                maxDepth: 6,
                maxVisitedDirs: 8_000,
                skipDirNamesLower: ["containers", "applications", "documents", "media", "preferences"],
                skipHiddenDirsExcept: [],
                stopDescendingAfterMatch: true
            )
            let deadHits = UnifiedFastSearchEngine.shared.findDirectories(
                under: simDevicesRoot,
                policy: policy,
                token: context.token,
                matchDirPredicate: { dirPath, dirName, _ in
                    dirName == "Dead" && dirPath.hasSuffix("/com.apple.containermanagerd/Dead")
                }
            )
            for hit in deadHits {
                let rel = String(hit.path.dropFirst(simDevicesRoot.count + 1))
                let deviceId = rel.split(separator: "/").first.map(String.init) ?? "sim"
                let shortId = String(deviceId.prefix(8))
                specs.append(FilesystemCandidateSpec(
                    id: "sys:sim-dead:\(deviceId)",
                    category: "system",
                    name: "CoreSimulator 遗留死容器 (\(shortId))",
                    detail: "模拟器反复覆盖安装应用产生的孤立 Dead 容器缓存，可安全清理叶文件",
                    path: hit.path,
                    tier: 1,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: CleanCore.tier0CacheCooldown,
                    appId: "com.apple.dt.Xcode",
                    appName: "Xcode / Simulator",
                    displayGroup: "Xcode 深层开发缓存",
                    bundlePath: nil,
                    extraProcs: xcodeProcs,
                    minSize: 5 * 1024 * 1024,
                    subType: "sim-dead"
                ))
            }
        }

        let simLogs = "\(context.userLibReal)/Logs/CoreSimulator"
        if FileManager.default.fileExists(atPath: simLogs) {
            specs.append(FilesystemCandidateSpec(
                id: "sys:sim-logs",
                category: "system",
                name: "CoreSimulator 调试日志",
                detail: "模拟器调试日志（仅清理超过 14 天的历史叶文件，保留目录骨架）",
                path: simLogs,
                tier: 1,
                cleanKind: "skeleton-leaf-clean",
                cooldown: CleanCore.tier1LogCooldown,
                appId: "com.apple.dt.Xcode",
                appName: "Xcode / Simulator",
                displayGroup: "Xcode 深层开发缓存",
                bundlePath: nil,
                extraProcs: xcodeProcs,
                minSize: 10 * 1024 * 1024,
                subType: "sim-logs"
            ))
        }

        let devSupRoot = "\(context.userLibReal)/Developer/Xcode/iOS DeviceSupport"
        for verEntry in UnifiedFastSearchEngine.shared.listImmediateSubdirectories(at: devSupRoot, token: context.token) {
            let ver = verEntry.name
            let full = verEntry.path
                specs.append(FilesystemCandidateSpec(
                    id: "sys:xcode-devicesupport:\(ver)",
                    category: "system",
                    name: "Xcode iOS 调试符号 · \(ver)",
                    detail: "真机调试符号文件（约 3–5 GB/版本；移除旧版本后若重连该系统版本真机将自动重新提取）",
                    path: full,
                    tier: 1,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: 30 * 86400,
                    appId: "com.apple.dt.Xcode",
                    appName: "Xcode",
                    displayGroup: "Xcode 深层开发缓存",
                    bundlePath: nil,
                    extraProcs: xcodeProcs,
                    minSize: 50 * 1024 * 1024,
                    subType: "ios-device-support"
                ))
        }

        return specs
    }
}



// MARK: - 6. 特化应用插件 D：JetBrains 多版本 IDE 精细拆分缓存（priority = 840）

final class JetBrainsDeepCachePlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.dev.jetbrains",
            displayName: "JetBrains 多版本 IDE 索引缓存",
            priority: 840,
            category: "system"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        let jbRoot = "\(context.userLibReal)/Caches/JetBrains"
        let fm = FileManager.default
        let guarder = CleanSafetyGuard.shared
        let ideEntries = UnifiedFastSearchEngine.shared.listImmediateSubdirectories(at: jbRoot, token: context.token)
        guard !ideEntries.isEmpty else { return [] }

        var specs: [FilesystemCandidateSpec] = []
        for ideEntry in ideEntries where !guarder.isHardBlacklistedName(ideEntry.name) {
            let ideDir = ideEntry.name
            let idePath = ideEntry.path
            let identity = guarder.resolveJetBrainsIDEIdentity(dirName: ideDir, installed: context.installedApps)
            for spec in CleanSafetyGuard.jetbrainsSafeCacheSubdirs {
                let subPath = (idePath as NSString).appendingPathComponent(spec.subdir)
                var subIsDir: ObjCBool = false
                guard fm.fileExists(atPath: subPath, isDirectory: &subIsDir), subIsDir.boolValue else { continue }
                specs.append(FilesystemCandidateSpec(
                    id: "app:jetbrains:\(ideDir):\(spec.subdir)",
                    category: "apps",
                    name: "\(identity.appName) \(spec.label) (\(ideDir))",
                    detail: "\(spec.detail) (~/Library/Caches/JetBrains/\(ideDir)/\(spec.subdir))",
                    path: subPath,
                    tier: spec.tier,
                    cleanKind: "skeleton-leaf-clean",
                    cooldown: spec.tier == 2 ? 0 : CleanCore.tier0CacheCooldown,
                    appId: identity.appId,
                    appName: identity.appName,
                    displayGroup: nil,
                    bundlePath: identity.bundlePath,
                    extraProcs: ["idea", "pycharm", "webstorm", "goland", "clion", "rider", "datagrip", "phpstorm"],
                    minSize: 256 * 1024,
                    subType: "jetbrains-cache"
                ))
            }
        }
        return specs
    }
}



/// 6.17.4 微信 / 企业微信特化插件：严格叶目录去重，防止父子目录双算且绝不触碰数据库与聊天记录主库
final class WeChatCleanPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.app.wechat",
            displayName: "微信与企业微信专项清理",
            priority: 890,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let guarder = CleanSafetyGuard.shared

        CleanCore.collectWeChatAndWeComLeafData(userLib: context.userLibReal) { id, appId, appName, name, detail, path in
            let idInfo = guarder.resolveAppIdentity(for: appId, installed: context.installedApps)
            let isWeCom = (appId == "com.tencent.weworkmac")
            specs.append(FilesystemCandidateSpec(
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
                displayGroup: nil,
                bundlePath: idInfo.bundlePath,
                extraProcs: isWeCom ? ["WXWork", "企业微信"] : ["WeChat", "微信"],
                minSize: 256 * 1024,
                subType: isWeCom ? "wecom" : "wechat"
            ))
        }
        return specs
    }
}

// MARK: - 公共基础扫描插件（priority 210–240，低于所有特化插件，由 PathDeduplicationGuard 自动仲裁）

/// 公共插件 1：浏览器 HTTP 缓存、~/Library/Caches（含孤儿判定）、Application Support 分级、WebKit 与 SavedState
final class PublicAppCachesPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.public.app_caches",
            displayName: "公共应用与浏览器缓存",
            priority: 240,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let engine = UnifiedFastSearchEngine.shared
        let guarder = CleanSafetyGuard.shared
        let userLib = context.userLibReal
        let installedApps = context.installedApps

        // 1. 主流非 Safari 浏览器纯 HTTP 缓存（Tier 0）
        for spec in CleanSafetyGuard.tier0BrowserSpecs {
            let idInfo = guarder.resolveAppIdentity(for: spec.appId, installed: installedApps)
            specs.append(FilesystemCandidateSpec(
                id: spec.id, category: "apps", name: spec.name,
                detail: "仅清理过期网页与图片缓存叶文件，保留目录骨架、书签、密码与登录态",
                path: "\(userLib)/\(spec.relPath)", tier: 0, cleanKind: "skeleton-leaf-clean",
                cooldown: CleanCore.tier0CacheCooldown, appId: spec.appId, appName: spec.appName,
                displayGroup: nil, bundlePath: idInfo.bundlePath, extraProcs: [], minSize: 1, subType: ""
            ))
        }

        // 2. ~/Library/Application Support/<folder> 分级子目录
        let appSupRoot = "\(userLib)/Application Support"
        for dirEntry in engine.listImmediateSubdirectories(at: appSupRoot, token: context.token) where !guarder.isHardBlacklistedName(dirEntry.name) {
            let folder = dirEntry.name
            let folderPath = dirEntry.path
            let identity = guarder.resolveAppIdentity(for: folder, installed: installedApps)
                for sub in CleanSafetyGuard.tier0ElectronCacheSubdirs {
                    specs.append(FilesystemCandidateSpec(
                        id: "app:appsup:t0:\(folder):\(sub)", category: "apps",
                        name: "\(identity.appName) \(sub)",
                        detail: "纯可再生渲染/字节码缓存，仅清理过期叶文件并保留目录骨架 (\(folder)/\(sub))",
                        path: (folderPath as NSString).appendingPathComponent(sub),
                        tier: identity.matchedInstalled ? 0 : 1, cleanKind: "skeleton-leaf-clean",
                        cooldown: CleanCore.tier0CacheCooldown, appId: identity.appId, appName: identity.appName,
                        displayGroup: nil, bundlePath: identity.bundlePath, extraProcs: [], minSize: 256 * 1024, subType: ""
                    ))
                }
                for sub in CleanSafetyGuard.tier1AppSupportSubdirs {
                    let extra: Set<String> = sub.hasPrefix("Crashpad") ? ["crashpad_handler", "chrome_crashpad_handler"] : []
                    specs.append(FilesystemCandidateSpec(
                        id: "app:appsup:t1:\(folder):\(sub)", category: "apps",
                        name: "\(identity.appName) \(sub)",
                        detail: "仅清理超过 14 天的历史叶文件，永久保留目录骨架 (\(folder)/\(sub))",
                        path: (folderPath as NSString).appendingPathComponent(sub),
                        tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier1LogCooldown,
                        appId: identity.appId, appName: identity.appName, displayGroup: nil,
                        bundlePath: identity.bundlePath, extraProcs: extra, minSize: 256 * 1024, subType: ""
                    ))
                }
                for sub in CleanSafetyGuard.tier2SensitiveAppSupportSubdirs {
                    specs.append(FilesystemCandidateSpec(
                        id: "app:appsup:t2:\(folder):\(sub)", category: "apps",
                        name: "\(identity.appName) \(sub)（含网页状态）",
                        detail: "⚠ 可能包含内嵌登录态或离线存储，清理后需重新登录 (\(folder)/\(sub))",
                        path: (folderPath as NSString).appendingPathComponent(sub),
                        tier: 2, cleanKind: "skeleton-leaf-clean", cooldown: 0,
                        appId: identity.appId, appName: identity.appName, displayGroup: nil,
                        bundlePath: identity.bundlePath, extraProcs: [], minSize: 512 * 1024, subType: ""
                    ))
                }
        }

        // 3. ~/Library/Caches/<entry>（排除 Homebrew / google / pip / jetbrains，由专用插件或 Brew 接管）
        let excludedCaches = Set([
            URL(fileURLWithPath: BrewCore.shared.cacheDir).standardizedFileURL.path.lowercased(),
            "\(userLib)/Caches/google".lowercased(),
            "\(userLib)/Caches/pip".lowercased(),
            "\(userLib)/Caches/jetbrains".lowercased()
        ])
        let cachesRoot = "\(userLib)/Caches"
        for dirEntry in engine.listImmediateSubdirectories(at: cachesRoot, token: context.token) where !guarder.isHardBlacklistedName(dirEntry.name) {
            let entry = dirEntry.name
            let full = dirEntry.path
            if excludedCaches.contains(full.lowercased()) { continue }
            let identity = guarder.resolveAppIdentity(for: entry, installed: installedApps)
            let isHighCost = guarder.isHighCostDevCache(entry)
            let looksReverseDNS = entry.contains(".") && !entry.hasPrefix(".")
            let orphanCandidate = context.runtime.spotlightHealthy
                && looksReverseDNS && !identity.matchedInstalled
                && !installedApps.allBundleIds.contains(entry.lowercased()) && !isHighCost
            specs.append(FilesystemCandidateSpec(
                id: "app:cache:\(entry)", category: "apps",
                name: orphanCandidate ? "\(identity.appName) 孤儿缓存" : "\(identity.appName) 本地缓存",
                detail: orphanCandidate ? "已卸载应用遗留的孤儿缓存 (~/Library/Caches/\(entry))" : "第三方应用本地缓存 (~/Library/Caches/\(entry))",
                path: full,
                tier: orphanCandidate ? 0 : 1, cleanKind: "skeleton-leaf-clean",
                cooldown: CleanCore.tier0CacheCooldown, appId: identity.appId, appName: identity.appName,
                displayGroup: nil, bundlePath: identity.bundlePath, extraProcs: [], minSize: 256 * 1024, subType: ""
            ))
        }

        // 4. ~/Library/WebKit/<bundleId> → Tier 2
        let webkitRoot = "\(userLib)/WebKit"
        for dirEntry in engine.listImmediateSubdirectories(at: webkitRoot, token: context.token) where !guarder.isHardBlacklistedName(dirEntry.name) {
            let entry = dirEntry.name
            let identity = guarder.resolveAppIdentity(for: entry, installed: installedApps)
            specs.append(FilesystemCandidateSpec(
                id: "app:webkit:\(entry)", category: "apps",
                name: "\(identity.appName) WebKit 站点数据",
                detail: "⚠ 包含 WKWebView LocalStorage、IndexedDB 与登录态，删除可能导致账号退出",
                path: dirEntry.path,
                tier: 2, cleanKind: "skeleton-leaf-clean", cooldown: 0,
                appId: identity.appId, appName: identity.appName, displayGroup: nil,
                bundlePath: identity.bundlePath, extraProcs: [], minSize: 256 * 1024, subType: ""
            ))
        }

        // 5. ~/Library/Saved Application State/<bundleId>.savedState → Tier 1
        let savedStateRoot = "\(userLib)/Saved Application State"
        for dirEntry in engine.listImmediateSubdirectories(at: savedStateRoot, token: context.token) where dirEntry.name.hasSuffix(".savedState") {
            let entry = dirEntry.name
            let rawBid = String(entry.dropLast(".savedState".count))
            guard !guarder.isHardBlacklistedName(rawBid) else { continue }
            let identity = guarder.resolveAppIdentity(for: rawBid, installed: installedApps)
            specs.append(FilesystemCandidateSpec(
                id: "app:savedstate:\(rawBid)", category: "apps",
                name: "\(identity.appName) 窗口恢复状态",
                detail: "清除后应用下次打开不会恢复上次的标签页与窗口位置（需按需手动勾选）",
                path: dirEntry.path,
                tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier0CacheCooldown,
                appId: identity.appId, appName: identity.appName, displayGroup: nil,
                bundlePath: identity.bundlePath, extraProcs: [], minSize: 100 * 1024, subType: ""
            ))
        }
        return specs
    }
}

/// 公共插件 2：~/Library/Containers 沙盒缓存与临时文件
final class PublicSandboxCachePlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.public.sandbox",
            displayName: "沙盒应用缓存与临时文件",
            priority: 230,
            category: "apps"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let guarder = CleanSafetyGuard.shared
        let containersRoot = "\(context.userLibReal)/Containers"
        let containers = UnifiedFastSearchEngine.shared.listImmediateSubdirectories(at: containersRoot, token: context.token)
        guard !containers.isEmpty else { return [] }

        for cEntry in containers where !guarder.isHardBlacklistedName(cEntry.name) {
            let bid = cEntry.name
            let identity = guarder.resolveAppIdentity(for: bid, installed: context.installedApps)
            let base = cEntry.path
            specs.append(FilesystemCandidateSpec(
                id: "app:container-cache:\(bid)", category: "apps",
                name: "\(identity.appName) 沙盒缓存",
                detail: "仅清理沙盒 Caches 内部过期叶文件，保留 containermanagerd 目录骨架",
                path: "\(base)/Data/Library/Caches",
                tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier0CacheCooldown,
                appId: identity.appId, appName: identity.appName, displayGroup: nil,
                bundlePath: identity.bundlePath, extraProcs: [], minSize: 256 * 1024, subType: ""
            ))
            specs.append(FilesystemCandidateSpec(
                id: "app:container-tmp:\(bid)", category: "apps",
                name: "\(identity.appName) 沙盒临时文件",
                detail: "仅清理过期普通临时文件，自动跳过活跃 Socket 与单实例锁文件",
                path: "\(base)/Data/tmp",
                tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier0CacheCooldown,
                appId: identity.appId, appName: identity.appName, displayGroup: nil,
                bundlePath: identity.bundlePath, extraProcs: [], minSize: 256 * 1024, subType: ""
            ))
        }
        return specs
    }
}

/// 公共插件 3：~/Library/Logs 用户应用运行日志
final class PublicLogsCleanPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.public.logs",
            displayName: "用户应用运行日志",
            priority: 220,
            category: "system"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let guarder = CleanSafetyGuard.shared
        let logsRoot = "\(context.userLibReal)/Logs"
        let logEntries = UnifiedFastSearchEngine.shared.listImmediateEntries(at: logsRoot, token: context.token)
        guard !logEntries.isEmpty else { return [] }

        for logEntry in logEntries where !guarder.isHardBlacklistedName(logEntry.name) {
            let entry = logEntry.name
            let full = logEntry.path
            let isDir = logEntry.isDir
            guard !guarder.isDangerousFileObject(full) else { continue }
            let identity = guarder.resolveAppIdentity(for: entry, installed: context.installedApps)
            let label = identity.appName.lowercased() == entry.lowercased()
                ? "\(entry) 历史日志"
                : "\(identity.appName) (\(entry)) 历史日志"
            specs.append(FilesystemCandidateSpec(
                id: "sys:log:\(entry)", category: "system", name: label,
                detail: isDir
                    ? "仅清理超过 14 天的历史日志叶文件，永久保留目录骨架 (~/Library/Logs/\(entry))"
                    : "运行日志文件 (~/Library/Logs/\(entry))",
                path: full, tier: 1,
                cleanKind: isDir ? "skeleton-leaf-clean" : "trash-file",
                cooldown: CleanCore.tier1LogCooldown, appId: identity.appId, appName: identity.appName,
                displayGroup: "用户应用运行日志 (~/Library/Logs)", bundlePath: identity.bundlePath,
                extraProcs: [], minSize: 100 * 1024, subType: ""
            ))
        }
        return specs
    }
}

/// 公共插件 4：Xcode DerivedData / pip 缓存与 ~/Downloads 懒加载
final class PublicDevAndDownloadsPlugin: BaseFilesystemCleanPlugin {

    init() {
        super.init(
            id: "plugin.public.dev_downloads",
            displayName: "开发缓存与下载文件夹",
            priority: 210,
            category: "system"
        )
    }

    override func locateCandidates(context: ScanExecutionContext) -> [FilesystemCandidateSpec] {
        var specs: [FilesystemCandidateSpec] = []
        let engine = UnifiedFastSearchEngine.shared
        let guarder = CleanSafetyGuard.shared
        let userLib = context.userLibReal

        let derivedRoot = "\(userLib)/Developer/Xcode/DerivedData"
        for projEntry in engine.listImmediateSubdirectories(at: derivedRoot, token: context.token) where projEntry.name != "ModuleCache.noindex" {
            let proj = projEntry.name
            specs.append(FilesystemCandidateSpec(
                id: "sys:xcode-derived:\(proj)", category: "system",
                name: "Xcode 编译缓存 · \(proj)",
                detail: "按项目清理可再生构建产物（含 SourcePackages 依赖检出）",
                path: projEntry.path,
                tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier0CacheCooldown,
                appId: "com.apple.dt.Xcode", appName: "Xcode", displayGroup: "Xcode 编译缓存 (DerivedData)",
                bundlePath: nil, extraProcs: ["xcode", "xcodebuild", "sourcekitservice", "swift-frontend", "clang"],
                minSize: 1024 * 1024, subType: ""
            ))
        }
        specs.append(FilesystemCandidateSpec(
            id: "sys:pip", category: "system", name: "pip 下载缓存",
            detail: "Python pip 安装包本地缓存", path: "\(userLib)/Caches/pip",
            tier: 1, cleanKind: "skeleton-leaf-clean", cooldown: CleanCore.tier0CacheCooldown,
            appId: "dev:pip", appName: "Python pip", displayGroup: nil, bundlePath: nil,
            extraProcs: ["pip", "pip3", "python", "python3"], minSize: 1024 * 1024, subType: ""
        ))

        if context.includeDownloads {
            let dlDir = "\(context.homeReal)/Downloads"
            for dlEntry in engine.listImmediateEntries(at: dlDir, token: context.token) {
                let entry = dlEntry.name
                let full = dlEntry.path
                let isDir = dlEntry.isDir
                guard !guarder.isDangerousFileObject(full) else { continue }
                let ext = (entry as NSString).pathExtension.lowercased()
                let (subType, kindLabel) = CleanCore.classifyDownloadSubType(entry: entry, isDir: isDir)
                specs.append(FilesystemCandidateSpec(
                    id: "dl:\(entry)", category: "downloads", name: entry,
                    detail: "下载文件夹 · \(kindLabel)（个人文件，绝不自动推荐）", path: full,
                    tier: 2, cleanKind: isDir ? "trash-dir" : "trash-file",
                    cooldown: 0, appId: nil, appName: (ext == "app") ? entry : nil, displayGroup: nil,
                    bundlePath: (ext == "app") ? full : nil,
                    extraProcs: [], minSize: 1, subType: subType
                ))
            }
        }
        return specs
    }
}


