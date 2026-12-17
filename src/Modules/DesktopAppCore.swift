import Darwin
import Foundation
import AppKit

/// 正常安装的桌面应用（非 Homebrew Cask 管理）扫描、更新检测、升级与精细化勾选卸载。
final class DesktopAppCore {

    static let shared = DesktopAppCore()

    struct UninstallOptions {
        /// 删除模式："trash"（默认：移至废纸篓）| "permanent"（永久删除）
        var deleteMode: String = "trash"
        /// 原厂脚本默认不自动勾选执行，仅当用户确认可信并主动勾选时执行
        var runNativeScript: Bool = false
        var resetNetwork: Bool = true
        /// 用户在弹窗中明确勾选要删除的关联文件夹/文件路径集合（nil 表示全部）
        var selectedPaths: Set<String>? = nil
        /// 用户在弹窗中明确勾选要重置的权限项 ID 集合（nil 表示全部）
        var selectedPermissionIds: Set<String>? = nil
    }

    private let fm = FileManager.default
    private let runner = ProcessRunner.shared

    /// 通用及 macOS Library 系统核心目录黑名单，绝不用于模糊目录匹配或作为删除目标
    private static let unsafeFolderNames: Set<String> = [
        "app", "apps", "application", "applications", "apple", "macos", "macosx", "darwin",
        "system", "library", "default", "defaults", "common", "shared", "public", "user", "users",
        "google", "microsoft", "adobe", "jetbrains", "tencent", "alibaba", "bytedance",
        "cloudkit", "knowledge", "caches", "cache", "logs", "log", "temp", "tmp",
        "crashreporter", "fileprovider", "mobilesync", "webkit", "httpstorages",
        "containers", "group containers", "preferences", "cookies", "launchagents", "launchdaemons",
        "client", "desktop", "helper", "agent", "service", "daemon", "pro", "lite", "plus",
        "git", "ssh", "gnupg", "zsh", "bash", "fish", "pip", "npm", "node", "python", "java", "go", "cargo",
        "keychains", "cloudstorage", "accounts", "mail", "messages", "notes", "photos", "calendars",
        "contacts", "homekit", "coredata", "metadata", "fonts", "fontcollections", "audio", "sounds",
        "colorpickers", "colorsync", "frameworks", "privateframeworks", "extensions", "systemextensions",
        "security", "updates", "installer", "receipts", "safari", "finder", "dock", "spotlight",
        "launchpad", "preferencepanes", "quicklook", "screen savers", "services", "spelling",
        "staging", "syncservices", "input methods", "keyboard layouts", "internet plug-ins",
        "directoryservices", "bluetooth", "wifi", "byhost", "diagnosticreports", "privilegedhelpertools",
        "addressbook", "clouddocs", "callhistorydb", "icdd", "animoji"
    ]

    /// macOS 核心 com.apple.* 命名空间永久保护名单，任何情况下禁止列为残留或删除
    private static let protectedAppleCorePrefixes: [String] = [
        "com.apple.tcc", "com.apple.sharedfilelist", "com.apple.launchservices", "com.apple.dock",
        "com.apple.finder", "com.apple.safari", "com.apple.cloudkit", "com.apple.bird",
        "com.apple.security", "com.apple.keychain", "com.apple.systempreferences",
        "com.apple.systemsettings", "com.apple.notificationcenter", "com.apple.controlcenter",
        "com.apple.windowserver", "com.apple.loginwindow", "com.apple.spotlight", "com.apple.mail",
        "com.apple.ichat", "com.apple.messages", "com.apple.notes", "com.apple.addressbook",
        "com.apple.ical", "com.apple.reminders", "com.apple.photos", "com.apple.apfs",
        "com.apple.networkextension", "com.apple.bluetooth", "com.apple.wifi", "com.apple.audio"
    ]

    /// 用户主目录 (~) 下绝不允许当作应用残留触碰的系统/个人核心目录
    private static let protectedHomeEntries: Set<String> = [
        "desktop", "documents", "downloads", "library", "movies", "music", "pictures", "public",
        "applications", "sites", "bin", "go", "projects", "github", "work", "workspace",
        ".trash", ".ds_store", ".cfusertextencoding", ".ssh", ".gnupg", ".git", ".gitconfig",
        ".zshrc", ".zprofile", ".zshenv", ".zsh_history", ".bashrc", ".bash_profile", ".profile",
        ".config", ".local", ".cache", ".npm", ".nvm", ".cargo", ".rustup", ".pyenv", ".conda",
        ".miniconda3", ".gradle", ".m2", ".kube", ".aws"
    ]

    /// macOS 当前用户的 Darwin 缓存根目录（如 /var/folders/xx/.../C）
    private static let darwinUserCacheDir: String? = {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = confstr(_CS_DARWIN_USER_CACHE_DIR, &buf, buf.count)
        guard len > 0 else { return nil }
        let raw = String(cString: buf)
        guard !raw.isEmpty else { return nil }
        return URL(fileURLWithPath: raw).standardizedFileURL.path
    }()

    private init() {}

    // MARK: - 扫描桌面应用

    func scan(brewSnapshot: ScanSnapshot?, previousCache: [String: DesktopAppInfo] = [:]) -> [DesktopAppInfo] {
        let managedPaths = collectBrewManagedAppPaths(from: brewSnapshot)
        let searchRoots = [
            "/Applications",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        ]

        var appPaths: [String] = []
        var seen = Set<String>()

        for root in searchRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let fullPath = (root as NSString).appendingPathComponent(entry)
                let lowerEntry = entry.lowercased()
                if lowerEntry.hasPrefix("uninstall ") || lowerEntry.hasSuffix(" uninstaller.app") {
                    continue
                }
                let std = URL(fileURLWithPath: fullPath).standardizedFileURL.path
                let key = std.lowercased()
                guard !seen.contains(key), !managedPaths.contains(key) else { continue }
                if let dest = try? fm.destinationOfSymbolicLink(atPath: fullPath),
                   dest.contains("/Caskroom/") {
                    continue
                }
                seen.insert(key)
                appPaths.append(fullPath)
            }
        }

        let lock = NSLock()
        var results: [DesktopAppInfo] = []
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated

        let selfBundlePath = Bundle.main.bundleURL.standardizedFileURL.path.lowercased()

        for path in appPaths {
            queue.addOperation {
                guard let info = self.readAppInfo(at: path, selfBundlePath: selfBundlePath, cached: previousCache[path]) else { return }
                lock.lock()
                results.append(info)
                lock.unlock()
            }
        }
        queue.waitUntilAllOperationsAreFinished()

        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func collectBrewManagedAppPaths(from snapshot: ScanSnapshot?) -> Set<String> {
        var set = Set<String>()
        guard let snapshot else { return set }
        for pkg in snapshot.packages where pkg.kind == "cask" {
            for p in pkg.extraPaths where p.hasSuffix(".app") {
                set.insert(URL(fileURLWithPath: p).standardizedFileURL.path.lowercased())
            }
        }
        return set
    }

    private func readAppInfo(at path: String, selfBundlePath: String, cached: DesktopAppInfo? = nil) -> DesktopAppInfo? {
        let bundleName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension

        let standardPlist = (path as NSString).appendingPathComponent("Contents/Info.plist")
        let wrappedPlist = (path as NSString).appendingPathComponent("WrappedBundle/Info.plist")
        let plistPath = fm.fileExists(atPath: standardPlist) ? standardPlist : wrappedPlist

        let plist = NSDictionary(contentsOfFile: plistPath) as? [String: Any] ?? [:]
        let bundleId = Self.sanitizeBundleId(plist["CFBundleIdentifier"] as? String ?? "")
        let shortVer = plist["CFBundleShortVersionString"] as? String ?? ""
        let buildVer = plist["CFBundleVersion"] as? String ?? ""
        let version = shortVer.isEmpty ? buildVer : shortVer
        let mainExec = plist["CFBundleExecutable"] as? String ?? ""
        let displayName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? bundleName

        let itunesPlistPath = (path as NSString).appendingPathComponent("Wrapper/iTunesMetadata.plist")
        let itunesPlist = NSDictionary(contentsOfFile: itunesPlistPath) as? [String: Any]
        var appStoreId = ""
        if let itemId = itunesPlist?["itemId"] as? NSNumber {
            appStoreId = itemId.stringValue
        }

        let hasReceipt = fm.fileExists(atPath: (path as NSString).appendingPathComponent("Contents/_MASReceipt/receipt"))
            || fm.fileExists(atPath: (path as NSString).appendingPathComponent("WrappedBundle/_MASReceipt/receipt"))

        if appStoreId.isEmpty && hasReceipt {
            if let mdls = try? runner.runTool("/usr/bin/mdls", ["-raw", "-name", "kMDItemAppStoreAdamID", path], timeout: 5),
               mdls.succeeded {
                let raw = mdls.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw != "(null)", Int64(raw) != nil {
                    appStoreId = raw
                }
            }
        }

        let feedURL = (plist["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let source: String
        if !appStoreId.isEmpty || hasReceipt || itunesPlist != nil {
            source = "appstore"
        } else if !feedURL.isEmpty {
            source = "sparkle"
        } else {
            source = "standalone"
        }

        let attrs = try? fm.attributesOfItem(atPath: path)
        let installedAt = ((attrs?[.creationDate] as? Date) ?? (attrs?[.modificationDate] as? Date))?.timeIntervalSince1970
        let lastUsedAt = (NSMetadataItem(url: URL(fileURLWithPath: path))?.value(forAttribute: "kMDItemLastUsedDate") as? Date)?.timeIntervalSince1970

        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        let ownerUid = (attrs?[.ownerAccountID] as? NSNumber)?.intValue ?? -1
        let requiresAdmin = ownerUid == 0 || !fm.isWritableFile(atPath: path)

        var uninstallable = true
        var protectionReason = ""
        if stdPath == selfBundlePath {
            uninstallable = false
            protectionReason = "当前正在运行的应用"
        } else if Self.isSIPProtected(path) || path.hasPrefix("/System/") || path == "/Applications/Safari.app" {
            uninstallable = false
            protectionReason = "macOS 系统应用受 SIP 保护"
        } else if bundleId.lowercased().hasPrefix("com.apple.") && source != "appstore" {
            uninstallable = false
            protectionReason = "Apple 系统内置组件受保护"
        }

        let isRunning = isAppCurrentlyRunning(bundleId: bundleId, stdAppPath: stdPath)
        let unchanged = (cached != nil && cached?.version == version && cached?.buildVersion == buildVer)
        let icon = (unchanged && cached?.icon != nil) ? cached?.icon : Scanner.iconDataURL(forAppPath: path)
        let nativeUninstaller = detectNativeUninstaller(at: path, appName: bundleName, mainExecutable: mainExec)

        return DesktopAppInfo(
            id: path,
            name: bundleName,
            displayName: displayName,
            bundleId: bundleId,
            version: version,
            buildVersion: buildVer,
            path: path,
            size: unchanged ? (cached?.size ?? -1) : -1,
            installedAt: installedAt,
            lastUsedAt: lastUsedAt,
            source: source,
            appStoreId: appStoreId,
            feedURL: feedURL,
            icon: icon,
            outdated: unchanged ? (cached?.outdated ?? false) : false,
            latestVersion: unchanged ? (cached?.latestVersion ?? "") : "",
            updateDownloadURL: unchanged ? (cached?.updateDownloadURL ?? "") : "",
            requiresAdmin: requiresAdmin,
            uninstallable: uninstallable,
            protectionReason: protectionReason,
            isRunning: isRunning,
            hasNativeUninstaller: nativeUninstaller != nil
        )
    }

    private func isAppCurrentlyRunning(bundleId: String, stdAppPath: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { proc in
            if !bundleId.isEmpty && proc.bundleIdentifier == bundleId { return true }
            if let bURL = proc.bundleURL?.standardizedFileURL.path.lowercased(),
               (bURL == stdAppPath || bURL.hasPrefix(stdAppPath + "/")) {
                return true
            }
            if let eURL = proc.executableURL?.standardizedFileURL.path.lowercased(),
               eURL.hasPrefix(stdAppPath + "/") {
                return true
            }
            return false
        }
    }

    // MARK: - 体积统计

    func computeSizes(
        for apps: [DesktopAppInfo],
        onProgress: @escaping (Int, Int) -> Void
    ) -> [String: Int64] {
        let lock = NSLock()
        var results: [String: Int64] = [:]
        let total = apps.count
        var finished = 0

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated

        for app in apps {
            queue.addOperation {
                let size = Scanner.directorySize(app.path)
                lock.lock()
                results[app.id] = size
                finished += 1
                let current = finished
                lock.unlock()
                onProgress(current, total)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return results
    }

    // MARK: - 检查更新

    struct UpdateCheckResult: Codable {
        var id: String
        var outdated: Bool
        var latestVersion: String
        var updateDownloadURL: String
        var note: String
    }

    func checkOutdated(apps: [DesktopAppInfo]) -> [UpdateCheckResult] {
        let lock = NSLock()
        var results: [UpdateCheckResult] = []
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        queue.qualityOfService = .userInitiated

        for app in apps {
            if app.source == "appstore" && !app.appStoreId.isEmpty {
                queue.addOperation {
                    if let res = self.checkAppStoreUpdate(app: app) {
                        lock.lock()
                        results.append(res)
                        lock.unlock()
                    }
                }
            } else if app.source == "sparkle" && !app.feedURL.isEmpty {
                queue.addOperation {
                    if let res = self.checkSparkleUpdate(app: app) {
                        lock.lock()
                        results.append(res)
                        lock.unlock()
                    }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return results
    }

    private func checkAppStoreUpdate(app: DesktopAppInfo) -> UpdateCheckResult? {
        for urlStr in [
            "https://itunes.apple.com/lookup?id=\(app.appStoreId)&country=cn",
            "https://itunes.apple.com/lookup?id=\(app.appStoreId)"
        ] {
            guard let url = URL(string: urlStr),
                  let data = fetchSync(url: url, timeout: 12),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["results"] as? [[String: Any]],
                  let first = list.first,
                  let remoteVer = first["version"] as? String,
                  !remoteVer.isEmpty else { continue }

            let outdated = Self.compareVersions(remoteVer, app.version) == .orderedDescending
            return UpdateCheckResult(
                id: app.id,
                outdated: outdated,
                latestVersion: outdated ? remoteVer : app.version,
                updateDownloadURL: "macappstore://apps.apple.com/app/id\(app.appStoreId)",
                note: ""
            )
        }
        return nil
    }

    private func checkSparkleUpdate(app: DesktopAppInfo) -> UpdateCheckResult? {
        guard let url = URL(string: app.feedURL),
              let data = fetchSync(url: url, timeout: 12) else { return nil }

        let parser = SparkleAppcastParser()
        guard let best = parser.parseBestItem(data: data) else { return nil }

        let remoteVer = best.shortVersion.isEmpty ? best.version : best.shortVersion
        guard !remoteVer.isEmpty else { return nil }

        let outdated: Bool
        if !app.version.isEmpty && !best.shortVersion.isEmpty {
            let cmp = Self.compareVersions(best.shortVersion, app.version)
            if cmp == .orderedSame && !best.version.isEmpty && !app.buildVersion.isEmpty {
                outdated = Self.compareVersions(best.version, app.buildVersion) == .orderedDescending
            } else {
                outdated = cmp == .orderedDescending
            }
        } else {
            outdated = Self.compareVersions(remoteVer, app.version) == .orderedDescending
        }

        return UpdateCheckResult(
            id: app.id,
            outdated: outdated,
            latestVersion: outdated ? remoteVer : app.version,
            updateDownloadURL: best.downloadURL,
            note: ""
        )
    }

    private func fetchSync(url: URL, timeout: TimeInterval) -> Data? {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("BrewManager/1.0", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        URLSession.shared.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                result = data
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 1)
        return result
    }

    // MARK: - 原厂卸载器探测

    func detectNativeUninstaller(at appPath: String, appName: String, mainExecutable: String? = nil) -> NativeUninstallerInfo? {
        let mainExecLower = (mainExecutable ?? appName).lowercased()
        let ignoredExts: Set<String> = ["dylib", "so", "framework", "strings", "nib", "storyboardc", "plist", "png", "icns", "pdf", "html", "css", "js", "json"]

        let subDirs = [
            "Contents/MacOS",
            "Contents/Resources",
            "Contents/SharedSupport",
            "Contents/Helpers",
            "Contents/Library"
        ]
        for rel in subDirs {
            let dir = (appPath as NSString).appendingPathComponent(rel)
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries {
                let lower = entry.lowercased()
                guard lower.contains("uninstall") else { continue }
                let full = (dir as NSString).appendingPathComponent(entry)

                if lower.hasSuffix(".app") {
                    return NativeUninstallerInfo(path: full, kind: "app", label: "内置官方卸载程序 (\(entry))")
                }
                if rel == "Contents/MacOS" && lower == mainExecLower {
                    continue
                }
                let ext = (entry as NSString).pathExtension.lowercased()
                if ignoredExts.contains(ext) { continue }

                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }

                if ["sh", "command", "tool"].contains(ext) || fm.isExecutableFile(atPath: full) {
                    return NativeUninstallerInfo(path: full, kind: "script", label: "内置官方卸载脚本 (\(entry))")
                }
            }
        }

        let siblingCandidates = [
            "/Applications/Uninstall \(appName).app",
            "/Applications/\(appName) Uninstaller.app",
            "/Applications/Uninstall \(appName)"
        ]
        for cand in siblingCandidates where fm.fileExists(atPath: cand) {
            let name = (cand as NSString).lastPathComponent
            if cand.lowercased().hasSuffix(".app") {
                return NativeUninstallerInfo(path: cand, kind: "app", label: "官方卸载程序 (\(name))")
            } else if fm.isExecutableFile(atPath: cand) {
                return NativeUninstallerInfo(path: cand, kind: "script", label: "官方卸载工具 (\(name))")
            }
        }

        if Self.isSafeFolderName(appName) {
            let vendorDir = "/Applications/\(appName)"
            if let entries = try? fm.contentsOfDirectory(atPath: vendorDir) {
                for entry in entries where entry.lowercased().contains("uninstall") {
                    let full = (vendorDir as NSString).appendingPathComponent(entry)
                    if entry.lowercased().hasSuffix(".app") {
                        return NativeUninstallerInfo(path: full, kind: "app", label: "官方卸载程序 (\(entry))")
                    }
                    if fm.isExecutableFile(atPath: full) || entry.lowercased().hasSuffix(".sh") {
                        return NativeUninstallerInfo(path: full, kind: "script", label: "官方卸载脚本 (\(appName)/\(entry))")
                    }
                }
            }
        }

        return nil
    }

    func openNativeUninstaller(app: DesktopAppInfo) -> Bool {
        guard let info = detectNativeUninstaller(at: app.path, appName: app.name) else { return false }
        let url = URL(fileURLWithPath: info.path)
        if info.kind == "app" {
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            return true
        }
        DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        return true
    }

    // MARK: - 应用深度足迹分析（插件、后台服务、同厂商防误伤边界、归一化名称）

    private struct BundleFootprint {
        var mainBundleId: String
        var pluginBundleIds: [String]
        var otherBundleIds: Set<String>
        var exclusiveHelperIds: [String]
        var safeFolderNames: [String]
        var exclusiveNormalizedTokens: Set<String>
        var teamId: String
        var teamSharedWithOtherApps: Bool
        var hasSystemExtension: Bool
        var hasNetworkExtension: Bool
        var hasLoginItem: Bool
        var infoPlist: [String: Any]

        /// 判断某个标识符/文件名是否归属另一款已安装应用（最长前缀优先，避免 com.ugreen.pro 误伤 com.ugreen.pro.client）
        func belongsToOtherApp(_ candidate: String) -> Bool {
            let lower = candidate.lowercased()
            let lowerMain = mainBundleId.lowercased()
            for other in otherBundleIds where !other.isEmpty {
                let matchesOther = (lower == other)
                    || lower.hasPrefix(other + ".")
                    || lower.hasSuffix("." + other)
                if matchesOther {
                    // 若当前应用 mainBundleId 比 other 更长且精确匹配当前应用（如卸载 com.ugreen.pro.client 时面对 com.ugreen.pro），归属当前应用
                    if !lowerMain.isEmpty && other.count < lowerMain.count && (lower == lowerMain || lower.hasPrefix(lowerMain + ".")) {
                        continue
                    }
                    return true
                }
            }
            return false
        }
    }

    private func analyzeFootprint(for app: DesktopAppInfo) -> BundleFootprint {
        let stdSelf = URL(fileURLWithPath: app.path).standardizedFileURL.path.lowercased()
        let standardPlist = (app.path as NSString).appendingPathComponent("Contents/Info.plist")
        let wrappedPlist = (app.path as NSString).appendingPathComponent("WrappedBundle/Info.plist")
        let plist = NSDictionary(contentsOfFile: fm.fileExists(atPath: standardPlist) ? standardPlist : wrappedPlist) as? [String: Any] ?? [:]

        var pluginIds: Set<String> = []
        var hasSysExt = false
        var hasNetExt = false
        var hasLoginItem = false

        for rel in ["Contents/PlugIns", "WrappedBundle/PlugIns"] {
            let dir = (app.path as NSString).appendingPathComponent(rel)
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".appex") {
                let extDir = (dir as NSString).appendingPathComponent(entry)
                let p1 = (extDir as NSString).appendingPathComponent("Contents/Info.plist")
                let p2 = (extDir as NSString).appendingPathComponent("Info.plist")
                let extPlist = NSDictionary(contentsOfFile: fm.fileExists(atPath: p1) ? p1 : p2) as? [String: Any] ?? [:]
                let bid = Self.sanitizeBundleId(extPlist["CFBundleIdentifier"] as? String ?? "")
                if !bid.isEmpty {
                    pluginIds.insert(bid)
                }
                if let nsExt = extPlist["NSExtension"] as? [String: Any],
                   let point = nsExt["NSExtensionPointIdentifier"] as? String,
                   point.hasPrefix("com.apple.networkextension.") {
                    hasNetExt = true
                }
            }
        }

        let loginItemsDir = (app.path as NSString).appendingPathComponent("Contents/Library/LoginItems")
        if let entries = try? fm.contentsOfDirectory(atPath: loginItemsDir) {
            for entry in entries where entry.hasSuffix(".app") {
                hasLoginItem = true
                let liPlistPath = ((loginItemsDir as NSString).appendingPathComponent(entry) as NSString).appendingPathComponent("Contents/Info.plist")
                if let liPlist = NSDictionary(contentsOfFile: liPlistPath) as? [String: Any] {
                    let bid = Self.sanitizeBundleId(liPlist["CFBundleIdentifier"] as? String ?? "")
                    if !bid.isEmpty { pluginIds.insert(bid) }
                }
            }
        }

        let sysExtDir = (app.path as NSString).appendingPathComponent("Contents/Library/SystemExtensions")
        if let entries = try? fm.contentsOfDirectory(atPath: sysExtDir) {
            for entry in entries where entry.hasSuffix(".systemextension") {
                hasSysExt = true
                let extDir = (sysExtDir as NSString).appendingPathComponent(entry)
                let extPlist = NSDictionary(contentsOfFile: (extDir as NSString).appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
                let bid = Self.sanitizeBundleId(extPlist["CFBundleIdentifier"] as? String ?? "")
                if !bid.isEmpty {
                    pluginIds.insert(bid)
                }
                if let nsExt = extPlist["NSExtension"] as? [String: Any],
                   let point = nsExt["NSExtensionPointIdentifier"] as? String,
                   point.contains("networkextension") || point.contains("dns-proxy") {
                    hasNetExt = true
                }
            }
        }

        var declaredHelpers = collectHelperIds(at: app.path)

        let allOtherAppPaths = listAllInstalledAppPaths().filter {
            URL(fileURLWithPath: $0).standardizedFileURL.path.lowercased() != stdSelf
        }

        var otherHelpers = Set<String>()
        var otherNames = Set<String>()
        var otherBundleIds = Set<String>()
        var otherNormalized = Set<String>()

        for otherPath in allOtherAppPaths {
            otherHelpers.formUnion(collectHelperIds(at: otherPath))
            let otherBase = ((otherPath as NSString).lastPathComponent as NSString).deletingPathExtension
            otherNames.insert(otherBase.lowercased())
            if let norm = Self.normalizeToken(otherBase) { otherNormalized.insert(norm) }

            let p1 = (otherPath as NSString).appendingPathComponent("Contents/Info.plist")
            let p2 = (otherPath as NSString).appendingPathComponent("WrappedBundle/Info.plist")
            if let oPlist = NSDictionary(contentsOfFile: fm.fileExists(atPath: p1) ? p1 : p2) as? [String: Any] {
                if let bid = oPlist["CFBundleIdentifier"] as? String, !bid.isEmpty {
                    otherBundleIds.insert(bid.lowercased())
                }
                if let dn = oPlist["CFBundleDisplayName"] as? String {
                    otherNames.insert(dn.lowercased())
                    if let norm = Self.normalizeToken(dn) { otherNormalized.insert(norm) }
                }
                if let bn = oPlist["CFBundleName"] as? String {
                    otherNames.insert(bn.lowercased())
                    if let norm = Self.normalizeToken(bn) { otherNormalized.insert(norm) }
                }
            }
        }
        declaredHelpers.subtract(otherHelpers)

        let teamId = readTeamIdentifier(at: app.path)
        var teamShared = false
        if !teamId.isEmpty {
            let vendorPrefix = app.bundleId.split(separator: ".").prefix(2).joined(separator: ".").lowercased()
            for otherPath in allOtherAppPaths {
                let p1 = (otherPath as NSString).appendingPathComponent("Contents/Info.plist")
                let p2 = (otherPath as NSString).appendingPathComponent("WrappedBundle/Info.plist")
                let bid = ((NSDictionary(contentsOfFile: fm.fileExists(atPath: p1) ? p1 : p2) as? [String: Any])?["CFBundleIdentifier"] as? String ?? "").lowercased()
                if (!vendorPrefix.isEmpty && bid.hasPrefix(vendorPrefix)) || otherPath.lowercased().contains(app.name.prefix(4).lowercased()) {
                    if readTeamIdentifier(at: otherPath) == teamId {
                        teamShared = true
                        break
                    }
                }
            }
        }

        let cfBundleName = plist["CFBundleName"] as? String ?? ""
        var safeNames: [String] = []
        var myNormalized = Set<String>()

        for raw in [app.name, app.displayName, cfBundleName] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isSafeFolderName(trimmed), !otherNames.contains(trimmed.lowercased()) else { continue }
            if !safeNames.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                safeNames.append(trimmed)
            }
            if let norm = Self.normalizeToken(trimmed), !otherNormalized.contains(norm) {
                myNormalized.insert(norm)
            }
        }

        // 若 bundleId 末段具有强辨识度（>= 5 字符且不在通用黑名单），也加入归一化匹配
        if let lastSeg = app.bundleId.split(separator: ".").last.map(String.init),
           lastSeg.count >= 5,
           !Self.unsafeFolderNames.contains(lastSeg.lowercased()),
           let norm = Self.normalizeToken(lastSeg),
           !otherNormalized.contains(norm) {
            myNormalized.insert(norm)
        }

        return BundleFootprint(
            mainBundleId: app.bundleId,
            pluginBundleIds: pluginIds.sorted(),
            otherBundleIds: otherBundleIds,
            exclusiveHelperIds: declaredHelpers.sorted(),
            safeFolderNames: safeNames,
            exclusiveNormalizedTokens: myNormalized,
            teamId: teamId,
            teamSharedWithOtherApps: teamShared,
            hasSystemExtension: hasSysExt,
            hasNetworkExtension: hasNetExt,
            hasLoginItem: hasLoginItem,
            infoPlist: plist
        )
    }

    private func listAllInstalledAppPaths() -> [String] {
        var result: [String] = []
        for root in ["/Applications", (NSHomeDirectory() as NSString).appendingPathComponent("Applications")] {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for e in entries where e.hasSuffix(".app") {
                result.append((root as NSString).appendingPathComponent(e))
            }
        }
        return result
    }

    private func collectHelperIds(at appPath: String) -> Set<String> {
        var ids = Set<String>()
        let lsDir = (appPath as NSString).appendingPathComponent("Contents/Library/LaunchServices")
        if let entries = try? fm.contentsOfDirectory(atPath: lsDir) {
            for e in entries where !e.hasPrefix(".") {
                let clean = Self.sanitizeBundleId(e)
                if !clean.isEmpty && !clean.lowercased().hasPrefix("com.apple.") { ids.insert(clean) }
            }
        }
        let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
        if let plist = NSDictionary(contentsOfFile: plistPath) as? [String: Any],
           let dict = plist["SMPrivilegedExecutables"] as? [String: Any] {
            for k in dict.keys {
                let clean = Self.sanitizeBundleId(k)
                if !clean.isEmpty && !clean.lowercased().hasPrefix("com.apple.") { ids.insert(clean) }
            }
        }
        return ids
    }

    private func readTeamIdentifier(at appPath: String) -> String {
        let wrapped = (appPath as NSString).appendingPathComponent("WrappedBundle")
        let target = fm.fileExists(atPath: wrapped) ? wrapped : appPath
        guard let res = try? runner.runTool("/usr/bin/codesign", ["-dvv", target], timeout: 5) else { return "" }
        for line in res.combined.split(separator: "\n") {
            if line.hasPrefix("TeamIdentifier=") {
                let val = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty && val != "not set" { return val }
            }
        }
        return ""
    }

    private static func isSafeFolderName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != ".." else { return false }
        if unsafeFolderNames.contains(trimmed.lowercased()) { return false }
        let hasCJK = trimmed.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        return hasCJK ? trimmed.count >= 2 : trimmed.count >= 3
    }

    /// 归一化目录名为纯小写字母数字或中文字符（去除空格、横杠、下划线、前导点），用于识别如 .cc-switch / ugreen-nas 等目录
    private static func normalizeToken(_ raw: String) -> String? {
        var scalars: [UnicodeScalar] = []
        var hasCJK = false
        for sc in raw.lowercased().unicodeScalars {
            if (sc.value >= 0x30 && sc.value <= 0x39) || (sc.value >= 0x61 && sc.value <= 0x7A) {
                scalars.append(sc)
            } else if sc.value >= 0x4E00 && sc.value <= 0x9FFF {
                scalars.append(sc)
                hasCJK = true
            }
        }
        let s = String(String.UnicodeScalarView(scalars))
        if unsafeFolderNames.contains(s) { return nil }
        if hasCJK { return s.count >= 2 ? s : nil }
        return s.count >= 4 ? s : nil
    }

    // MARK: - 关联文件夹与文件发现（含 /Users/<user> 主目录、~/.config、~/Library、/Library、/var/folders）

    private func discoverArtifacts(for app: DesktopAppInfo, footprint: BundleFootprint) -> (
        system: [DesktopAppArtifactItem],
        configs: [DesktopAppArtifactItem],
        caches: [DesktopAppArtifactItem]
    ) {
        var systemItems: [DesktopAppArtifactItem] = []
        var configItems: [DesktopAppArtifactItem] = []
        var cacheItems: [DesktopAppArtifactItem] = []
        var seenPaths = Set<String>()
        // 延迟计量：发现阶段先置 0，结束时统一交由 5 并发 fillArtifactSizesConcurrently 高速填充
        func fileOrDirSize(_ path: String) -> Int64 { 0 }

        let bid = footprint.mainBundleId
        let allBundleIds = ([bid] + footprint.pluginBundleIds).filter { !$0.isEmpty && !Self.isProtectedAppleIdentifier($0) }
        let allowedAppleIds = Set(allBundleIds.map { $0.lowercased() }.filter { $0.hasPrefix("com.apple.") })
        let isAppleNamespaceApp = bid.lowercased().hasPrefix("com.apple.")
        let homeDir = NSHomeDirectory()
        let userLib = (homeDir as NSString).appendingPathComponent("Library")
        let stdAppPrefix = URL(fileURLWithPath: app.path).standardizedFileURL.path.lowercased() + "/"

        func addItem(_ item: DesktopAppArtifactItem) {
            if item.kind == "pkg-receipt" {
                let cleanPkg = Self.sanitizeBundleId(item.path)
                guard !cleanPkg.isEmpty,
                      !cleanPkg.lowercased().hasPrefix("com.apple."),
                      !Self.isProtectedAppleIdentifier(cleanPkg) else { return }
                let key = "pkg:\(cleanPkg.lowercased())"
                guard !seenPaths.contains(key) else { return }
                seenPaths.insert(key)
                systemItems.append(item)
                return
            }

            // 统一安全防火墙拦截：任何不在受控白名单父目录下、或命中系统保护命名空间的路径一律丢弃
            guard Self.isSafeArtifactDeletionPath(item.path, allowedAppleIds: allowedAppleIds) else { return }
            let cleanPath = Self.lexicalCleanPath(item.path)
            let key = cleanPath.lowercased()
            guard !seenPaths.contains(key) else { return }
            seenPaths.insert(key)
            var normalizedItem = item
            normalizedItem.path = cleanPath
            switch normalizedItem.category {
            case "system": systemItems.append(normalizedItem)
            case "config": configItems.append(normalizedItem)
            default: cacheItems.append(normalizedItem)
            }
        }

        /// 检查某个子目录名是否匹配当前应用且不归属其他已安装兄弟应用
        func directoryEntryMatches(_ entryName: String) -> Bool {
            guard !footprint.belongsToOtherApp(entryName) else { return false }
            let lower = entryName.lowercased()
            if allBundleIds.contains(where: { $0.lowercased() == lower }) { return true }
            if footprint.safeFolderNames.contains(where: { $0.lowercased() == lower }) { return true }
            if let norm = Self.normalizeToken(entryName), footprint.exclusiveNormalizedTokens.contains(norm) {
                return true
            }
            return false
        }

        // 1. 用户主目录 (~) 下的隐藏配置目录（如 ~/.docker、~/.reqable、~/.cc-switch）及 ~/.config、~/.local/share、~/.cache
        var homeDirectProbes: [String] = []
        for name in footprint.safeFolderNames {
            let kebab = name.lowercased().replacingOccurrences(of: " ", with: "-")
            let nospace = name.lowercased().replacingOccurrences(of: " ", with: "")
            homeDirectProbes.append("\(homeDir)/.\(kebab)")
            homeDirectProbes.append("\(homeDir)/.\(nospace)")
        }
        for p in homeDirectProbes where fm.fileExists(atPath: p) {
            let entry = (p as NSString).lastPathComponent
            if !Self.protectedHomeEntries.contains(entry.lowercased()) {
                addItem(DesktopAppArtifactItem(
                    path: p, category: "config", kind: "home-config",
                    label: "用户主目录配置", size: fileOrDirSize(p), requiresAdmin: false
                ))
            }
        }
        if let homeEntries = try? fm.contentsOfDirectory(atPath: homeDir) {
            for entry in homeEntries {
                let lower = entry.lowercased()
                guard !Self.protectedHomeEntries.contains(lower) else { continue }
                // 主目录顶层仅匹配以 "." 开头的隐藏配置目录或与安全应用名完全一致的专属目录
                let isDotConfig = entry.hasPrefix(".")
                let isExactAppFolder = footprint.safeFolderNames.contains { $0.caseInsensitiveCompare(entry) == .orderedSame }
                guard isDotConfig || isExactAppFolder else { continue }
                if directoryEntryMatches(entry) {
                    let full = (homeDir as NSString).appendingPathComponent(entry)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "config", kind: "home-config",
                        label: "用户主目录配置", size: fileOrDirSize(full), requiresAdmin: false
                    ))
                }
            }
        }

        // XDG 目录：~/.config、~/.local/share、~/.local/state、~/.cache
        let xdgDirs: [(dir: String, category: String, kind: String, label: String)] = [
            ("\(homeDir)/.config", "config", "home-config", "用户配置目录 (~/.config)"),
            ("\(homeDir)/.local/share", "config", "home-config", "用户数据目录 (~/.local/share)"),
            ("\(homeDir)/.local/state", "config", "home-config", "用户状态目录 (~/.local/state)"),
            ("\(homeDir)/.cache", "cache", "cache", "用户缓存目录 (~/.cache)")
        ]
        for xdg in xdgDirs {
            for name in allBundleIds + footprint.safeFolderNames {
                let p = (xdg.dir as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: p) && !footprint.belongsToOtherApp(name) {
                    addItem(DesktopAppArtifactItem(
                        path: p, category: xdg.category, kind: xdg.kind,
                        label: xdg.label, size: fileOrDirSize(p), requiresAdmin: false
                    ))
                }
            }
            if let entries = try? fm.contentsOfDirectory(atPath: xdg.dir) {
                for entry in entries where directoryEntryMatches(entry) {
                    let full = (xdg.dir as NSString).appendingPathComponent(entry)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: xdg.category, kind: xdg.kind,
                        label: xdg.label, size: fileOrDirSize(full), requiresAdmin: false
                    ))
                }
            }
        }

        // 2. LaunchDaemons / LaunchAgents 扫描
        let launchDirs: [(dir: String, kind: String, label: String, admin: Bool)] = [
            ("/Library/LaunchDaemons", "launch-daemon", "系统后台守护服务", true),
            ("/Library/LaunchAgents", "launch-agent", "系统开机自启代理", true),
            ("\(userLib)/LaunchAgents", "launch-agent", "用户开机自启代理", false)
        ]
        for entry in launchDirs {
            if !bid.isEmpty {
                let directPlist = "\(entry.dir)/\(bid).plist"
                if fm.fileExists(atPath: directPlist) {
                    addItem(DesktopAppArtifactItem(
                        path: directPlist, category: "system", kind: entry.kind,
                        label: entry.label, size: fileOrDirSize(directPlist), requiresAdmin: entry.admin || !fm.isWritableFile(atPath: directPlist)
                    ))
                }
            }
            guard let files = try? fm.contentsOfDirectory(atPath: entry.dir) else { continue }
            for file in files where file.hasSuffix(".plist") {
                let full = (entry.dir as NSString).appendingPathComponent(file)
                let baseName = (file as NSString).deletingPathExtension
                guard !baseName.lowercased().hasPrefix("com.apple."),
                      !footprint.belongsToOtherApp(baseName) else { continue }
                if matchesLaunchPlist(plistPath: full, baseName: baseName, bundleId: bid, helperIds: footprint.exclusiveHelperIds, stdAppPrefix: stdAppPrefix) {
                    let needsAdmin = entry.admin || !fm.isWritableFile(atPath: full)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "system", kind: entry.kind,
                        label: entry.label, size: fileOrDirSize(full), requiresAdmin: needsAdmin
                    ))
                }
            }
        }

        // 3. /Library/PrivilegedHelperTools 特权助手
        let helperDir = "/Library/PrivilegedHelperTools"
        if let files = try? fm.contentsOfDirectory(atPath: helperDir) {
            for file in files where !file.lowercased().hasPrefix("com.apple.") && !footprint.belongsToOtherApp(file) {
                let isExclusiveHelper = footprint.exclusiveHelperIds.contains { $0.caseInsensitiveCompare(file) == .orderedSame }
                let matchesBundlePrefix = !bid.isEmpty && !isAppleNamespaceApp && (file.caseInsensitiveCompare(bid) == .orderedSame || file.lowercased().hasPrefix(bid.lowercased() + "."))
                if isExclusiveHelper || matchesBundlePrefix {
                    let full = (helperDir as NSString).appendingPathComponent(file)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "system", kind: "helper",
                        label: "特权后台助手 (PrivilegedHelper)", size: fileOrDirSize(full), requiresAdmin: true
                    ))
                }
            }
        }

        // 4. 系统级 /Library 支持目录、偏好与缓存
        var sysCandidates: [(String, String)] = []
        if !bid.isEmpty {
            sysCandidates.append(("/Library/Application Support/\(bid)", "系统级应用支持目录"))
            sysCandidates.append(("/Library/Preferences/\(bid).plist", "系统级偏好设置"))
            sysCandidates.append(("/Library/Caches/\(bid)", "系统级缓存"))
            sysCandidates.append(("/Library/Logs/\(bid)", "系统级日志"))
        }
        for name in footprint.safeFolderNames {
            sysCandidates.append(("/Library/Application Support/\(name)", "系统级组件/驱动目录"))
            sysCandidates.append(("/Library/Caches/\(name)", "系统级缓存"))
            sysCandidates.append(("/Library/Logs/\(name)", "系统级日志"))
        }
        for (p, label) in sysCandidates where fm.fileExists(atPath: p) {
            addItem(DesktopAppArtifactItem(
                path: p, category: "system", kind: "system-lib",
                label: label, size: fileOrDirSize(p), requiresAdmin: !fm.isWritableFile(atPath: p)
            ))
        }

        // 5. pkgutil 安装收据（禁止匹配任何 com.apple.* 系统收据）
        if !bid.isEmpty,
           !isAppleNamespaceApp,
           let pkgs = try? runner.runTool("/usr/sbin/pkgutil", ["--pkgs"], timeout: 10),
           pkgs.succeeded {
            let lowerBid = bid.lowercased()
            for line in pkgs.stdout.split(separator: "\n") {
                let pkgId = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !footprint.belongsToOtherApp(pkgId) else { continue }
                let lowerPkg = pkgId.lowercased()
                if lowerPkg == lowerBid || lowerPkg.hasPrefix(lowerBid + ".") {
                    addItem(DesktopAppArtifactItem(
                        path: pkgId, category: "system", kind: "pkg-receipt",
                        label: "安装包收据 (pkgutil)", size: 0, requiresAdmin: true
                    ))
                }
            }
        }

        // 6. ~/Library 配置文件、沙盒容器、Group Containers 与 Application Support
        for id in allBundleIds {
            let container = "\(userLib)/Containers/\(id)"
            if fm.fileExists(atPath: container) {
                addItem(DesktopAppArtifactItem(
                    path: container, category: "config", kind: "container",
                    label: id == bid ? "应用沙盒容器" : "扩展组件沙盒容器", size: fileOrDirSize(container), requiresAdmin: false
                ))
            }
            let scripts = "\(userLib)/Application Scripts/\(id)"
            if fm.fileExists(atPath: scripts) {
                addItem(DesktopAppArtifactItem(
                    path: scripts, category: "config", kind: "app-support",
                    label: "应用脚本目录", size: fileOrDirSize(scripts), requiresAdmin: false
                ))
            }
        }

        // Group Containers：直接路径探测 + 目录枚举双管齐下
        let groupRoot = "\(userLib)/Group Containers"
        if !bid.isEmpty {
            var directGroups = ["\(groupRoot)/group.\(bid)", "\(groupRoot)/\(bid)"]
            if !footprint.teamId.isEmpty {
                directGroups.append("\(groupRoot)/\(footprint.teamId).\(bid)")
                directGroups.append("\(groupRoot)/\(footprint.teamId).group.\(bid)")
            }
            for gp in directGroups where fm.fileExists(atPath: gp) {
                addItem(DesktopAppArtifactItem(
                    path: gp, category: "config", kind: "group-container",
                    label: "共享组数据容器", size: fileOrDirSize(gp), requiresAdmin: false
                ))
            }
        }
        if let groups = try? fm.contentsOfDirectory(atPath: groupRoot) {
            for g in groups where !g.lowercased().hasPrefix("group.com.apple.") && !footprint.belongsToOtherApp(g) {
                let lowerG = g.lowercased()
                let matchesBundle = !bid.isEmpty && (lowerG == bid.lowercased() || lowerG.hasSuffix(".\(bid.lowercased())") || lowerG.contains(".\(bid.lowercased())."))
                let matchesExclusiveTeam = !isAppleNamespaceApp && !footprint.teamId.isEmpty && !footprint.teamSharedWithOtherApps && lowerG.hasPrefix(footprint.teamId.lowercased() + ".")
                if matchesBundle || matchesExclusiveTeam {
                    let full = (groupRoot as NSString).appendingPathComponent(g)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "config", kind: "group-container",
                        label: "共享组数据容器", size: fileOrDirSize(full), requiresAdmin: false
                    ))
                }
            }
        }

        // ~/Library/Application Support（直接路径探测 + 枚举归一化匹配）
        let userAppSupport = "\(userLib)/Application Support"
        for name in allBundleIds + footprint.safeFolderNames {
            let p = (userAppSupport as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: p) && !footprint.belongsToOtherApp(name) {
                addItem(DesktopAppArtifactItem(
                    path: p, category: "config", kind: "app-support",
                    label: "应用配置与数据目录", size: fileOrDirSize(p), requiresAdmin: false
                ))
            }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: userAppSupport) {
            for entry in entries where directoryEntryMatches(entry) {
                let full = (userAppSupport as NSString).appendingPathComponent(entry)
                addItem(DesktopAppArtifactItem(
                    path: full, category: "config", kind: "app-support",
                    label: "应用配置与数据目录", size: fileOrDirSize(full), requiresAdmin: false
                ))
            }
        }

        // ~/Library/Preferences & Cookies
        if !bid.isEmpty {
            for (p, kind, label) in [
                ("\(userLib)/Preferences/\(bid).plist", "preferences", "应用偏好设置 (.plist)"),
                ("\(userLib)/Cookies/\(bid).binarycookies", "preferences", "Cookies 登录态")
            ] where fm.fileExists(atPath: p) {
                addItem(DesktopAppArtifactItem(
                    path: p, category: "config", kind: kind,
                    label: label, size: fileOrDirSize(p), requiresAdmin: false
                ))
            }

            let byHostDir = "\(userLib)/Preferences/ByHost"
            if let files = try? fm.contentsOfDirectory(atPath: byHostDir) {
                for f in files where f.lowercased().hasPrefix(bid.lowercased() + ".") && f.hasSuffix(".plist") {
                    let base = (f as NSString).deletingPathExtension
                    guard !footprint.belongsToOtherApp(base) else { continue }
                    let full = (byHostDir as NSString).appendingPathComponent(f)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "config", kind: "preferences",
                        label: "主机级偏好设置 (ByHost)", size: fileOrDirSize(full), requiresAdmin: false
                    ))
                }
            }
        }

        // 7. 本地缓存、日志与临时文件（含 ~/Library/Caches、WebKit、SavedState、/var/folders Darwin 缓存与 TMPDIR）
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
        for id in allBundleIds {
            var cacheCandidates: [(String, String, String)] = [
                ("\(userLib)/Caches/\(id)", "cache", "应用本地缓存"),
                ("\(userLib)/Caches/\(id).ShipIt", "cache", "自动更新缓存 (ShipIt)"),
                ("\(userLib)/HTTPStorages/\(id)", "cache", "HTTP 网络缓存"),
                ("\(userLib)/HTTPStorages/\(id).binarycookies", "cache", "HTTP 存储 Cookies"),
                ("\(userLib)/WebKit/\(id)", "cache", "WebKit 网页缓存"),
                ("\(userLib)/Saved Application State/\(id).savedState", "cache", "窗口恢复状态缓存"),
                ("\(userLib)/Logs/\(id)", "logs", "运行日志"),
                ("\(tmpRoot)/\(id)", "temp", "应用临时目录 (TMPDIR)"),
                ("/private/tmp/\(id)", "temp", "系统临时目录 (/tmp)")
            ]
            if let darwinCache = Self.darwinUserCacheDir {
                cacheCandidates.append(("\(darwinCache)/\(id)", "cache", "Darwin 系统缓存 (/var/folders)"))
            }
            for (p, kind, label) in cacheCandidates where fm.fileExists(atPath: p) {
                addItem(DesktopAppArtifactItem(
                    path: p, category: "cache", kind: kind,
                    label: label, size: fileOrDirSize(p), requiresAdmin: false
                ))
            }
        }

        for dirInfo in [
            ("\(userLib)/Caches", "cache", "应用本地缓存"),
            ("\(userLib)/Logs", "logs", "运行日志"),
            (tmpRoot, "temp", "应用临时目录 (TMPDIR)")
        ] {
            for name in footprint.safeFolderNames {
                let p = (dirInfo.0 as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: p) {
                    addItem(DesktopAppArtifactItem(
                        path: p, category: "cache", kind: dirInfo.1,
                        label: dirInfo.2, size: fileOrDirSize(p), requiresAdmin: false
                    ))
                }
            }
            if dirInfo.0 != tmpRoot, let entries = try? fm.contentsOfDirectory(atPath: dirInfo.0) {
                for entry in entries where directoryEntryMatches(entry) {
                    let full = (dirInfo.0 as NSString).appendingPathComponent(entry)
                    addItem(DesktopAppArtifactItem(
                        path: full, category: "cache", kind: dirInfo.1,
                        label: dirInfo.2, size: fileOrDirSize(full), requiresAdmin: false
                    ))
                }
            }
        }

        let diagDir = "\(userLib)/Logs/DiagnosticReports"
        if Self.isSafeFolderName(app.name), let reports = try? fm.contentsOfDirectory(atPath: diagDir) {
            let prefix1 = app.name.lowercased() + "-"
            let prefix2 = app.name.lowercased() + "_"
            for r in reports where r.lowercased().hasPrefix(prefix1) || r.lowercased().hasPrefix(prefix2) {
                let full = (diagDir as NSString).appendingPathComponent(r)
                addItem(DesktopAppArtifactItem(
                    path: full, category: "cache", kind: "logs",
                    label: "崩溃诊断报告", size: fileOrDirSize(full), requiresAdmin: false
                ))
            }
        }

        var allMeasured = systemItems + configItems + cacheItems
        fillArtifactSizesConcurrently(&allMeasured)
        let sysCount = systemItems.count
        let cfgCount = configItems.count
        systemItems = Array(allMeasured[0..<sysCount])
        configItems = Array(allMeasured[sysCount..<(sysCount + cfgCount)])
        cacheItems = Array(allMeasured[(sysCount + cfgCount)...])

        return (systemItems, configItems, cacheItems)
    }

    private func matchesLaunchPlist(
        plistPath: String,
        baseName: String,
        bundleId: String,
        helperIds: [String],
        stdAppPrefix: String
    ) -> Bool {
        let lowerBase = baseName.lowercased()
        if !bundleId.isEmpty {
            let lowerBid = bundleId.lowercased()
            if lowerBase == lowerBid || lowerBase.hasPrefix(lowerBid + ".") {
                return true
            }
        }
        if helperIds.contains(where: { $0.caseInsensitiveCompare(baseName) == .orderedSame }) {
            return true
        }
        if let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any] {
            if let label = dict["Label"] as? String {
                if helperIds.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
                    return true
                }
            }
            let prog = (dict["Program"] as? String)
                ?? (dict["ProgramArguments"] as? [String])?.first
                ?? ""
            if !prog.isEmpty {
                let stdProg = URL(fileURLWithPath: prog).standardizedFileURL.path.lowercased()
                if stdProg.hasPrefix(stdAppPrefix) {
                    return true
                }
            }
        }
        return false
    }

    private func fileOrDirSize(_ path: String) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if isDir.boolValue {
            return Scanner.directorySize(path)
        }
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0)
    }

    // MARK: - 应用系统权限与隐私授权发现（TCC 数据库 + 通知中心 + Info.plist 权限声明）

    private static let tccServiceLabels: [String: String] = [
        "SystemPolicyAllFiles": "完全磁盘访问权限",
        "Accessibility": "辅助功能控制权限",
        "ScreenCapture": "屏幕录制与系统音频权限",
        "ListenEvent": "输入监控权限",
        "PostEvent": "模拟键鼠事件权限",
        "Microphone": "麦克风与音频采集权限",
        "Camera": "摄像头访问权限",
        "Photos": "照片图库读写权限",
        "PhotosAdd": "照片图库写入权限",
        "AddressBook": "通讯录访问权限",
        "Calendar": "日历访问权限",
        "Reminders": "提醒事项访问权限",
        "BluetoothAlways": "蓝牙设备搜索与连接权限",
        "LocalNetwork": "本地局域网设备发现权限",
        "AppleEvents": "自动化控制 (AppleEvents) 权限",
        "SystemPolicyDesktopFolder": "「桌面」文件夹访问权限",
        "SystemPolicyDocumentsFolder": "「文稿」文件夹访问权限",
        "SystemPolicyDownloadsFolder": "「下载」文件夹访问权限",
        "SystemPolicyNetworkVolumes": "网络宗卷访问权限",
        "SystemPolicyRemovableVolumes": "可移除磁盘访问权限",
        "SystemPolicyAppBundles": "应用管理权限（修改/删除其他应用）",
        "SystemPolicySysAdminFiles": "系统管理文件权限",
        "DeveloperTool": "开发者工具运行权限",
        "FocusStatus": "专注模式状态权限",
        "MediaLibrary": "媒体资料库权限",
        "SpeechRecognition": "语音识别权限"
    ]

    private static let plistUsageMappings: [(keys: [String], service: String, label: String)] = [
        (["NSLocalNetworkUsageDescription"], "LocalNetwork", "本地局域网设备发现权限"),
        (["NSCameraUsageDescription"], "Camera", "摄像头访问权限"),
        (["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription"], "Microphone", "麦克风与音频采集权限"),
        (["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"], "Photos", "照片图库读写权限"),
        (["NSContactsUsageDescription"], "AddressBook", "通讯录访问权限"),
        (["NSCalendarsUsageDescription", "NSCalendarsFullAccessUsageDescription"], "Calendar", "日历访问权限"),
        (["NSRemindersUsageDescription", "NSRemindersFullAccessUsageDescription"], "Reminders", "提醒事项访问权限"),
        (["NSBluetoothAlwaysUsageDescription", "NSBluetoothPeripheralUsageDescription"], "BluetoothAlways", "蓝牙设备搜索与连接权限"),
        (["NSAppleEventsUsageDescription"], "AppleEvents", "自动化控制 (AppleEvents) 权限"),
        (["NSDesktopFolderUsageDescription"], "SystemPolicyDesktopFolder", "「桌面」文件夹访问权限"),
        (["NSDocumentsFolderUsageDescription"], "SystemPolicyDocumentsFolder", "「文稿」文件夹访问权限"),
        (["NSDownloadsFolderUsageDescription"], "SystemPolicyDownloadsFolder", "「下载」文件夹访问权限"),
        (["NSNetworkVolumesUsageDescription"], "SystemPolicyNetworkVolumes", "网络宗卷访问权限"),
        (["NSRemovableVolumesUsageDescription"], "SystemPolicyRemovableVolumes", "可移除磁盘访问权限"),
        (["NSSystemAdministrationUsageDescription"], "SystemPolicySysAdminFiles", "系统管理权限"),
        (["NSSpeechRecognitionUsageDescription"], "SpeechRecognition", "语音识别权限")
    ]

    private func discoverPermissions(for app: DesktopAppInfo, footprint: BundleFootprint) -> [DesktopAppPermissionItem] {
        var items: [DesktopAppPermissionItem] = []
        var seenServices = Set<String>()
        let bid = footprint.mainBundleId

        // 1. 尝试直接从用户与系统 TCC.db 读取真实已勾选授权记录（若当前宿主已获完全磁盘访问权限则可直接读取精确状态）
        if !bid.isEmpty, Self.isSafeBundleIdentifierForQuery(bid) {
            let tccPaths = [
                (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db"),
                "/Library/Application Support/com.apple.TCC/TCC.db"
            ]
            for dbPath in tccPaths where fm.isReadableFile(atPath: dbPath) {
                let sql = "SELECT service, auth_value FROM access WHERE client = '\(bid)';"
                if let res = try? runner.runTool("/usr/bin/sqlite3", ["-readonly", "-separator", "|", dbPath, sql], timeout: 4),
                   res.succeeded {
                    for line in res.stdout.split(separator: "\n") {
                        let cols = line.split(separator: "|").map(String.init)
                        guard cols.count >= 2 else { continue }
                        let rawSvc = cols[0]
                        let svc = rawSvc.hasPrefix("kTCCService") ? String(rawSvc.dropFirst("kTCCService".count)) : rawSvc
                        guard !seenServices.contains(svc) else { continue }
                        seenServices.insert(svc)

                        let authVal = Int(cols[1]) ?? 0
                        let isGranted = (authVal == 2 || authVal == 3)
                        let label = Self.tccServiceLabels[svc] ?? "隐私权限 (\(svc))"
                        let detail = isGranted ? "已在「系统设置 → 隐私与安全性」勾选允许" : "已在「系统设置 → 隐私与安全性」设为拒绝"
                        items.append(DesktopAppPermissionItem(
                            id: "tcc:\(svc)",
                            service: svc,
                            kind: "tcc",
                            label: label,
                            detail: detail,
                            status: isGranted ? "granted" : "denied"
                        ))
                    }
                }
            }
        }

        // 2. 读取 macOS 通知中心偏好（~/Library/Preferences/com.apple.ncprefs.plist，无需完全磁盘访问权限即可读）
        if !bid.isEmpty {
            let ncPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Preferences/com.apple.ncprefs.plist")
            if let ncDict = NSDictionary(contentsOfFile: ncPath) as? [String: Any],
               let appsArr = ncDict["apps"] as? [[String: Any]] {
                if let matched = appsArr.first(where: { ($0["bundle-id"] as? String)?.caseInsensitiveCompare(bid) == .orderedSame }) {
                    let flags = (matched["flags"] as? NSNumber)?.intValue ?? 0
                    let enabled = (flags & (1 << 4)) != 0 || flags > 0
                    items.append(DesktopAppPermissionItem(
                        id: "perm:notification",
                        service: "Notifications",
                        kind: "notification",
                        label: "系统通知中心权限",
                        detail: "已在「系统设置 → 通知」中注册通知项，卸载后将注销通知条目",
                        status: enabled ? "granted" : "registered"
                    ))
                }
            }
        }

        // 3. 解析应用 Info.plist 声明的系统隐私权限（当 TCC.db 受 SIP 保护不可直读时，仍可精确列出并支持 tccutil 逐项重置）
        let plist = footprint.infoPlist
        for mapping in Self.plistUsageMappings where !seenServices.contains(mapping.service) {
            var usageDesc: String?
            for k in mapping.keys {
                if let val = plist[k] as? String {
                    usageDesc = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            if let desc = usageDesc {
                seenServices.insert(mapping.service)
                let detail = desc.isEmpty ? "应用已注册该系统权限，勾选后通过 tccutil 清除授权记录" : desc
                items.append(DesktopAppPermissionItem(
                    id: "tcc:\(mapping.service)",
                    service: mapping.service,
                    kind: "tcc",
                    label: mapping.label,
                    detail: detail,
                    status: "registered"
                ))
            }
        }

        // 4. 登录项 / 后台运行权限提示
        if footprint.hasLoginItem {
            items.append(DesktopAppPermissionItem(
                id: "perm:login-item",
                service: "LoginItem",
                kind: "login-item",
                label: "开机自启与后台登录项 (LoginItem)",
                detail: "包含内置 LoginItems 自启组件，移除应用并注销注册后自动清除",
                status: "granted"
            ))
        }

        // 5. 全部隐私与安全性勾选记录兜底重置（覆盖辅助功能、屏幕录制、完全磁盘访问、输入监控等无需 Info.plist 声明的系统权限）
        if !bid.isEmpty {
            items.append(DesktopAppPermissionItem(
                id: "tcc:All",
                service: "All",
                kind: "tcc",
                label: "全部隐私与安全性勾选记录（含辅助功能 / 录屏 / 磁盘访问等）",
                detail: "执行 tccutil reset All \(bid) 一键清空系统设置中为该应用勾选的所有隐私授权",
                status: "registered"
            ))
        }

        return items
    }

    private static func isSafeBundleIdentifierForQuery(_ bid: String) -> Bool {
        !bid.isEmpty && bid.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39)
                || (sc.value >= 0x41 && sc.value <= 0x5A)
                || (sc.value >= 0x61 && sc.value <= 0x7A)
                || sc == "." || sc == "-" || sc == "_"
        }
    }

    // MARK: - 网络配置与本地系统代理检查

    private func inspectNetwork(for app: DesktopAppInfo, footprint: BundleFootprint, systemItems: [DesktopAppArtifactItem]) -> DesktopAppNetworkInfo {
        let allIds = Set(([footprint.mainBundleId] + footprint.pluginBundleIds).filter { !$0.isEmpty }.map { $0.lowercased() })
        var vpnServices: [String] = []

        if let nc = try? runner.runTool("/usr/sbin/scutil", ["--nc", "list"], timeout: 5), nc.succeeded {
            for line in nc.stdout.split(separator: "\n") {
                let s = String(line)
                let lower = s.lowercased()
                let idMatched = allIds.contains { lower.contains($0) }
                if idMatched, let firstQuote = s.firstIndex(of: "\""),
                   let lastQuote = s.lastIndex(of: "\""), firstQuote < lastQuote {
                    let svcName = String(s[s.index(after: firstQuote)..<lastQuote])
                    if !svcName.isEmpty && !vpnServices.contains(svcName) {
                        vpnServices.append(svcName)
                    }
                }
            }
        }

        var localProxyActive = false
        var localProxyDetail = ""
        if let proxyRes = try? runner.runTool("/usr/sbin/scutil", ["--proxy"], timeout: 5), proxyRes.succeeded {
            if let (host, port) = parseScutilProxy(proxyRes.stdout) {
                let isLocal = (host == "127.0.0.1" || host.lowercased() == "localhost")
                if isLocal {
                    let portOwnedByApp = isPortListenedByApp(port: port, app: app, footprint: footprint)
                    let looksLikeProxyApp = footprint.hasNetworkExtension
                        || systemItems.contains { $0.path.lowercased().contains("proxy") || $0.path.lowercased().contains("tun") }
                        || app.name.lowercased().contains("clash")
                        || app.name.lowercased().contains("surge")
                        || app.name.lowercased().contains("reqable")
                        || app.name.lowercased().contains("charles")
                        || app.name.lowercased().contains("proxyman")
                        || app.name.lowercased().contains("v2ray")
                    if portOwnedByApp || (looksLikeProxyApp && app.isRunning) {
                        localProxyActive = true
                        localProxyDetail = "\(host):\(port)"
                    }
                }
            }
        }

        return DesktopAppNetworkInfo(
            hasSystemExtension: footprint.hasSystemExtension,
            hasNetworkExtension: footprint.hasNetworkExtension || !vpnServices.isEmpty,
            vpnServices: vpnServices,
            localProxyActive: localProxyActive,
            localProxyDetail: localProxyDetail
        )
    }

    private func parseScutilProxy(_ text: String) -> (String, Int)? {
        var dict: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { dict[parts[0]] = parts[1] }
        }
        for prefix in ["HTTP", "HTTPS", "SOCKS"] {
            if dict["\(prefix)Enable"] == "1",
               let host = dict["\(prefix)Proxy"], !host.isEmpty,
               let portStr = dict["\(prefix)Port"], let port = Int(portStr) {
                return (host, port)
            }
        }
        return nil
    }

    private func isPortListenedByApp(port: Int, app: DesktopAppInfo, footprint: BundleFootprint) -> Bool {
        guard let lsof = try? runner.runTool("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"], timeout: 4),
              lsof.succeeded else { return false }
        let stdApp = URL(fileURLWithPath: app.path).standardizedFileURL.path.lowercased()
        for line in lsof.stdout.split(separator: "\n") where line.hasPrefix("p") {
            let pid = String(line.dropFirst())
            if let ps = try? runner.runTool("/bin/ps", ["-p", pid, "-o", "comm="], timeout: 3), ps.succeeded {
                let comm = ps.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if comm.hasPrefix(stdApp + "/") { return true }
                for name in footprint.safeFolderNames where comm.contains("/\(name.lowercased())/") {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 卸载预览与按勾选执行

    func previewUninstall(app: DesktopAppInfo) -> DesktopAppUninstallPreview {
        let nativeUninstaller = detectNativeUninstaller(at: app.path, appName: app.name)
        let footprint = analyzeFootprint(for: app)
        let artifacts = discoverArtifacts(for: app, footprint: footprint)
        let permissions = discoverPermissions(for: app, footprint: footprint)
        let netInfo = inspectNetwork(for: app, footprint: footprint, systemItems: artifacts.system)

        let systemSize = artifacts.system.reduce(Int64(0)) { $0 + $1.size }
        let configSize = artifacts.configs.reduce(Int64(0)) { $0 + $1.size }
        let cacheSize = artifacts.caches.reduce(Int64(0)) { $0 + $1.size }
        let anySystemAdmin = artifacts.system.contains { $0.requiresAdmin }

        return DesktopAppUninstallPreview(
            id: app.id,
            name: app.name,
            path: app.path,
            bundleId: app.bundleId,
            version: app.version,
            size: app.size,
            requiresAdmin: app.requiresAdmin || anySystemAdmin,
            isRunning: isAppCurrentlyRunning(
                bundleId: app.bundleId,
                stdAppPath: URL(fileURLWithPath: app.path).standardizedFileURL.path.lowercased()
            ),
            blocked: !app.uninstallable,
            reason: app.protectionReason,
            nativeUninstaller: nativeUninstaller,
            systemItems: artifacts.system,
            systemSize: systemSize,
            configItems: artifacts.configs,
            configSize: configSize,
            cacheItems: artifacts.caches,
            cacheSize: cacheSize,
            permissions: permissions,
            networkInfo: netInfo
        )
    }

    func uninstall(
        app: DesktopAppInfo,
        options: UninstallOptions,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ActionRunner.shared.releaseLock() }

            guard app.uninstallable else {
                onLine("已阻止：\(app.protectionReason)")
                completion(1)
                return
            }
            guard Self.isSafeAppBundlePath(app.path) else {
                onLine("安全拦截：目标路径不在受控 /Applications 目录内或受系统保护：\(app.path)")
                completion(1)
                return
            }
            guard self.fm.fileExists(atPath: app.path) else {
                onLine("未找到应用：\(app.path)")
                completion(1)
                return
            }

            let footprint = self.analyzeFootprint(for: app)
            let allowedAppleIds = Set(([footprint.mainBundleId] + footprint.pluginBundleIds)
                .map { $0.lowercased() }
                .filter { $0.hasPrefix("com.apple.") && !Self.isProtectedAppleIdentifier($0) })
            let artifacts = self.discoverArtifacts(for: app, footprint: footprint)
            let permissions = self.discoverPermissions(for: app, footprint: footprint)
            let netInfo = self.inspectNetwork(for: app, footprint: footprint, systemItems: artifacts.system)
            let nativeUninstaller = self.detectNativeUninstaller(at: app.path, appName: app.name)
            let isPermanent = (options.deleteMode == "permanent")
            let storageMode: CleanStorageMode = (options.deleteMode == "quarantine") ? .quarantine : .trash
            var txBatch: CleanTransactionBatch? = isPermanent ? nil : CleanQuarantineManager.shared.beginBatch(storageMode: storageMode)
            var pendingAdminTx: [(originalPath: String, storedPath: String, tx: CleanTransactionItem)] = []
            let uid = getuid()
            let gid = getgid()
            let userTrashDir = (NSHomeDirectory() as NSString).appendingPathComponent(".Trash")

            // 安全白名单过滤：严格仅操作本次扫描出的合法关联路径与权限项
            let allAllowedItems = artifacts.system + artifacts.configs + artifacts.caches
            let chosenItems: [DesktopAppArtifactItem]
            if let sel = options.selectedPaths {
                chosenItems = allAllowedItems.filter { sel.contains($0.path) }
            } else {
                chosenItems = allAllowedItems
            }

            let chosenPerms: [DesktopAppPermissionItem]
            if let selP = options.selectedPermissionIds {
                chosenPerms = permissions.filter { selP.contains($0.id) }
            } else {
                chosenPerms = permissions
            }

            // 1. 网络与系统代理恢复
            if options.resetNetwork {
                for vpn in netInfo.vpnServices {
                    onLine("正在断开并清理关联 VPN 连接：\(vpn)…")
                    _ = try? self.runner.runTool("/usr/sbin/scutil", ["--nc", "stop", vpn], timeout: 8)
                    _ = try? self.runner.runTool("/usr/sbin/networksetup", ["-removenetworkservice", vpn], timeout: 8)
                }
                if netInfo.localProxyActive {
                    onLine("正在关闭指向本地端口 (\(netInfo.localProxyDetail)) 的系统代理，防止卸载后断网…")
                    self.disableLocalSystemProxies(onLine: onLine)
                }
            }

            // 2. 退出正在运行的应用及附属扩展进程
            self.terminateRunningApp(app, onLine: onLine)

            // 3. 停止并移除已勾选的用户级 LaunchAgents
            for item in chosenItems where item.kind == "launch-agent" && !item.requiresAdmin {
                onLine("正在停止用户自启服务：\((item.path as NSString).lastPathComponent)…")
                _ = try? self.runner.runTool("/bin/launchctl", ["bootout", "gui/\(uid)", item.path], timeout: 10)
                _ = try? self.runner.runTool("/bin/launchctl", ["unload", item.path], timeout: 10)
                self.removeUserItem(
                    item.path,
                    itemId: "desktop:\(item.kind):\(item.path)",
                    appId: app.bundleId,
                    appName: app.name,
                    size: item.size,
                    permanent: isPermanent,
                    storageMode: storageMode,
                    txBatch: &txBatch,
                    allowedAppleIds: allowedAppleIds,
                    onLine: onLine
                )
            }

            // 4. SystemExtension 优先走系统回收接口触发扩展注销；若选了永久删除则回收后一并抹除
            var appAlreadyRemoved = false
            if netInfo.hasSystemExtension {
                onLine("检测到系统扩展 (SystemExtension)，正在通过系统回收接口卸载以触发扩展注销…")
                if self.recycleAppBundle(app.path, deleteAfterRecycle: isPermanent) {
                    appAlreadyRemoved = true
                    onLine(isPermanent
                        ? "✓ 已永久删除 \(app.name).app 并通知系统注销扩展"
                        : "✓ 已将 \(app.name).app 移至废纸篓并通知系统注销扩展")
                }
            }

            // 5. 合并所有需管理员权限的命令，单次弹窗授权完成
            var adminCommands: [String] = []
            if !isPermanent && storageMode == .trash {
                adminCommands.append("mkdir -p \(Self.shellQuote(userTrashDir)) && chown \(uid):\(gid) \(Self.shellQuote(userTrashDir)) 2>/dev/null || true")
            }

            func adminRemoveOrTrash(_ path: String, isAppBundle: Bool = false, itemId: String = "desktop:admin", size: Int64 = 0) -> String {
                let safe = isAppBundle
                    ? Self.isSafeAppBundlePath(path)
                    : Self.isSafeArtifactDeletionPath(path, allowedAppleIds: allowedAppleIds)
                guard safe else { return "true" }
                let clean = Self.lexicalCleanPath(path)
                if isPermanent {
                    return "rm -rf \(Self.shellQuote(clean))"
                }
                if storageMode == .quarantine, let batchId = txBatch?.batchId {
                    let dest = CleanQuarantineManager.shared.quarantineDestination(
                        batchId: batchId,
                        originalPath: clean,
                        entryId: UUID().uuidString.lowercased()
                    )
                    let destParent = (dest as NSString).deletingLastPathComponent
                    let tx = CleanQuarantineManager.shared.captureTransactionMetadata(
                        originalPath: clean,
                        storedPath: dest,
                        itemId: itemId,
                        appId: app.bundleId,
                        appName: app.name,
                        category: "desktop-app",
                        storageMode: .quarantine,
                        size: size
                    )
                    pendingAdminTx.append((clean, dest, tx))
                    return "if [ -e \(Self.shellQuote(clean)) ] || [ -L \(Self.shellQuote(clean)) ]; then mkdir -p \(Self.shellQuote(destParent)) && mv \(Self.shellQuote(clean)) \(Self.shellQuote(dest)) && chown -R \(uid):\(gid) \(Self.shellQuote(dest)) 2>/dev/null || true; fi"
                }
                let base = (clean as NSString).lastPathComponent
                let initialTrash = (userTrashDir as NSString).appendingPathComponent(base)
                let tx = CleanQuarantineManager.shared.captureTransactionMetadata(
                    originalPath: clean,
                    storedPath: initialTrash,
                    itemId: itemId,
                    appId: app.bundleId,
                    appName: app.name,
                    category: "desktop-app",
                    storageMode: .trash,
                    size: size
                )
                pendingAdminTx.append((clean, initialTrash, tx))
                return Self.makeAdminTrashCommand(path: clean, trashDir: userTrashDir, uid: uid, gid: gid)
            }

            if options.runNativeScript,
               let native = nativeUninstaller,
               native.kind == "script",
               self.fm.fileExists(atPath: native.path) {
                let scriptContent = (try? String(contentsOfFile: native.path, encoding: .utf8)) ?? ""
                let scriptNeedsRoot = scriptContent.contains("sudo ") || app.requiresAdmin || !self.fm.isWritableFile(atPath: native.path)
                if scriptNeedsRoot {
                    onLine("已加入原厂卸载脚本队列：\(native.path)")
                    if native.path.lowercased().hasSuffix(".sh") {
                        adminCommands.append("/bin/bash \(Self.shellQuote(native.path)) >/dev/null 2>&1 || true")
                    } else {
                        adminCommands.append("\(Self.shellQuote(native.path)) >/dev/null 2>&1 || true")
                    }
                } else {
                    onLine("正在执行原厂卸载脚本：\(native.path)…")
                    let exec = native.path.lowercased().hasSuffix(".sh") ? "/bin/bash" : native.path
                    let args = native.path.lowercased().hasSuffix(".sh") ? [native.path] : []
                    if let res = try? self.runner.runTool(exec, args, timeout: 60) {
                        let out = res.combined.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !out.isEmpty { onLine(out) }
                    }
                }
            }

            for item in chosenItems where item.category == "system" {
                if item.kind == "launch-agent" && !item.requiresAdmin { continue }
                switch item.kind {
                case "launch-daemon":
                    adminCommands.append("/bin/launchctl bootout system \(Self.shellQuote(item.path)) >/dev/null 2>&1 || /bin/launchctl unload \(Self.shellQuote(item.path)) >/dev/null 2>&1 || true")
                    adminCommands.append(adminRemoveOrTrash(item.path, itemId: "desktop:\(item.kind):\(item.path)", size: item.size))
                case "launch-agent":
                    adminCommands.append("/bin/launchctl bootout gui/\(uid) \(Self.shellQuote(item.path)) >/dev/null 2>&1 || /bin/launchctl unload \(Self.shellQuote(item.path)) >/dev/null 2>&1 || true")
                    adminCommands.append(adminRemoveOrTrash(item.path, itemId: "desktop:\(item.kind):\(item.path)", size: item.size))
                case "pkg-receipt":
                    adminCommands.append("/usr/sbin/pkgutil --forget \(Self.shellQuote(item.path)) >/dev/null 2>&1 || true")
                default:
                    if item.requiresAdmin {
                        adminCommands.append(adminRemoveOrTrash(item.path, itemId: "desktop:\(item.kind):\(item.path)", size: item.size))
                    } else {
                        self.removeUserItem(
                            item.path,
                            itemId: "desktop:\(item.kind):\(item.path)",
                            appId: app.bundleId,
                            appName: app.name,
                            size: item.size,
                            permanent: isPermanent,
                            storageMode: storageMode,
                            txBatch: &txBatch,
                            allowedAppleIds: allowedAppleIds,
                            onLine: onLine
                        )
                    }
                }
            }

            if !appAlreadyRemoved && self.fm.fileExists(atPath: app.path) {
                if app.requiresAdmin {
                    adminCommands.append(adminRemoveOrTrash(app.path, isAppBundle: true, itemId: "desktop:\(app.id)", size: max(0, app.size)))
                } else if isPermanent {
                    do {
                        try self.fm.removeItem(atPath: app.path)
                        appAlreadyRemoved = true
                        onLine("✓ 已永久删除 \(app.name).app")
                    } catch {
                        adminCommands.append(adminRemoveOrTrash(app.path, isAppBundle: true, itemId: "desktop:\(app.id)", size: max(0, app.size)))
                    }
                } else if let batchId = txBatch?.batchId {
                    do {
                        let tx = try CleanQuarantineManager.shared.stageEntry(
                            batchId: batchId,
                            originalPath: app.path,
                            itemId: "desktop:\(app.id)",
                            appId: app.bundleId,
                            appName: app.name,
                            category: "desktop-app",
                            size: max(0, app.size),
                            storageMode: storageMode
                        )
                        txBatch?.items.append(tx)
                        appAlreadyRemoved = true
                        onLine(storageMode == .quarantine ? "✓ 已将 \(app.name).app 移入安全隔离区" : "✓ 已将 \(app.name).app 移至废纸篓")
                    } catch {
                        adminCommands.append(adminRemoveOrTrash(app.path, isAppBundle: true, itemId: "desktop:\(app.id)", size: max(0, app.size)))
                    }
                }
            }

            // 仅当确实有实质性的管理员命令（排除单独一条 mkdir ~/.Trash）时才发起系统授权
            let hasRealAdminWork = (isPermanent || storageMode == .quarantine) ? !adminCommands.isEmpty : (adminCommands.count > 1)
            if hasRealAdminWork {
                let modeVerb = isPermanent ? "永久删除" : (storageMode == .quarantine ? "移入安全隔离区" : "移至废纸篓")
                onLine("正在请求管理员权限以\(modeVerb)应用本体与所选系统组件（仅需授权一次）…")
                let combinedScript = adminCommands.joined(separator: " ; ") + " ; true"
                let ok = self.runAdminShell(combinedScript, onLine: onLine)
                if !ok {
                    onLine("✗ 管理员授权失败或已取消，操作中止")
                    completion(1)
                    return
                }
                if !self.fm.fileExists(atPath: app.path) {
                    appAlreadyRemoved = true
                    onLine("✓ 已将应用本体与所选系统级组件\(modeVerb)")
                }
                for (orig, stored, tx) in pendingAdminTx {
                    if !self.fm.fileExists(atPath: orig) && self.fm.fileExists(atPath: stored) {
                        txBatch?.items.append(tx)
                    }
                }
            }

            if self.fm.fileExists(atPath: app.path) {
                onLine("✗ 应用本体仍存在，卸载未完成：\(app.path)")
                completion(1)
                return
            }

            // 6. 按用户勾选的模式（移至废纸篓 / 永久删除）处理关联目录与缓存
            for item in chosenItems where item.category != "system" {
                self.removeUserItem(
                    item.path,
                    itemId: "desktop:\(item.kind):\(item.path)",
                    appId: app.bundleId,
                    appName: app.name,
                    size: item.size,
                    permanent: isPermanent,
                    storageMode: storageMode,
                    txBatch: &txBatch,
                    allowedAppleIds: allowedAppleIds,
                    onLine: onLine
                )
            }

            // 7. 按用户勾选撤销/重置系统权限与隐私授权记录（tccutil，禁止操作受保护的 Apple 核心组件）
            let allBundleIds = ([footprint.mainBundleId] + footprint.pluginBundleIds)
                .filter { !$0.isEmpty && !Self.isProtectedAppleIdentifier($0) }
            if !allBundleIds.isEmpty && !chosenPerms.isEmpty {
                let resetAll = chosenPerms.contains { $0.id == "tcc:All" }
                if resetAll {
                    for bid in allBundleIds {
                        _ = try? self.runner.runTool("/usr/bin/tccutil", ["reset", "All", bid], timeout: 10)
                    }
                    onLine("✓ 已清空隐私与安全性授权记录 (tccutil reset All \(footprint.mainBundleId))")
                } else {
                    for perm in chosenPerms where perm.kind == "tcc" && !perm.service.isEmpty {
                        for bid in allBundleIds {
                            _ = try? self.runner.runTool("/usr/bin/tccutil", ["reset", perm.service, bid], timeout: 8)
                        }
                        onLine("✓ 已撤销权限：\(perm.label) (\(perm.service))")
                    }
                }
            }

            // 8. 注销 LaunchServices 与通知中心残留注册
            let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
            if self.fm.isExecutableFile(atPath: lsregister) {
                _ = try? self.runner.runTool(lsregister, ["-u", app.path], timeout: 10)
            }

            if var b = txBatch, !b.items.isEmpty {
                b.summary = "卸载应用：\(app.name)（\(b.items.count) 项）"
                CleanQuarantineManager.shared.commitBatch(b)
                onLine("ℹ 批次号：\(b.batchId) · 可在「卸载历史与还原」中一键还原")
            }

            completion(0)
        }
    }

    private func removeUserItem(
        _ path: String,
        itemId: String,
        appId: String?,
        appName: String,
        size: Int64,
        permanent: Bool,
        storageMode: CleanStorageMode,
        txBatch: inout CleanTransactionBatch?,
        allowedAppleIds: Set<String>,
        onLine: @escaping (String) -> Void
    ) {
        guard Self.isSafeArtifactDeletionPath(path, allowedAppleIds: allowedAppleIds) else {
            onLine("⚠ 安全拦截：已跳过非受控路径 \(path)")
            return
        }
        let clean = Self.lexicalCleanPath(path)
        guard fm.fileExists(atPath: clean) else { return }
        if !permanent {
            if let batchId = txBatch?.batchId {
                do {
                    let tx = try CleanQuarantineManager.shared.stageEntry(
                        batchId: batchId,
                        originalPath: clean,
                        itemId: itemId,
                        appId: appId,
                        appName: appName,
                        category: "desktop-app",
                        size: size,
                        storageMode: storageMode
                    )
                    txBatch?.items.append(tx)
                    onLine(storageMode == .quarantine ? "✓ 已移入安全隔离区：\(clean)" : "✓ 已移至废纸篓：\(clean)")
                    return
                } catch {
                    let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
                    let isTempPath = clean.hasPrefix("/private/tmp/") || clean.hasPrefix("/tmp/") || clean.hasPrefix(tmpRoot.hasSuffix("/") ? tmpRoot : tmpRoot + "/")
                    guard isTempPath else {
                        onLine("⚠ 移入失败（已中止以防误删）：\(clean) — \(error.localizedDescription)")
                        return
                    }
                }
            } else {
                let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
                let isTempPath = clean.hasPrefix("/private/tmp/") || clean.hasPrefix("/tmp/") || clean.hasPrefix(tmpRoot.hasSuffix("/") ? tmpRoot : tmpRoot + "/")
                guard isTempPath else {
                    onLine("⚠ 安全拦截（缺少隔离事务批次，已中止以防永久删除）：\(clean)")
                    return
                }
            }
        }
        do {
            try fm.removeItem(atPath: clean)
            onLine(permanent ? "✓ 已永久删除：\(clean)" : "✓ 已清理临时项：\(clean)")
        } catch {
            onLine("⚠ 无法清理 \(clean)：\(error.localizedDescription)")
        }
    }

    /// 使用 chown -RP（物理模式，绝不穿透符号链接），防止沙盒容器内指向 ~/Desktop、~/Documents 的软链被误改权限
    private static func makeAdminTrashCommand(path: String, trashDir: String, uid: uid_t, gid: gid_t) -> String {
        let base = (path as NSString).lastPathComponent
        let ext = (base as NSString).pathExtension
        let stem = ext.isEmpty ? base : (base as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let initialDest = (trashDir as NSString).appendingPathComponent(base)
        return "if [ -e \(shellQuote(path)) ] || [ -L \(shellQuote(path)) ]; then dest=\(shellQuote(initialDest)); if [ -e \"$dest\" ] || [ -L \"$dest\" ]; then dest=\(shellQuote(trashDir))/\(shellQuote(stem))-\"$(date +%H%M%S)-$$\"\(shellQuote(suffix)); fi; mv \(shellQuote(path)) \"$dest\" && chown -RP \(uid):\(gid) \"$dest\" 2>/dev/null || true; fi"
    }

    private func disableLocalSystemProxies(onLine: @escaping (String) -> Void) {
        guard let listRes = try? runner.runTool("/usr/sbin/networksetup", ["-listallnetworkservices"], timeout: 8),
              listRes.succeeded else { return }
        for line in listRes.stdout.split(separator: "\n") {
            let svc = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if svc.isEmpty || svc.contains("asterisk") || svc.hasPrefix("*") { continue }
            _ = try? runner.runTool("/usr/sbin/networksetup", ["-setwebproxystate", svc, "off"], timeout: 5)
            _ = try? runner.runTool("/usr/sbin/networksetup", ["-setsecurewebproxystate", svc, "off"], timeout: 5)
            _ = try? runner.runTool("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", svc, "off"], timeout: 5)
            _ = try? runner.runTool("/usr/sbin/networksetup", ["-setautoproxystate", svc, "off"], timeout: 5)
            onLine("✓ 已关闭网络服务「\(svc)」的本地代理开关")
        }
    }

    private func recycleAppBundle(_ path: String, deleteAfterRecycle: Bool) -> Bool {
        let targetURL = URL(fileURLWithPath: path)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var recycledURL: URL?
        NSWorkspace.shared.recycle([targetURL]) { urls, err in
            ok = (err == nil)
            recycledURL = urls[targetURL]
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
        guard ok && !fm.fileExists(atPath: path) else { return false }
        if deleteAfterRecycle, let trashed = recycledURL {
            try? fm.removeItem(at: trashed)
        }
        return true
    }

    // MARK: - 升级执行

    func hasMasCLI() -> String? {
        for path in ["/opt/homebrew/bin/mas", "/usr/local/bin/mas"] {
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    func upgrade(
        app: DesktopAppInfo,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ActionRunner.shared.releaseLock() }

            if app.source == "appstore" {
                self.upgradeAppStoreApp(app: app, onLine: onLine, completion: completion)
                return
            }

            if app.source == "sparkle" && !app.updateDownloadURL.isEmpty {
                self.upgradeSparkleApp(app: app, onLine: onLine, completion: completion)
                return
            }

            onLine("该应用没有可用的自动更新源")
            completion(1)
        }
    }

    private func upgradeAppStoreApp(
        app: DesktopAppInfo,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        if let masPath = hasMasCLI(), !app.appStoreId.isEmpty {
            onLine("$ \(masPath) upgrade \(app.appStoreId)")
            let sem = DispatchSemaphore(value: 0)
            var exitCode: Int32 = 1
            runner.streamTool(masPath, ["upgrade", app.appStoreId], timeout: 1800, environment: ProcessInfo.processInfo.environment, onLine: onLine) { code in
                exitCode = code
                sem.signal()
            }
            sem.wait()
            completion(exitCode)
            return
        }

        let targetURL = app.appStoreId.isEmpty
            ? "macappstore://showUpdatesPage"
            : "macappstore://apps.apple.com/app/id\(app.appStoreId)"
        onLine("未检测到 mas CLI，正在打开 App Store 更新页面…")
        onLine("提示：若希望在 Brew Manager 内静默更新 App Store 应用，可执行 brew install mas")
        if let url = URL(string: targetURL) {
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
        completion(0)
    }

    private func upgradeSparkleApp(
        app: DesktopAppInfo,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        let urlStr = app.updateDownloadURL
        let lower = urlStr.lowercased()
        let isZip = lower.contains(".zip")
        let isDmg = lower.contains(".dmg")

        guard isZip || isDmg else {
            onLine("正在打开更新下载页：\(urlStr)")
            if let url = URL(string: urlStr) {
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            }
            completion(0)
            return
        }

        let workDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("brew-manager-update-\(UUID().uuidString)")
        do {
            try fm.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        } catch {
            onLine("✗ 创建临时目录失败：\(error.localizedDescription)")
            completion(1)
            return
        }
        defer { try? fm.removeItem(atPath: workDir) }

        let archivePath = (workDir as NSString).appendingPathComponent(isZip ? "update.zip" : "update.dmg")
        onLine("正在下载更新包：\(urlStr)")
        guard let dl = try? runner.runTool("/usr/bin/curl", ["-fL", "-o", archivePath, urlStr], timeout: 600),
              dl.succeeded else {
            onLine("✗ 下载失败")
            completion(1)
            return
        }
        onLine("✓ 下载完成，正在解压…")

        var newAppPath: String?
        var mountedVolume: String?

        if isZip {
            let extractDir = (workDir as NSString).appendingPathComponent("extracted")
            guard let unzip = try? runner.runTool("/usr/bin/ditto", ["-xk", archivePath, extractDir], timeout: 180),
                  unzip.succeeded else {
                onLine("✗ 解压 zip 失败")
                completion(1)
                return
            }
            newAppPath = findAppBundle(in: extractDir, preferredName: (app.path as NSString).lastPathComponent)
        } else {
            let mountDir = (workDir as NSString).appendingPathComponent("mnt")
            guard let attach = try? runner.runTool("/usr/bin/hdiutil", [
                "attach", archivePath, "-nobrowse", "-readonly", "-mountpoint", mountDir
            ], timeout: 120), attach.succeeded else {
                onLine("✗ 挂载 dmg 失败")
                completion(1)
                return
            }
            mountedVolume = mountDir
            newAppPath = findAppBundle(in: mountDir, preferredName: (app.path as NSString).lastPathComponent)
        }

        defer {
            if let mnt = mountedVolume {
                _ = try? runner.runTool("/usr/bin/hdiutil", ["detach", mnt, "-quiet"], timeout: 30)
            }
        }

        guard let sourceApp = newAppPath else {
            onLine("✗ 更新包内未找到 .app 应用")
            completion(1)
            return
        }

        self.terminateRunningApp(app, onLine: onLine)

        onLine("正在替换 \(app.path)…")
        if app.requiresAdmin {
            let cmd = "rm -rf \(Self.shellQuote(app.path)) && ditto \(Self.shellQuote(sourceApp)) \(Self.shellQuote(app.path))"
            guard runAdminShell(cmd, onLine: onLine) else {
                onLine("✗ 替换失败（权限不足或已取消）")
                completion(1)
                return
            }
        } else {
            let backupPath = (workDir as NSString).appendingPathComponent("backup.app")
            do {
                try fm.moveItem(atPath: app.path, toPath: backupPath)
                try fm.copyItem(atPath: sourceApp, toPath: app.path)
            } catch {
                if !fm.fileExists(atPath: app.path) && fm.fileExists(atPath: backupPath) {
                    try? fm.moveItem(atPath: backupPath, toPath: app.path)
                }
                onLine("✗ 替换失败：\(error.localizedDescription)")
                completion(1)
                return
            }
        }

        onLine("✓ 更新完成")
        completion(0)
    }

    private func findAppBundle(in dir: String, preferredName: String) -> String? {
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
        if entries.contains(preferredName) {
            return (dir as NSString).appendingPathComponent(preferredName)
        }
        if let first = entries.first(where: { $0.hasSuffix(".app") }) {
            return (dir as NSString).appendingPathComponent(first)
        }
        return nil
    }

    // MARK: - 辅助方法

    private func terminateRunningApp(_ app: DesktopAppInfo, onLine: @escaping (String) -> Void) {
        let stdPath = URL(fileURLWithPath: app.path).standardizedFileURL.path.lowercased()
        let running = NSWorkspace.shared.runningApplications.filter { proc in
            if !app.bundleId.isEmpty && proc.bundleIdentifier == app.bundleId { return true }
            if let bURL = proc.bundleURL?.standardizedFileURL.path.lowercased(),
               (bURL == stdPath || bURL.hasPrefix(stdPath + "/")) {
                return true
            }
            if let eURL = proc.executableURL?.standardizedFileURL.path.lowercased(),
               eURL.hasPrefix(stdPath + "/") {
                return true
            }
            return false
        }
        if !running.isEmpty {
            onLine("正在退出运行中的 \(app.name) 及其附属进程…")
            for proc in running { proc.terminate() }
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline && running.contains(where: { !$0.isTerminated }) {
                Thread.sleep(forTimeInterval: 0.15)
            }
            for proc in running where !proc.isTerminated {
                proc.forceTerminate()
            }
        }
        if Self.isSafeAppBundlePath(app.path) {
            let escapedPattern = NSRegularExpression.escapedPattern(for: Self.lexicalCleanPath(app.path) + "/")
            _ = try? runner.runTool("/usr/bin/pkill", ["-f", "^" + escapedPattern], timeout: 5)
        }
    }

    // MARK: - 系统文件防误删多层安全防火墙

    /// 严格清洗 BundleIdentifier / 收据 ID：拒绝任何含 ".."、"/"、空白、通配符或无点号的非标准标识
    private static func sanitizeBundleId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.count <= 200,
              trimmed.contains("."),
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix("."),
              !trimmed.contains("..") else { return "" }
        let ok = trimmed.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39)
                || (sc.value >= 0x41 && sc.value <= 0x5A)
                || (sc.value >= 0x61 && sc.value <= 0x7A)
                || sc == "." || sc == "-" || sc == "_"
        }
        return ok ? trimmed : ""
    }

    /// 内核级 SIP (SF_RESTRICTED) 标志检测，确保受 SIP 保护的系统组件一律禁止卸载
    private static func isSIPProtected(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_flags & UInt32(SF_RESTRICTED)) != 0
    }

    /// 判断是否命中永久保护的 macOS 核心 com.apple.* 命名空间
    private static func isProtectedAppleIdentifier(_ id: String) -> Bool {
        let lower = id.lowercased()
        for prefix in protectedAppleCorePrefixes {
            if lower == prefix || lower.hasPrefix(prefix + ".") {
                return true
            }
        }
        return false
    }

    /// 词法路径标准化：消除 "."、".." 与末尾 "/"，且不解引用末级软链（防止穿透删除软链指向的目标目录）
    private static func lexicalCleanPath(_ raw: String) -> String {
        guard raw.hasPrefix("/") else { return "" }
        var stack: [String] = []
        for comp in raw.split(separator: "/") {
            if comp.isEmpty || comp == "." { continue }
            if comp == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(String(comp))
        }
        return "/" + stack.joined(separator: "/")
    }

    /// 校验待卸载的 .app 本体路径：必须位于 /Applications 或 ~/Applications 顶层，非 SIP 保护且非当前运行自身
    private static func isSafeAppBundlePath(_ rawPath: String) -> Bool {
        let clean = lexicalCleanPath(rawPath)
        guard clean.lowercased().hasSuffix(".app") else { return false }
        let parent = (clean as NSString).deletingLastPathComponent
        let homeApps = lexicalCleanPath((NSHomeDirectory() as NSString).appendingPathComponent("Applications"))
        guard parent == "/Applications" || parent == homeApps else { return false }
        if isSIPProtected(clean) || clean == "/Applications/Safari.app" { return false }
        let selfClean = lexicalCleanPath(Bundle.main.bundlePath)
        if clean.caseInsensitiveCompare(selfClean) == .orderedSame { return false }
        return true
    }

    /// 校验待删除的关联文件夹/文件路径：仅允许落在受控白名单父目录下的直接子项，严禁触碰任何系统目录、核心用户目录或 com.apple.* 系统文件
    private static func isSafeArtifactDeletionPath(_ rawPath: String, allowedAppleIds: Set<String>) -> Bool {
        let clean = lexicalCleanPath(rawPath)
        guard !clean.isEmpty, clean != "/" else { return false }

        // 1. 绝对禁止的系统根前缀
        let forbiddenPrefixes = [
            "/System", "/usr", "/bin", "/sbin", "/etc", "/private/etc",
            "/dev", "/Volumes", "/Cores", "/opt", "/Applications"
        ]
        for fp in forbiddenPrefixes {
            if clean == fp || clean.hasPrefix(fp + "/") { return false }
        }
        if isSIPProtected(clean) { return false }

        let parent = (clean as NSString).deletingLastPathComponent
        let leaf = (clean as NSString).lastPathComponent
        let lowerLeaf = leaf.lowercased()
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return false }

        // 2. 禁止末级目录名命中系统/通用保护名（如 Keychains、CloudStorage、Safari、Finder、Documents 等）
        if unsafeFolderNames.contains(lowerLeaf) || protectedHomeEntries.contains(lowerLeaf) {
            return false
        }

        // 3. 拦截 com.apple.* 系统文件（除非用户正在卸载某款非 SIP 的 App Store Apple 应用且精确匹配其自身 BundleID）
        if lowerLeaf.hasPrefix("com.apple.") || lowerLeaf.hasPrefix("group.com.apple.") {
            if isProtectedAppleIdentifier(lowerLeaf) { return false }
            let matchedExactAllowed = allowedAppleIds.contains { id in
                lowerLeaf == id
                    || lowerLeaf == "\(id).plist"
                    || lowerLeaf == "\(id).savedstate"
                    || lowerLeaf == "\(id).binarycookies"
                    || lowerLeaf == "\(id).shipit"
            }
            if !matchedExactAllowed { return false }
        }

        // 4. 父目录硬白名单校验（必须是白名单目录的直接一级子项，绝不能是父目录本身！）
        let home = lexicalCleanPath(NSHomeDirectory())
        guard !home.isEmpty, home.hasPrefix("/Users/") else { return false }

        if parent == home {
            // 用户主目录顶层仅允许非保护名单内的应用隐藏目录或专属目录
            return !protectedHomeEntries.contains(lowerLeaf) && !unsafeFolderNames.contains(lowerLeaf)
        }

        var allowedParents: Set<String> = [
            "\(home)/.config",
            "\(home)/.local/share",
            "\(home)/.local/state",
            "\(home)/.cache",
            "\(home)/Library/Application Support",
            "\(home)/Library/Containers",
            "\(home)/Library/Group Containers",
            "\(home)/Library/Application Scripts",
            "\(home)/Library/Preferences",
            "\(home)/Library/Preferences/ByHost",
            "\(home)/Library/Cookies",
            "\(home)/Library/Caches",
            "\(home)/Library/HTTPStorages",
            "\(home)/Library/WebKit",
            "\(home)/Library/Saved Application State",
            "\(home)/Library/Logs",
            "\(home)/Library/Logs/DiagnosticReports",
            "\(home)/Library/LaunchAgents",
            "/Library/LaunchDaemons",
            "/Library/LaunchAgents",
            "/Library/PrivilegedHelperTools",
            "/Library/Application Support",
            "/Library/Preferences",
            "/Library/Caches",
            "/Library/Logs",
            "/private/tmp",
            "/tmp",
            lexicalCleanPath(NSTemporaryDirectory())
        ]
        if let darwinCache = darwinUserCacheDir {
            allowedParents.insert(lexicalCleanPath(darwinCache))
        }

        guard allowedParents.contains(parent) else { return false }

        // 5. 确保父目录本身没有被软链劫持到 /System、/usr、/bin、/sbin
        let resolvedParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().path
        for sysRoot in ["/System", "/usr", "/bin", "/sbin"] {
            if resolvedParent == sysRoot || resolvedParent.hasPrefix(sysRoot + "/") {
                return false
            }
        }

        return true
    }

    private func runAdminShell(_ shellCommand: String, onLine: @escaping (String) -> Void) -> Bool {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        guard let res = try? runner.runTool("/usr/bin/osascript", ["-e", appleScript], timeout: 180) else {
            return false
        }
        if !res.succeeded && !res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onLine(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return res.succeeded
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        let partsA = a.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" }).map { String($0) }
        let partsB = b.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" }).map { String($0) }
        let count = max(partsA.count, partsB.count)
        for i in 0..<count {
            let sa = i < partsA.count ? partsA[i] : "0"
            let sb = i < partsB.count ? partsB[i] : "0"
            if let na = Int(sa), let nb = Int(sb) {
                if na < nb { return .orderedAscending }
                if na > nb { return .orderedDescending }
            } else {
                let cmp = sa.compare(sb, options: .numeric)
                if cmp != .orderedSame { return cmp }
            }
        }
        return .orderedSame
    }
}

// MARK: - Sparkle Appcast XML 解析

private final class SparkleAppcastParser: NSObject, XMLParserDelegate {
    struct Item {
        var shortVersion: String = ""
        var version: String = ""
        var downloadURL: String = ""
    }

    private var items: [Item] = []
    private var currentItem: Item?
    private var currentElement = ""
    private var currentText = ""

    func parseBestItem(data: Data) -> Item? {
        items = []
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { return nil }
        return items.max { lhs, rhs in
            let lv = lhs.shortVersion.isEmpty ? lhs.version : lhs.shortVersion
            let rv = rhs.shortVersion.isEmpty ? rhs.version : rhs.shortVersion
            return DesktopAppCore.compareVersions(lv, rv) == .orderedAscending
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        if elementName == "item" {
            currentItem = Item()
        } else if elementName == "enclosure", currentItem != nil {
            if let url = attributeDict["url"] { currentItem?.downloadURL = url }
            if let sv = attributeDict["sparkle:shortVersionString"] { currentItem?.shortVersion = sv }
            if let v = attributeDict["sparkle:version"] { currentItem?.version = v }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentItem != nil {
            if elementName == "sparkle:shortVersionString" && !trimmed.isEmpty {
                currentItem?.shortVersion = trimmed
            } else if elementName == "sparkle:version" && !trimmed.isEmpty {
                currentItem?.version = trimmed
            } else if elementName == "item" {
                if let item = currentItem { items.append(item) }
                currentItem = nil
            }
        }
        currentElement = ""
        currentText = ""
    }
}

// MARK: - 6.14 流式并发体积统计与卸载预览并发计量扩展

extension DesktopAppCore {

    /// 5 并发 + FastAPFSScanner + CleanScanCache + 100ms 节流流式推送（替换原 computeSizes）
    func computeSizesProgressive(
        for apps: [DesktopAppInfo],
        token: ScanCancellationToken,
        force: Bool = false,
        onBatch: @escaping (_ done: Int, _ total: Int, _ partialSizes: [String: Int64]) -> Void
    ) -> [String: Int64] {
        let total = apps.count
        guard total > 0 else { return [:] }

        let lock = NSLock()
        var results: [String: Int64] = [:]
        var pending: [String: Int64] = [:]
        var finished = 0
        var lastEmit = Date().timeIntervalSince1970

        let queue = OperationQueue()
        queue.name = "com.brewmanager.desktop.sizepool"
        queue.maxConcurrentOperationCount = 5
        queue.qualityOfService = .userInitiated

        for app in apps {
            queue.addOperation {
                guard !token.isCancelled else { return }
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                let size = FastAPFSScanner.shared.fastDirectorySize(
                    at: app.path,
                    token: token,
                    useCache: !force
                )
                guard !token.isCancelled else { return }

                var emitBatch: (Int, [String: Int64])?
                lock.lock()
                results[app.id] = size
                pending[app.id] = size
                finished += 1
                let now = Date().timeIntervalSince1970
                if finished == total || pending.count >= 6 || (now - lastEmit) >= 0.10 {
                    lastEmit = now
                    emitBatch = (finished, pending)
                    pending.removeAll(keepingCapacity: true)
                }
                lock.unlock()

                if let (doneNow, batch) = emitBatch {
                    onBatch(doneNow, total, batch)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return token.isCancelled ? [:] : results
    }

    /// 卸载预览并发计量：在 discoverArtifacts 构造路径列表（先填 size = 0）后统一 5 并发高速填充体积
    func fillArtifactSizesConcurrently(_ items: inout [DesktopAppArtifactItem]) {
        guard !items.isEmpty else { return }
        let snapshot = items
        var sizes = [Int64](repeating: 0, count: snapshot.count)
        let lock = NSLock()

        let pool = OperationQueue()
        pool.name = "com.brewmanager.desktop.artifactsize"
        pool.maxConcurrentOperationCount = 5
        pool.qualityOfService = .userInitiated

        for (idx, item) in snapshot.enumerated() where item.kind != "pkg-receipt" {
            pool.addOperation {
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                let sz = FastAPFSScanner.shared.fastDirectorySize(
                    at: item.path,
                    token: nil,
                    useCache: true,
                    maxEntries: 500_000,
                    maxDepth: 24
                )
                lock.lock()
                sizes[idx] = sz
                lock.unlock()
            }
        }
        pool.waitUntilAllOperationsAreFinished()

        for i in items.indices where items[i].kind != "pkg-receipt" {
            items[i].size = sizes[i]
        }
    }
}
