import Foundation
import AppKit
import Darwin

/// 运行时活跃度实时快照（供扫描期与执行前 TOCTOU 复检复用）
struct RuntimeActivitySnapshot {
    let runningBundleIds: Set<String>
    let runningExecPaths: Set<String>
    let openVnodePaths: Set<String>
    let openDirRoots: Set<String>       // 已打开文件所在的直接父目录与 Application Support/<App> 根
    let mountedImagePaths: Set<String>
    let spotlightHealthy: Bool

    func hasOpenHandle(under dirPath: String) -> Bool {
        let lower = URL(fileURLWithPath: dirPath).resolvingSymlinksInPath().path.lowercased()
        let prefix = lower.hasSuffix("/") ? lower : lower + "/"
        if openDirRoots.contains(lower) { return true }
        return openVnodePaths.contains { $0 == lower || $0.hasPrefix(prefix) }
    }

    func hasRunningExecutable(matchingTokens tokens: Set<String>, bundlePath: String?) -> Bool {
        if let bp = bundlePath?.lowercased(), !bp.isEmpty {
            let prefix = bp.hasSuffix("/") ? bp : bp + "/"
            if runningExecPaths.contains(where: { $0.hasPrefix(prefix) }) {
                return true
            }
        }
        guard !tokens.isEmpty else { return false }
        for exec in runningExecPaths {
            let last = (exec as NSString).lastPathComponent
            if tokens.contains(last) { return true }
        }
        return false
    }
}

/// 单遍目录扫描度量结果（体积 + 递归叶 mtime + 危险对象标记 + 限流保守标志）
struct DirectoryMetrics {
    var totalSize: Int64
    var latestLeafModifiedAt: Double?
    var leafFileCount: Int
    var containsSocketOrDataless: Bool
    var hitScanLimit: Bool              // 超出安全扫描阈值时按 Fail-Closed 视为活跃，禁止自动推荐
}

/// 已安装应用多维度索引
struct InstalledAppIndex {
    struct Entry {
        let canonicalId: String         // 规范化 BundleID
        let displayName: String
        let bundlePath: String?
        let tokenSet: Set<String>       // 去通用段后的词元集，如 {"mihomo", "party"}
    }

    var byBundleId: [String: Entry]
    var byNormName: [String: Entry]
    var byURLScheme: [String: Entry]
    var byTokenSignature: [String: Entry] // 排序后词元签名，精确匹配词序颠倒（party.mihomo.app <-> mihomo-party）
    var allBundleIds: Set<String>
}

/// 垃圾清理底层安全规则库与六重闸门探针
final class CleanSafetyGuard {

    static let shared = CleanSafetyGuard()

    private let fm = FileManager.default
    private let runner = ProcessRunner.shared

    private init() {}

    // MARK: - 四级分级白名单与 Tier 3 永久硬黑名单

    /// Tier 3：不以 com.apple. 开头但属于 macOS 系统核心服务的缓存目录（永不展示与操作）
    static let nonApplePrefixSystemCaches: Set<String> = [
        "cloudkit", "geoservices", "metadata", "audiounitcache", "homekit",
        "passkit", "familycircle", "siritts", "voicetrigger", "spotlight",
        "coresymbolication", "fontregistry", "quicklook", "icloud"
    ]

    /// Tier 3：网络代理、VPN、TUN 与防火墙关键运行目录关键词（永不自动触碰以防断网与 ENOENT 崩溃）
    static let protectedProxyAndVPNKeywords: [String] = [
        "mihomo", "clash", "clashx", "clash-verge", "clash_verge",
        "surge", "tailscale", "littlesnitch", "little snitch",
        "shadowrocket", "shadowsocks", "sing-box", "singbox",
        "v2ray", "nekoray", "flclash", "verge-rev", "hiddify",
        "proxyman", "charles", "wireguard", "openvpn", "mullvad"
    ]

    /// Tier 3：系统敏感目录、凭证、AI 核心状态及工具自身目录（永不展示与操作）
    static let protectedSystemAndSelfNames: Set<String> = [
        "apple", "crashreporter", "mobilesync", "clouddocs", "addressbook",
        "callhistorydb", "dock", "knowledge", "syncservices", "icdd", "fileprovider",
        "keychains", "mobile documents", "cloudstorage", "daemon containers",
        "brewmanager", "com.brewmanager", "com.apple.bird", "com.apple.nsurlsessiond",
        "com.apple.safari", "safari", "codex", "com.openai.codex", "qodercn"
    ]

    /// Tier 0：Electron / Chromium 应用中严格确认纯可再生的渲染与字节码缓存子目录
    static let tier0ElectronCacheSubdirs: [String] = [
        "GPUCache",
        "Code Cache",
        "ShaderCache",
        "DawnCache",
        "DawnGraphiteCache",
        "DawnWebGPUCache",
        "CachedData",
        "Cache/Cache_Data"
    ]

    /// Tier 1：需按需手动勾选的应用日志与崩溃报告子目录（严禁进 Tier 0）
    static let tier1AppSupportSubdirs: [String] = [
        "logs",
        "Crashpad/completed",
        "Crashpad/pending"
    ]

    /// Tier 2：含内嵌登录态、Storage Buckets 或 WebView 离线存储的高敏感子目录（原误标为 safe，已降级）
    static let tier2SensitiveAppSupportSubdirs: [String] = [
        "WebStorage",
        "CacheStorage",
        "Service Worker/CacheStorage"
    ]

    /// Tier 1：高重建成本的开发/测试/模型/自动更新缓存目录关键词（不得自动勾选）
    static let tier1HighCostCacheKeywords: [String] = [
        "jetbrains", "ms-playwright", "playwright", "swiftpm", "org.swift.swiftpm",
        "uv", "pnpm", "yarn", "pip", "gradle", "maven", "go-build", "cargo",
        "huggingface", "ollama", "shipit", "squirrel", "homebrew", "cocoapods",
        "carthage", "cypress", "puppeteer", "electron-builder"
    ]

    /// JetBrains IDE 允许清理的缓存子目录白名单（严格排除 LocalHistory、projects、fileHistory、.pid/.home/.appinfo 等非缓存数据）
    static let jetbrainsSafeCacheSubdirs: [(subdir: String, label: String, detail: String, tier: Int)] = [
        ("caches", "通用文件缓存", "JetBrains IDE 可再生通用文件与字节码缓存", 1),
        ("jcef_cache", "内置浏览器缓存", "JetBrains 内置 JCEF 浏览器网页与资源缓存", 1),
        ("tmp", "临时缓存文件", "JetBrains IDE 临时文件", 1),
        ("icon-cache", "图标缓存", "JetBrains IDE 界面与文件类型图标缓存", 1),
        ("splash", "启动闪屏缓存", "JetBrains IDE 启动画面缓存", 1),
        ("index", "代码索引缓存", "⚠ 清理后下次打开项目需重新建立索引（耗时较长）", 2),
        ("vcs-log", "VCS 提交日志索引", "⚠ 清理后需重新构建 Git/VCS 提交历史索引", 2),
        ("python_stubs", "Python 扩展存根缓存", "⚠ 清理后需重新生成 Python 二进制模块补全存根", 2),
        ("python_packages", "Python 包元数据缓存", "Python 解释器包元数据缓存，清理后将重新扫描", 2),
        ("full-line", "本地补全模型缓存", "Full Line 本地代码补全模型与状态缓存", 2),
        ("global-model-cache", "AI 补全模型缓存", "JetBrains 本地模型缓存", 2)
    ]

    private static let jetbrainsSafeCacheSubdirSet: Set<String> = Set(jetbrainsSafeCacheSubdirs.map { $0.subdir })

    /// 知名主流非 Safari 浏览器纯 HTTP 磁盘缓存规格（仅限 Tier 0 候选，需通过全部闸门）
    static let tier0BrowserSpecs: [(id: String, appId: String, appName: String, name: String, relPath: String)] = [
        ("browser:chrome", "com.google.Chrome", "Google Chrome", "Google Chrome 网页缓存", "Caches/Google/Chrome"),
        ("browser:edge", "com.microsoft.edgemac", "Microsoft Edge", "Microsoft Edge 网页缓存", "Caches/Microsoft Edge"),
        ("browser:arc", "company.thebrowser.Browser", "Arc", "Arc 浏览器网页缓存", "Caches/company.thebrowser.Browser"),
        ("browser:firefox", "org.mozilla.firefox", "Firefox", "Firefox 网页缓存", "Caches/Firefox")
    ]

    /// 常见应用规范名映射（防止中英文名与目录名割裂）
    static let knownAppNames: [String: (id: String, name: String)] = [
        "com.tencent.xinwechat": ("com.tencent.xinwechat", "微信 (WeChat)"),
        "com.tencent.weworkmac": ("com.tencent.weworkmac", "企业微信 (WeCom)"),
        "com.alibaba.dingtalkmac": ("com.alibaba.dingtalkmac", "钉钉 (DingTalk)"),
        "dingtalkmac": ("com.alibaba.dingtalkmac", "钉钉 (DingTalk)"),
        "com.tencent.qq": ("com.tencent.qq", "QQ"),
        "com.electron.lark": ("com.bytedance.feishu", "飞书 (Feishu)"),
        "com.bytedance.feishu": ("com.bytedance.feishu", "飞书 (Feishu)"),
        "com.tencent.meeting": ("com.tencent.meeting", "腾讯会议"),
        "com.baidu.baidunetdisk-mac": ("com.baidu.baidunetdisk-mac", "百度网盘"),
        "com.google.chrome": ("com.google.Chrome", "Google Chrome"),
        "com.microsoft.edgemac": ("com.microsoft.edgemac", "Microsoft Edge"),
        "company.thebrowser.browser": ("company.thebrowser.Browser", "Arc"),
        "org.mozilla.firefox": ("org.mozilla.firefox", "Firefox"),
        "com.microsoft.vscode": ("com.microsoft.VSCode", "Visual Studio Code"),
        "code": ("com.microsoft.VSCode", "Visual Studio Code"),
        "com.todesktop.230313mzl4w4u92": ("com.todesktop.230313mzl4w4u92", "Cursor"),
        "cursor": ("com.todesktop.230313mzl4w4u92", "Cursor"),
        "party.mihomo.app": ("party.mihomo.app", "Clash Party"),
        "mihomo-party": ("party.mihomo.app", "Clash Party")
    ]

    /// 判断目录名或路径是否命中 Tier 3 永久硬黑名单
    func isHardBlacklistedName(_ rawName: String) -> Bool {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower.hasPrefix(".") { return true }
        if lower.hasPrefix("com.apple.") || lower.hasPrefix("group.com.apple.") { return true }
        if Self.nonApplePrefixSystemCaches.contains(lower) { return true }
        if Self.protectedSystemAndSelfNames.contains(lower) { return true }
        if Self.protectedProxyAndVPNKeywords.contains(where: { lower.contains($0) }) { return true }
        return false
    }

    func isHighCostDevCache(_ rawName: String) -> Bool {
        let lower = rawName.lowercased()
        return Self.tier1HighCostCacheKeywords.contains { lower.contains($0) }
    }

    // MARK: - 闸门 1：内核 lstat 危险对象拦截 + 祖先实路径防火墙

    func isDangerousFileObject(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if url.lastPathComponent.hasSuffix(".icloud") { return true }

        var st = stat()
        guard lstat(path, &st) == 0 else { return true }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK || fileType == S_IFSOCK || fileType == S_IFIFO {
            return true
        }

        // SF_DATALESS (0x40000000) | SF_RESTRICTED (SIP) | UF_IMMUTABLE | SF_IMMUTABLE
        let datalessFlag: UInt32 = 0x4000_0000
        let forbiddenFlags = datalessFlag | UInt32(SF_RESTRICTED) | UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
        if (st.st_flags & forbiddenFlags) != 0 {
            return true
        }

        if let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .ubiquitousItemDownloadingStatusKey]) {
            if values.isAliasFile == true || values.ubiquitousItemDownloadingStatus == .notDownloaded {
                return true
            }
        }
        return false
    }

    /// 强路径防火墙：词法校验 + 父链实路径解析（防软链逃逸）+ Tier 3 硬黑名单阻断
    func isSafeCleanPath(_ rawPath: String) -> Bool {
        let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let clean = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard clean.hasPrefix(homeReal + "/") || clean.hasPrefix(NSHomeDirectory() + "/") else {
            return false
        }

        // 绝对禁止触碰工具自身隔离区、历史清单与日志目录
        let selfAppSupport = "\(homeReal)/Library/Application Support/BrewManager"
        let selfLogs = "\(homeReal)/Library/Logs/BrewManager"
        let parentPath = (clean as NSString).deletingLastPathComponent
        let parentReal = URL(fileURLWithPath: parentPath).resolvingSymlinksInPath().path
        let leafName = (clean as NSString).lastPathComponent
        let effectiveReal = (parentReal as NSString).appendingPathComponent(leafName)

        for forbidden in [selfAppSupport, selfLogs, "\(homeReal)/Library/Keychains", "\(homeReal)/Library/Mobile Documents", "\(homeReal)/Library/CloudStorage", "\(homeReal)/Library/Daemon Containers"] {
            if effectiveReal == forbidden || effectiveReal.hasPrefix(forbidden + "/") {
                return false
            }
        }

        let allowedRoots: [String] = [
            "\(homeReal)/Library/Caches",
            "\(homeReal)/Library/Logs",
            "\(homeReal)/Library/Developer/Xcode/DerivedData",
            "\(homeReal)/Library/Containers",
            "\(homeReal)/Library/Application Support",
            "\(homeReal)/Library/WebKit",
            "\(homeReal)/Library/Saved Application State",
            "\(homeReal)/Downloads",
            URL(fileURLWithPath: BrewCore.shared.cacheDir).resolvingSymlinksInPath().path
        ]

        // 实解析后的父目录必须严格处于允许清理的根目录之一（且绝不能把根目录本身当删除对象）
        guard let matchedRoot = allowedRoots.first(where: { root in
            effectiveReal != root && effectiveReal.hasPrefix(root + "/")
        }) else {
            return isSafeDeepSpecializedPath(effectiveReal, homeReal: homeReal)
        }

        let rel = String(effectiveReal.dropFirst(matchedRoot.count + 1))
        let comps = rel.split(separator: "/").map(String.init)
        guard let topSegment = comps.first, !topSegment.isEmpty else { return false }

        if matchedRoot != "\(homeReal)/Downloads" {
            if isHardBlacklistedName(topSegment) {
                return false
            }
            if matchedRoot == "\(homeReal)/Library/Containers" {
                guard comps.count >= 3 else { return false }
                let tail = comps.dropFirst().joined(separator: "/")
                let bidLower = topSegment.lowercased()
                let isStandardSandboxCache = tail == "Data/Library/Caches" || tail.hasPrefix("Data/Library/Caches/")
                    || tail == "Data/tmp" || tail.hasPrefix("Data/tmp/")
                let isWeChatData = bidLower == "com.tencent.xinwechat" && (
                    tail.hasPrefix("Data/Library/Application Support/com.tencent.xinWeChat/")
                    || tail.hasPrefix("Data/Documents/xwechat_files/")
                )
                let isWeComData = bidLower == "com.tencent.weworkmac" && (
                    tail.hasPrefix("Data/Documents/Profiles/")
                    || tail == "Data/Library/Application Support/WXWork"
                    || tail.hasPrefix("Data/Library/Application Support/WXWork/")
                )
                guard isStandardSandboxCache || isWeChatData || isWeComData else { return false }
            }

            if matchedRoot == "\(homeReal)/Library/Application Support" {
                guard comps.count >= 2 else { return false }
                let tail = comps.dropFirst().joined(separator: "/")
                let allowedSubdirs = Self.tier0ElectronCacheSubdirs
                    + Self.tier1AppSupportSubdirs
                    + Self.tier2SensitiveAppSupportSubdirs
                    + ["Cache", "Caches"]
                let matchesSub = allowedSubdirs.contains { sub in
                    tail == sub || tail.hasPrefix(sub + "/")
                }
                guard matchesSub || isSafeDeepSpecializedPath(effectiveReal, homeReal: homeReal) else { return false }
            }

            if matchedRoot == "\(homeReal)/Library/Caches" && topSegment.lowercased() == "jetbrains" {
                guard comps.count >= 3, Self.jetbrainsSafeCacheSubdirSet.contains(comps[2]) else {
                    return false
                }
            }

            if matchedRoot == "\(homeReal)/Library/Saved Application State" {
                guard topSegment.hasSuffix(".savedState") else { return false }
            }
        }

        return true
    }

    // MARK: - 闸门 2 & 3：libproc 进程树 + 同 UID 活跃 FD + SingletonLock + hdiutil + Spotlight 探针

    func captureRuntimeSnapshot(includeMountedImages: Bool = true, checkSpotlight: Bool = false) -> RuntimeActivitySnapshot {
        let runningBundles = collectRunningBundleIds()
        let (execPaths, openPaths, openRoots) = captureLibprocProcessAndOpenVnodes()
        let mounted = includeMountedImages ? collectMountedDiskImagePaths() : []
        let spotlightOk = checkSpotlight ? isSpotlightHealthy() : true
        return RuntimeActivitySnapshot(
            runningBundleIds: runningBundles,
            runningExecPaths: execPaths,
            openVnodePaths: openPaths,
            openDirRoots: openRoots,
            mountedImagePaths: mounted,
            spotlightHealthy: spotlightOk
        )
    }

    private func collectRunningBundleIds() -> Set<String> {
        let work: () -> Set<String> = {
            var set = Set<String>()
            for app in NSWorkspace.shared.runningApplications {
                if let bid = app.bundleIdentifier?.lowercased(), !bid.isEmpty {
                    set.insert(bid)
                }
            }
            return set
        }
        return Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }

    private func captureLibprocProcessAndOpenVnodes() -> (Set<String>, Set<String>, Set<String>) {
        var execPaths = Set<String>()
        var openPaths = Set<String>()
        var openDirRoots = Set<String>()

        let myUid = getuid()
        let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path.lowercased()
        let homePrefix = homeReal + "/"
        let appSupPrefix = homeReal + "/library/application support/"

        let estimatedPidCount = proc_listallpids(nil, 0)
        guard estimatedPidCount > 0 else { return (execPaths, openPaths, openDirRoots) }
        let capacity = Int(estimatedPidCount) * 2 + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.stride)
        let actualPidCount = proc_listallpids(&pids, bufferBytes)
        guard actualPidCount > 0 else { return (execPaths, openPaths, openDirRoots) }
        let pidLoopEnd = min(Int(actualPidCount), capacity)

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let bsdInfoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let vnodeInfoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)

        for i in 0..<pidLoopEnd {
            let pid = pids[i]
            guard pid > 0 else { continue }

            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            if pathLen > 0 {
                execPaths.insert(String(cString: pathBuf).lowercased())
            }

            var bsdInfo = proc_bsdinfo()
            let bsdRet = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdInfoSize)
            guard bsdRet == bsdInfoSize, bsdInfo.pbi_uid == myUid else { continue }

            let fdBytesNeeded = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytesNeeded > 0 else { continue }
            let fdCapacity = Int(fdBytesNeeded) / fdStride + 32
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCapacity)
            let gotBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fdCapacity * fdStride))
            guard gotBytes > 0 else { continue }
            let actualFdCount = min(Int(gotBytes) / fdStride, fdCapacity)

            for j in 0..<actualFdCount where Int32(fds[j].proc_fdtype) == PROX_FDTYPE_VNODE {
                var vnode = vnode_fdinfowithpath()
                let vRet = proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeInfoSize)
                if vRet > 0 {
                    let fdPath = withUnsafePointer(to: &vnode.pvip.vip_path) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                            String(cString: $0)
                        }
                    }
                    let lower = fdPath.lowercased()
                    if lower.hasPrefix(homePrefix) {
                        openPaths.insert(lower)
                        let parent = (lower as NSString).deletingLastPathComponent
                        openDirRoots.insert(parent)
                        if lower.hasPrefix(appSupPrefix) {
                            let rel = String(lower.dropFirst(appSupPrefix.count))
                            if let appDir = rel.split(separator: "/").first {
                                openDirRoots.insert(appSupPrefix + String(appDir))
                            }
                        }
                    }
                }
            }
        }

        return (execPaths, openPaths, openDirRoots)
    }

    func hasActiveChromiumSingletonLock(near path: String) -> Bool {
        var cursor = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<3 {
            let lockPath = cursor.appendingPathComponent("SingletonLock").path
            if let target = try? fm.destinationOfSymbolicLink(atPath: lockPath),
               let dash = target.lastIndex(of: "-"),
               let pid = Int32(target[target.index(after: dash)...]),
               pid > 0 {
                if kill(pid, 0) == 0 || errno == EPERM {
                    return true
                }
            }
            let next = cursor.deletingLastPathComponent()
            if next.path == cursor.path { break }
            cursor = next
        }
        return false
    }

    func hasActiveSQLiteWAL(in dirPath: String, withinSeconds: TimeInterval = 3600) -> Bool {
        guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { return false }
        let now = Date().timeIntervalSince1970
        for name in entries where name.hasSuffix("-wal") || name.hasSuffix("-shm") {
            let full = (dirPath as NSString).appendingPathComponent(name)
            if let v = try? URL(fileURLWithPath: full).resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = v.contentModificationDate?.timeIntervalSince1970,
               (now - mtime) < withinSeconds {
                return true
            }
        }
        return false
    }

    func collectMountedDiskImagePaths() -> Set<String> {
        var mounted = Set<String>()
        guard let res = try? runner.runTool("/usr/bin/hdiutil", ["info", "-plist"], timeout: 5),
              res.succeeded,
              let data = res.stdout.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            return mounted
        }
        for im in images {
            if let raw = im["image-path"] as? String, !raw.isEmpty {
                let decoded = raw.removingPercentEncoding ?? raw
                let std = URL(fileURLWithPath: decoded).resolvingSymlinksInPath().path.lowercased()
                mounted.insert(std)
                mounted.insert(URL(fileURLWithPath: raw).standardizedFileURL.path.lowercased())
            }
        }
        return mounted
    }

    func isSpotlightHealthy() -> Bool {
        guard let res = try? runner.runTool("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == 'com.apple.finder'"], timeout: 4),
              res.succeeded else {
            return false
        }
        return res.stdout.contains("/System/Library/CoreServices/Finder.app")
    }

    // MARK: - 闸门 4：单遍递归叶文件体积与真实 latestLeafModifiedAt 采样

    func inspectDirectoryMetrics(
        at path: String,
        maxEntries: Int = 60_000,
        maxDepth: Int = 12
    ) -> DirectoryMetrics {
        FastAPFSScanner.shared.scanDirectory(
            at: path,
            maxEntries: maxEntries,
            maxDepth: maxDepth,
            collectTopLevelChildren: false
        ).toDirectoryMetrics()
    }

    // MARK: - 闸门 5：增强型应用身份解析

    static func normalizeAppToken(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: ".app", with: "")
            .replacingOccurrences(of: ".savedstate", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    static func extractMeaningfulTokens(_ raw: String) -> Set<String> {
        let stopWords: Set<String> = [
            "com", "org", "io", "net", "cn", "co", "app", "mac", "macos",
            "desktop", "client", "helper", "electron", "inc", "ltd", "dev"
        ]
        let lowered = raw.lowercased()
        let parts = lowered.split { ch in
            !(ch.isLetter || ch.isNumber)
        }.map(String.init)
        return Set(parts.filter { $0.count >= 2 && !stopWords.contains($0) })
    }

    static func tokenSignature(_ tokens: Set<String>) -> String? {
        guard tokens.count >= 2 else { return nil }
        return tokens.sorted().joined(separator: "|")
    }

    func discoverInstalledApps(home: String) -> InstalledAppIndex {
        var byBundleId: [String: InstalledAppIndex.Entry] = [:]
        var byNormName: [String: InstalledAppIndex.Entry] = [:]
        var byURLScheme: [String: InstalledAppIndex.Entry] = [:]
        var byTokenSig: [String: InstalledAppIndex.Entry] = [:]
        var allBids = Set<String>()

        for (k, v) in Self.knownAppNames {
            let tokens = Self.extractMeaningfulTokens(v.id).union(Self.extractMeaningfulTokens(k))
            let entry = InstalledAppIndex.Entry(canonicalId: v.id, displayName: v.name, bundlePath: nil, tokenSet: tokens)
            byBundleId[k.lowercased()] = entry
            byBundleId[v.id.lowercased()] = entry
            byNormName[Self.normalizeAppToken(v.name)] = entry
            if let sig = Self.tokenSignature(Self.extractMeaningfulTokens(v.id)) {
                byTokenSig[sig] = entry
            }
        }

        let appRoots = ["/Applications", "\(home)/Applications", "/Applications/Utilities"]
        for root in appRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entryName in entries where entryName.hasSuffix(".app") {
                let appPath = (root as NSString).appendingPathComponent(entryName)
                let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
                guard let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any],
                      let bid = dict["CFBundleIdentifier"] as? String,
                      !bid.isEmpty else { continue }

                let lowerBid = bid.lowercased()
                allBids.insert(lowerBid)
                if lowerBid.hasPrefix("com.apple.") { continue }

                let rawName = (dict["CFBundleDisplayName"] as? String)
                    ?? (dict["CFBundleName"] as? String)
                    ?? String(entryName.dropLast(4))
                let execName = (dict["CFBundleExecutable"] as? String) ?? ""
                let displayName = Self.knownAppNames[lowerBid]?.name ?? rawName
                let canonicalId = Self.knownAppNames[lowerBid]?.id ?? bid

                let bidTokens = Self.extractMeaningfulTokens(bid)
                let nameTokens = Self.extractMeaningfulTokens(rawName)
                let entry = InstalledAppIndex.Entry(
                    canonicalId: canonicalId,
                    displayName: displayName,
                    bundlePath: appPath,
                    tokenSet: bidTokens.union(nameTokens)
                )

                byBundleId[lowerBid] = entry
                byNormName[Self.normalizeAppToken(rawName)] = entry
                byNormName[Self.normalizeAppToken(String(entryName.dropLast(4)))] = entry
                if !execName.isEmpty {
                    byNormName[Self.normalizeAppToken(execName)] = entry
                }
                if let sig = Self.tokenSignature(bidTokens) {
                    byTokenSig[sig] = entry
                }
                if let sig2 = Self.tokenSignature(nameTokens) {
                    byTokenSig[sig2] = entry
                }

                if let urlTypes = dict["CFBundleURLTypes"] as? [[String: Any]] {
                    for ut in urlTypes {
                        if let schemes = ut["CFBundleURLSchemes"] as? [String] {
                            for sc in schemes where sc.count >= 4 {
                                let scLower = sc.lowercased()
                                if !["http", "https", "file", "mailto", "tel"].contains(scLower) {
                                    byURLScheme[scLower] = entry
                                }
                            }
                        }
                    }
                }
            }
        }

        // 采集 LaunchAgents / LaunchDaemons 与 Brew Caskroom 标识，防止后台代理或 Cask 工具缓存被误判为 Tier 0 孤儿
        let launchDirs = [
            "\(home)/Library/LaunchAgents",
            "/Library/LaunchAgents",
            "/Library/LaunchDaemons"
        ]
        for ldir in launchDirs {
            if let files = try? fm.contentsOfDirectory(atPath: ldir) {
                for f in files where f.hasSuffix(".plist") {
                    let base = String(f.dropLast(6)).lowercased()
                    if !base.isEmpty { allBids.insert(base) }
                    let ppath = (ldir as NSString).appendingPathComponent(f)
                    if let pdata = fm.contents(atPath: ppath),
                       let pdict = try? PropertyListSerialization.propertyList(from: pdata, options: [], format: nil) as? [String: Any] {
                        if let label = (pdict["Label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                            allBids.insert(label.lowercased())
                        }
                        if let prog = pdict["Program"] as? String, !prog.isEmpty {
                            allBids.insert((prog as NSString).lastPathComponent.lowercased())
                        } else if let args = pdict["ProgramArguments"] as? [String], let first = args.first, !first.isEmpty {
                            allBids.insert((first as NSString).lastPathComponent.lowercased())
                        }
                    }
                }
            }
        }
        for caskRoot in ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] {
            if let casks = try? fm.contentsOfDirectory(atPath: caskRoot) {
                for c in casks where !c.hasPrefix(".") {
                    allBids.insert(c.lowercased())
                }
            }
        }

        return InstalledAppIndex(
            byBundleId: byBundleId,
            byNormName: byNormName,
            byURLScheme: byURLScheme,
            byTokenSignature: byTokenSig,
            allBundleIds: allBids
        )
    }

    func resolveAppIdentity(for rawKey: String, installed: InstalledAppIndex) -> (appId: String, appName: String, bundlePath: String?, matchedInstalled: Bool) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if let hit = installed.byBundleId[lower] {
            return (hit.canonicalId, hit.displayName, hit.bundlePath, true)
        }
        let norm = Self.normalizeAppToken(trimmed)
        if let hit = installed.byNormName[norm] {
            return (hit.canonicalId, hit.displayName, hit.bundlePath, true)
        }
        if let hit = installed.byURLScheme[lower] {
            return (hit.canonicalId, hit.displayName, hit.bundlePath, true)
        }
        let keyTokens = Self.extractMeaningfulTokens(trimmed)
        if let sig = Self.tokenSignature(keyTokens), let hit = installed.byTokenSignature[sig] {
            return (hit.canonicalId, hit.displayName, hit.bundlePath, true)
        }
        for (bid, info) in installed.byBundleId where lower.hasPrefix(bid + ".") {
            return (info.canonicalId, info.displayName, info.bundlePath, true)
        }

        let fallbackName = trimmed.hasSuffix(".savedState")
            ? String(trimmed.dropLast(".savedState".count))
            : trimmed
        return (lower, fallbackName, nil, false)
    }

    /// 将 ~/Library/Caches/JetBrains/<IDE+Version>（如 PyCharm2024.1）解析为对应 IDE 应用身份
    func resolveJetBrainsIDEIdentity(dirName: String, installed: InstalledAppIndex) -> (appId: String, appName: String, bundlePath: String?, matchedInstalled: Bool) {
        let base = dirName.replacingOccurrences(of: #"[0-9]+(\.[0-9]+)*$"#, with: "", options: .regularExpression)
        let productMap: [String: String] = [
            "pycharm": "PyCharm",
            "pycharmce": "PyCharm CE",
            "intellijidea": "IntelliJ IDEA",
            "ideac": "IntelliJ IDEA CE",
            "webstorm": "WebStorm",
            "goland": "GoLand",
            "clion": "CLion",
            "datagrip": "DataGrip",
            "phpstorm": "PhpStorm",
            "rider": "Rider",
            "rubymine": "RubyMine",
            "rustrover": "RustRover",
            "dataspell": "DataSpell",
            "aqua": "Aqua",
            "androidstudio": "Android Studio",
            "fleet": "Fleet",
            "toolbox": "JetBrains Toolbox"
        ]
        let lookupKey = productMap[base.lowercased()] ?? (base.isEmpty ? dirName : base)
        let resolved = resolveAppIdentity(for: lookupKey, installed: installed)
        if resolved.matchedInstalled {
            return resolved
        }
        return ("com.jetbrains.\(base.lowercased())", lookupKey, nil, false)
    }

    func isAppOrToolRunning(
        appId: String?,
        bundlePath: String?,
        itemPath: String,
        extraProcessNames: Set<String> = [],
        runtime: RuntimeActivitySnapshot
    ) -> Bool {
        if !itemPath.isEmpty && runtime.hasOpenHandle(under: itemPath) {
            return true
        }
        if let appSupRoot = appSupportFolderRoot(for: itemPath) {
            if runtime.hasOpenHandle(under: appSupRoot) { return true }
            if hasActiveChromiumSingletonLock(near: itemPath) { return true }
        }

        if let aid = appId?.lowercased(), !aid.isEmpty {
            if runtime.runningBundleIds.contains(where: { $0 == aid || $0.hasPrefix(aid + ".") }) {
                return true
            }
        }

        if runtime.hasRunningExecutable(matchingTokens: extraProcessNames, bundlePath: bundlePath) {
            return true
        }

        return false
    }

    private func appSupportFolderRoot(for path: String) -> String? {
        let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let prefix = "\(homeReal)/Library/Application Support/"
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        guard std.hasPrefix(prefix) else { return nil }
        let rel = String(std.dropFirst(prefix.count))
        guard let first = rel.split(separator: "/").first else { return nil }
        return prefix + String(first)
    }
}
