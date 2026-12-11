import Foundation
import AppKit

/// 综合垃圾与缓存清理（Homebrew 缓存/孤立依赖、系统/开发缓存、浏览器缓存、常见社交办公软件缓存、下载文件夹）。
final class CleanCore {

    static let shared = CleanCore()

    private let fm = FileManager.default
    private let core = BrewCore.shared
    private var lastItemsById: [String: CleanCategoryItem] = [:]
    private var lastChildrenByParentId: [String: [String: CleanChildItem]] = [:]

    private init() {}

    // MARK: - 扫描

    func scan(brewSnapshot: ScanSnapshot?) -> CleanScanOverview {
        let home = NSHomeDirectory()
        let userLib = (home as NSString).appendingPathComponent("Library")
        var items: [CleanCategoryItem] = []
        var brewSkipped: [String] = []
        var coveredPaths = Set<String>()

        let installedApps = discoverInstalledApps(home: home)
        let runningBundleIds = collectRunningBundleIds()

        func addDirItem(
            id: String,
            category: String,
            name: String,
            detail: String,
            path: String,
            safety: String = "safe",
            defaultChecked: Bool = true,
            appId: String? = nil,
            appName: String? = nil,
            minSize: Int64 = 1
        ) {
            let cleanPath = URL(fileURLWithPath: path).standardizedFileURL.path
            let lowerPath = cleanPath.lowercased()
            guard !coveredPaths.contains(lowerPath) else { return }
            guard fm.fileExists(atPath: cleanPath), !isSymlinkOrICloudPlaceholder(cleanPath) else { return }
            let size = Scanner.directorySize(cleanPath)
            guard size >= minSize else { return }
            coveredPaths.insert(lowerPath)
            items.append(CleanCategoryItem(
                id: id,
                category: category,
                name: name,
                detail: detail,
                path: cleanPath,
                size: size,
                safety: safety,
                defaultChecked: defaultChecked,
                cleanKind: "trash-dir",
                extraFormulae: [],
                subType: "",
                recommended: false,
                modifiedAt: itemModifiedAt(cleanPath),
                appId: appId,
                appName: appName
            ))
        }

        // 1. Homebrew 缓存与孤立依赖
        if core.isInstalled {
            let snap = brewSnapshot ?? ScanSnapshot(packages: [], scannedAt: Date())
            let preview = ActionRunner.shared.previewCleanup(snapshot: snap)
            brewSkipped = preview.skippedFormulae

            let reclaimable = ActionRunner.parseCleanupReclaimableBytes(preview.cleanupOutput)
            let totalBrewCache = Scanner.directorySize(core.cacheDir)

            if reclaimable > 0 {
                items.append(CleanCategoryItem(
                    id: "brew:cleanup",
                    category: "brew",
                    name: "Homebrew 旧版本与过期缓存",
                    detail: "执行 brew cleanup，清理旧版本公式与过期下载缓存",
                    path: core.cacheDir,
                    size: reclaimable,
                    safety: "safe",
                    defaultChecked: true,
                    cleanKind: "brew-cleanup",
                    extraFormulae: [],
                    subType: "",
                    recommended: true,
                    modifiedAt: nil,
                    appId: nil,
                    appName: nil
                ))
            }
            if totalBrewCache > reclaimable {
                items.append(CleanCategoryItem(
                    id: "brew:cleanup-all",
                    category: "brew",
                    name: "Homebrew 全部下载缓存 (--prune=all)",
                    detail: "连同近期已安装软件的安装包缓存一并清空（含 Cask 下载包）",
                    path: core.cacheDir,
                    size: totalBrewCache,
                    safety: "caution",
                    defaultChecked: false,
                    cleanKind: "brew-cleanup-all",
                    extraFormulae: [],
                    subType: "",
                    recommended: false,
                    modifiedAt: itemModifiedAt(core.cacheDir),
                    appId: nil,
                    appName: nil
                ))
            }
            if !preview.autoremoveFormulae.isEmpty {
                items.append(CleanCategoryItem(
                    id: "brew:autoremove",
                    category: "brew",
                    name: "Homebrew 孤立依赖（\(preview.autoremoveFormulae.count) 个）",
                    detail: preview.autoremoveFormulae.prefix(8).joined(separator: "、")
                        + (preview.autoremoveFormulae.count > 8 ? " 等" : ""),
                    path: "",
                    size: preview.autoremoveSize,
                    safety: "safe",
                    defaultChecked: true,
                    cleanKind: "brew-autoremove",
                    extraFormulae: preview.autoremoveFormulae,
                    subType: "",
                    recommended: true,
                    modifiedAt: nil,
                    appId: nil,
                    appName: nil
                ))
            }
        }

        // 2. 浏览器缓存（仅限 Caches，绝不触碰书签/密码/历史记录/Cookies）
        let browserSpecs: [(id: String, appId: String, appName: String, name: String, path: String)] = [
            ("browser:chrome", "com.google.Chrome", "Google Chrome", "Google Chrome 缓存", "\(userLib)/Caches/Google/Chrome"),
            ("browser:safari-container", "com.apple.Safari", "Safari 浏览器", "Safari 网页缓存", "\(userLib)/Containers/com.apple.Safari/Data/Library/Caches"),
            ("browser:safari", "com.apple.Safari", "Safari 浏览器", "Safari 系统缓存", "\(userLib)/Caches/com.apple.Safari"),
            ("browser:edge", "com.microsoft.edgemac", "Microsoft Edge", "Microsoft Edge 缓存", "\(userLib)/Caches/Microsoft Edge"),
            ("browser:arc", "company.thebrowser.Browser", "Arc", "Arc 浏览器缓存", "\(userLib)/Caches/company.thebrowser.Browser"),
            ("browser:firefox", "org.mozilla.firefox", "Firefox", "Firefox 缓存", "\(userLib)/Caches/Firefox")
        ]
        for b in browserSpecs {
            addDirItem(
                id: b.id,
                category: "browser",
                name: b.name,
                detail: "仅清理网页与图片缓存，不影响书签、密码与登录态",
                path: b.path,
                appId: b.appId,
                appName: b.appName
            )
        }

        // 3. 常见社交与办公软件缓存（归入 apps，按应用分组展示）
        let socialSpecs: [(id: String, appId: String, appName: String, name: String, detail: String, path: String)] = [
            ("social:wechat-cache", "com.tencent.xinwechat", "微信 (WeChat)", "微信 (WeChat) 应用缓存", "仅清理缓存目录，保留聊天记录与接收文件", "\(userLib)/Containers/com.tencent.xinWeChat/Data/Library/Caches"),
            ("social:wechat-tmp", "com.tencent.xinwechat", "微信 (WeChat)", "微信 (WeChat) 临时目录", "沙盒临时文件，安全可清", "\(userLib)/Containers/com.tencent.xinWeChat/Data/tmp"),
            ("social:wecom-cache", "com.tencent.weworkmac", "企业微信 (WeCom)", "企业微信 (WeCom) 应用缓存", "仅清理缓存目录，保留会话与文档", "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Library/Caches"),
            ("social:wecom-lib", "com.tencent.weworkmac", "企业微信 (WeCom)", "企业微信 (WeCom) 媒体缓存", "本地图片/更新缓存", "\(userLib)/Caches/com.tencent.WeWorkMac"),
            ("social:dingtalk-cache", "com.alibaba.dingtalkmac", "钉钉 (DingTalk)", "钉钉 (DingTalk) 应用缓存", "仅清理缓存目录，保留会话记录", "\(userLib)/Caches/com.alibaba.DingTalkMac"),
            ("social:dingtalk-web", "com.alibaba.dingtalkmac", "钉钉 (DingTalk)", "钉钉 (DingTalk) 内核与网页缓存", "内置浏览器及资源缓存", "\(userLib)/Application Support/DingTalkMac/Caches"),
            ("social:qq-cache", "com.tencent.qq", "QQ", "QQ 应用缓存", "仅清理缓存目录，保留聊天记录与文件", "\(userLib)/Containers/com.tencent.qq/Data/Library/Caches"),
            ("social:qq-lib", "com.tencent.qq", "QQ", "QQ 本地缓存", "本地图片与临时缓存", "\(userLib)/Caches/com.tencent.qq"),
            ("social:lark", "com.bytedance.feishu", "飞书 (Feishu)", "飞书 (Lark) 缓存", "仅清理本地缓存，保留会话数据", "\(userLib)/Caches/com.electron.lark"),
            ("social:feishu", "com.bytedance.feishu", "飞书 (Feishu)", "飞书 (Feishu) 缓存", "仅清理本地缓存，保留会话数据", "\(userLib)/Caches/com.bytedance.feishu"),
            ("social:meeting-c", "com.tencent.meeting", "腾讯会议", "腾讯会议缓存", "会议音视频与资源缓存", "\(userLib)/Containers/com.tencent.meeting/Data/Library/Caches"),
            ("social:meeting", "com.tencent.meeting", "腾讯会议", "腾讯会议本地缓存", "应用本地缓存", "\(userLib)/Caches/com.tencent.meeting"),
            ("social:baidunetdisk", "com.baidu.baidunetdisk-mac", "百度网盘", "百度网盘缓存", "缩略图与界面缓存，不动已下载文件", "\(userLib)/Caches/com.baidu.BaiduNetdisk-mac")
        ]
        for s in socialSpecs {
            addDirItem(
                id: s.id,
                category: "apps",
                name: s.name,
                detail: s.detail,
                path: s.path,
                appId: s.appId,
                appName: s.appName
            )
        }

        // 3.1 微信 / 企业微信 聊天记录与自动下载文件（需核对，默认不勾选，支持展开逐项勾选）
        collectWeChatAndWeComData(home: home, userLib: userLib) { id, appId, appName, name, detail, path in
            addDirItem(
                id: id,
                category: "apps",
                name: name,
                detail: detail,
                path: path,
                safety: "caution",
                defaultChecked: false,
                appId: appId,
                appName: appName
            )
        }

        // 3.2 扩展扫描所有应用垃圾缓存（Caches / Containers / Application Support 缓存子目录 / WebKit / Saved State）
        coveredPaths.insert(core.cacheDir.lowercased())
        coveredPaths.insert("\(userLib)/Caches/google".lowercased())
        coveredPaths.insert("\(userLib)/Caches/pip".lowercased())
        collectAllAppCaches(
            userLib: userLib,
            installedApps: installedApps,
            add: { id, appId, appName, name, detail, path in
                addDirItem(
                    id: id,
                    category: "apps",
                    name: name,
                    detail: detail,
                    path: path,
                    safety: "safe",
                    defaultChecked: true,
                    appId: appId,
                    appName: appName,
                    minSize: 100 * 1024
                )
            }
        )

        // 4. 系统与开发缓存
        addDirItem(
            id: "sys:xcode-derived",
            category: "system",
            name: "Xcode 编译缓存 (DerivedData)",
            detail: "可再生构建产物，下次编译会自动重新生成",
            path: "\(userLib)/Developer/Xcode/DerivedData"
        )
        addDirItem(
            id: "sys:pip",
            category: "system",
            name: "pip 下载缓存",
            detail: "Python pip 安装包本地缓存",
            path: "\(userLib)/Caches/pip"
        )
        // ~/Library/Logs：禁止直接删除整个 Logs 根目录，改为按具体应用/子项展开勾选
        let logsRoot = "\(userLib)/Logs"
        if let logEntries = try? fm.contentsOfDirectory(atPath: logsRoot) {
            for entry in logEntries where !entry.hasPrefix(".") {
                let full = URL(fileURLWithPath: (logsRoot as NSString).appendingPathComponent(entry)).standardizedFileURL.path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                let size = itemSize(full)
                guard size > 0 else { continue }
                let identity = resolveAppIdentity(for: entry, installed: installedApps)
                let displayLabel = identity.appName.lowercased() == entry.lowercased()
                    ? "\(entry) 日志"
                    : "\(identity.appName) (\(entry)) 日志"
                items.append(CleanCategoryItem(
                    id: "sys:log:\(entry)",
                    category: "system",
                    name: displayLabel,
                    detail: isDir.boolValue
                        ? "应用运行日志目录 (~/Library/Logs/\(entry))"
                        : "运行日志文件 (~/Library/Logs/\(entry))",
                    path: full,
                    size: size,
                    safety: "safe",
                    defaultChecked: false,
                    cleanKind: isDir.boolValue ? "trash-dir" : "trash-file",
                    extraFormulae: [],
                    subType: "",
                    recommended: false,
                    modifiedAt: itemModifiedAt(full),
                    appId: "group:sys-logs",
                    appName: "用户应用运行日志 (~/Library/Logs)"
                ))
            }
        }

        // 5. 下载文件夹（扫描 ~/Downloads 全部文件与目录，按类型分类，安装包/压缩包标记为推荐清理）
        let downloadsDir = (home as NSString).appendingPathComponent("Downloads")
        if let dlEntries = try? fm.contentsOfDirectory(atPath: downloadsDir) {
            let installerExts: Set<String> = ["dmg", "pkg", "iso", "xip", "app"]
            let archiveExts: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "rar", "7z"]
            let mediaExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "mp4", "mov", "mkv", "avi", "mp3", "wav", "flac", "m4a"]
            let docExts: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "csv", "json", "xml", "html", "log"]

            var dlCandidates: [CleanCategoryItem] = []

            for entry in dlEntries where !entry.hasPrefix(".") {
                let full = (downloadsDir as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isSymlinkOrICloudPlaceholder(full) else { continue }
                let ext = (entry as NSString).pathExtension.lowercased()
                let size = itemSize(full)

                let subType: String
                let kindLabel: String
                let recommended: Bool

                if installerExts.contains(ext) {
                    subType = "installer"
                    kindLabel = "安装包"
                    recommended = true
                } else if isDir.boolValue {
                    subType = "folder"
                    kindLabel = "文件夹"
                    recommended = false
                } else if archiveExts.contains(ext) {
                    subType = "archive"
                    kindLabel = "压缩包"
                    recommended = true
                } else if mediaExts.contains(ext) {
                    subType = "media"
                    kindLabel = "图片/音视频"
                    recommended = false
                } else if docExts.contains(ext) {
                    subType = "document"
                    kindLabel = "文档"
                    recommended = false
                } else {
                    subType = "other"
                    kindLabel = ext.isEmpty ? "其他文件" : "\(ext.uppercased()) 文件"
                    recommended = false
                }

                dlCandidates.append(CleanCategoryItem(
                    id: "dl:\(entry)",
                    category: "downloads",
                    name: entry,
                    detail: recommended ? "下载文件夹 · \(kindLabel)（通常安装/解压后可清理）" : "下载文件夹 · \(kindLabel)",
                    path: full,
                    size: size,
                    safety: "caution",
                    defaultChecked: false,
                    cleanKind: isDir.boolValue ? "trash-dir" : "trash-file",
                    extraFormulae: [],
                    subType: subType,
                    recommended: recommended,
                    modifiedAt: itemModifiedAt(full),
                    appId: nil,
                    appName: nil
                ))
            }
            items.append(contentsOf: dlCandidates)
        }

        applyRecommendationEngine(to: &items, runningBundleIds: runningBundleIds)

        lastItemsById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        lastChildrenByParentId.removeAll()

        let totalSafe = items.filter { $0.safety == "safe" }.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let totalCaution = items.filter { $0.safety != "safe" }.reduce(Int64(0)) { $0 + max(0, $1.size) }

        return CleanScanOverview(
            items: items,
            brewSkipped: brewSkipped,
            totalSafeSize: totalSafe,
            totalCautionSize: totalCaution
        )
    }

    private func isSymlinkOrICloudPlaceholder(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if url.lastPathComponent.hasSuffix(".icloud") { return true }
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]) else {
            return false
        }
        if values.isSymbolicLink == true { return true }
        if values.ubiquitousItemDownloadingStatus == .notDownloaded { return true }
        return false
    }

    private func collectRunningBundleIds() -> Set<String> {
        let collect: () -> Set<String> = {
            var set = Set<String>()
            for app in NSWorkspace.shared.runningApplications {
                if let bid = app.bundleIdentifier?.lowercased(), !bid.isEmpty {
                    set.insert(bid)
                }
            }
            return set
        }
        return Thread.isMainThread ? collect() : DispatchQueue.main.sync(execute: collect)
    }

    private func applyRecommendationEngine(to items: inout [CleanCategoryItem], runningBundleIds: Set<String>) {
        let now = Date().timeIntervalSince1970
        let cooldownSeconds: TimeInterval = 24 * 3600
        let minCacheRecommendBytes: Int64 = 1024 * 1024

        for i in items.indices {
            var item = items[i]
            let appLower = item.appId?.lowercased() ?? ""
            let isRunning = !appLower.isEmpty && runningBundleIds.contains { bid in
                bid == appLower || bid.hasPrefix(appLower + ".")
            }
            item.isRunning = isRunning

            let sizeMB = Double(max(0, item.size)) / (1024.0 * 1024.0)
            let sizeScore = min(log10(sizeMB + 1.0) / log10(2049.0), 1.0) * 60.0
            let ageDays = item.modifiedAt.map { max(0.0, (now - $0) / 86400.0) } ?? 7.0
            let ageScore = min(ageDays / 30.0, 1.0) * 40.0
            item.score = (sizeScore + ageScore).rounded()

            let withinCooldown = item.modifiedAt.map { (now - $0) < cooldownSeconds } ?? false

            if item.category == "downloads" {
                if item.recommended && withinCooldown {
                    item.recommended = false
                    item.skipReason = "24h 内新增"
                } else if !item.recommended {
                    item.skipReason = "需人工核对"
                }
            } else if item.safety != "safe" {
                item.recommended = false
                item.skipReason = "需人工核对"
            } else if isRunning {
                item.recommended = false
                item.skipReason = "应用运行中"
            } else if item.appId == "group:sys-logs" {
                item.recommended = false
                item.skipReason = "需展开自选"
            } else if item.cleanKind == "trash-dir" || item.cleanKind == "trash-file" {
                if withinCooldown {
                    item.recommended = false
                    item.skipReason = "24h 内活跃"
                } else if item.size < minCacheRecommendBytes {
                    item.recommended = false
                    item.skipReason = "体积较小 (<1MB)"
                } else {
                    item.recommended = true
                    item.skipReason = nil
                }
            } else {
                item.recommended = true
                item.skipReason = nil
            }

            items[i] = item
        }
    }

    private func itemSize(_ path: String) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if isDir.boolValue { return Scanner.directorySize(path) }
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
        return Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
    }

    private func itemModifiedAt(_ path: String) -> Double? {
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey])
        return (v?.contentModificationDate ?? v?.addedToDirectoryDate ?? v?.creationDate)?.timeIntervalSince1970
    }

    // MARK: - 展开目录子项

    func listChildren(parentId: String) -> [CleanChildItem] {
        guard let parent = lastItemsById[parentId],
              parent.cleanKind == "trash-dir",
              isSafeCleanPath(parent.path),
              let entries = try? fm.contentsOfDirectory(atPath: parent.path) else {
            return []
        }

        var children: [CleanChildItem] = []
        var byPath: [String: CleanChildItem] = [:]
        for entry in entries where entry != ".DS_Store" {
            let full = URL(fileURLWithPath: (parent.path as NSString).appendingPathComponent(entry)).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isSymlinkOrICloudPlaceholder(full) else { continue }
            let size = itemSize(full)
            let child = CleanChildItem(
                id: full,
                name: entry,
                path: full,
                size: size,
                isDir: isDir.boolValue,
                modifiedAt: itemModifiedAt(full)
            )
            children.append(child)
            byPath[full] = child
        }
        lastChildrenByParentId[parentId] = byPath
        return children
    }

    // MARK: - 执行清理

    struct CleanTarget {
        var id: String
        var childPaths: [String]?
    }

    func cleanSelected(
        targets: [CleanTarget],
        brewSnapshot: ScanSnapshot?,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        let validTargets = targets.compactMap { t -> (CleanCategoryItem, [String]?)? in
            guard let item = lastItemsById[t.id] else { return nil }
            return (item, t.childPaths)
        }
        guard !validTargets.isEmpty else {
            onLine("未选择任何清理项目")
            completion(0)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var failed = 0

            for (item, childPaths) in validTargets {
                switch item.cleanKind {
                case "brew-cleanup", "brew-cleanup-all":
                    let pruneAll = (item.cleanKind == "brew-cleanup-all")
                    let sem = DispatchSemaphore(value: 0)
                    var exitCode: Int32 = 1
                    ActionRunner.shared.runCleanup(pruneAll: pruneAll, onLine: onLine) { code in
                        exitCode = code
                        sem.signal()
                    }
                    sem.wait()
                    if exitCode != 0 { failed += 1 }

                case "brew-autoremove":
                    let sem = DispatchSemaphore(value: 0)
                    var exitCode: Int32 = 1
                    ActionRunner.shared.runAutoremove(snapshot: brewSnapshot, onLine: onLine) { code in
                        exitCode = code
                        sem.signal()
                    }
                    sem.wait()
                    if exitCode != 0 { failed += 1 }

                case "trash-dir", "trash-file":
                    if let subPaths = childPaths {
                        let allowedChildren = self.lastChildrenByParentId[item.id] ?? [:]
                        for cp in subPaths {
                            guard allowedChildren[cp] != nil, self.isSafeCleanPath(cp), !self.isSymlinkOrICloudPlaceholder(cp) else {
                                onLine("⚠ 安全拦截：已跳过非受控或软链/iCloud 路径 \(cp)")
                                failed += 1
                                continue
                            }
                            guard self.fm.fileExists(atPath: cp) else { continue }
                            let childSize = allowedChildren[cp]?.size ?? 0
                            do {
                                try self.fm.trashItem(at: URL(fileURLWithPath: cp), resultingItemURL: nil)
                                self.appendCleanAuditLog(id: item.id, path: cp, size: childSize, status: "trashed")
                                onLine("✓ 已移至废纸篓：\((cp as NSString).lastPathComponent)（\(cp)）")
                            } catch {
                                self.appendCleanAuditLog(id: item.id, path: cp, size: childSize, status: "failed:\(error.localizedDescription)")
                                onLine("✗ 清理失败 \(cp)：\(error.localizedDescription)")
                                failed += 1
                            }
                        }
                    } else {
                        guard self.isSafeCleanPath(item.path), !self.isSymlinkOrICloudPlaceholder(item.path) else {
                            onLine("⚠ 安全拦截：已跳过非受控或软链/iCloud 路径 \(item.path)")
                            failed += 1
                            continue
                        }
                        guard self.fm.fileExists(atPath: item.path) else { continue }
                        do {
                            try self.fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                            self.appendCleanAuditLog(id: item.id, path: item.path, size: item.size, status: "trashed")
                            onLine("✓ 已移至废纸篓：\(item.name)（\(item.path)）")
                        } catch {
                            self.appendCleanAuditLog(id: item.id, path: item.path, size: item.size, status: "failed:\(error.localizedDescription)")
                            onLine("✗ 清理失败 \(item.name)：\(error.localizedDescription)")
                            failed += 1
                        }
                    }

                default:
                    break
                }
            }

            completion(failed == 0 ? 0 : 1)
        }
    }

    private func appendCleanAuditLog(id: String, path: String, size: Int64, status: String) {
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/BrewManager")
        try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logFile = (logDir as NSString).appendingPathComponent("clean-audit.log")
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] status=\(status) id=\(id) size=\(size) path=\(path)\n"
        guard let data = line.data(using: .utf8) else { return }
        if fm.fileExists(atPath: logFile), let fh = FileHandle(forWritingAtPath: logFile) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: logFile), options: .atomic)
        }
    }

    private func collectWeChatAndWeComData(
        home: String,
        userLib: String,
        add: (_ id: String, _ appId: String, _ appName: String, _ name: String, _ detail: String, _ path: String) -> Void
    ) {
        let wxId = "com.tencent.xinwechat"
        let wxName = "微信 (WeChat)"
        let wecomId = "com.tencent.weworkmac"
        let wecomName = "企业微信 (WeCom)"

        // 微信 3.x 沙盒数据：.../com.tencent.xinWeChat/<ver>/<account>/...
        let wechatAppSup = "\(userLib)/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat"
        if let verDirs = try? fm.contentsOfDirectory(atPath: wechatAppSup) {
            for ver in verDirs where !ver.hasPrefix(".") {
                let verPath = (wechatAppSup as NSString).appendingPathComponent(ver)
                guard let acctDirs = try? fm.contentsOfDirectory(atPath: verPath) else { continue }
                for acct in acctDirs where !acct.hasPrefix(".") && acct.count >= 8 {
                    let acctPath = (verPath as NSString).appendingPathComponent(acct)
                    let shortAcct = String(acct.prefix(6))
                    let targets: [(sub: String, name: String, detail: String)] = [
                        ("Message/MessageTemp", "微信 (\(shortAcct)) 自动下载与临时媒体", "含群聊自动下载的图片、视频与文件，可展开按目录勾选"),
                        ("Message", "微信 (\(shortAcct)) 聊天记录与消息库", "⚠ 含本地聊天记录数据库，删除后本地记录不可恢复"),
                        ("Backup", "微信 (\(shortAcct)) 手机聊天备份", "本地备份的手机微信聊天记录")
                    ]
                    for t in targets {
                        let p = (acctPath as NSString).appendingPathComponent(t.sub)
                        if fm.fileExists(atPath: p) {
                            add("social:wx3:\(acct):\(t.sub)", wxId, wxName, t.name, t.detail, p)
                        }
                    }
                }
            }
        }

        // 微信 4.x 沙盒数据：.../Documents/xwechat_files/<account>/...
        let xwechatRoot = "\(userLib)/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
        if let accts = try? fm.contentsOfDirectory(atPath: xwechatRoot) {
            for acct in accts where !acct.hasPrefix(".") {
                let acctPath = (xwechatRoot as NSString).appendingPathComponent(acct)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: acctPath, isDirectory: &isDir), isDir.boolValue else { continue }
                let targets: [(sub: String, name: String, detail: String)] = [
                    ("msg/file", "微信 (\(acct)) 自动下载与接收文件", "接收与自动下载的各类文件，可展开勾选"),
                    ("msg/attach", "微信 (\(acct)) 图片与视频附件", "聊天中自动下载的图片、视频与缩略图"),
                    ("msg", "微信 (\(acct)) 聊天记录与消息目录", "⚠ 含本地聊天记录数据库，删除后本地记录不可恢复"),
                    ("cache", "微信 (\(acct)) 账号缓存", "该账号下的本地临时缓存")
                ]
                for t in targets {
                    let p = (acctPath as NSString).appendingPathComponent(t.sub)
                    if fm.fileExists(atPath: p) {
                        add("social:wx4:\(acct):\(t.sub)", wxId, wxName, t.name, t.detail, p)
                    }
                }
            }
        }

        // 企业微信：.../Data/Documents/Profiles/<id>/... 及 .../Application Support/WXWork/...
        let wecomProfiles = "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Documents/Profiles"
        if let profiles = try? fm.contentsOfDirectory(atPath: wecomProfiles) {
            for prof in profiles where !prof.hasPrefix(".") {
                let profPath = (wecomProfiles as NSString).appendingPathComponent(prof)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: profPath, isDirectory: &isDir), isDir.boolValue else { continue }
                let shortProf = String(prof.prefix(8))
                let targets: [(sub: String, name: String, detail: String)] = [
                    ("Caches/Files", "企业微信 (\(shortProf)) 自动下载与接收文件", "聊天中自动下载的文件与文档，可展开勾选"),
                    ("Caches/Images", "企业微信 (\(shortProf)) 聊天图片缓存", "会话自动下载的图片缓存"),
                    ("Caches", "企业微信 (\(shortProf)) 会话缓存目录", "该企业账号下的本地媒体与临时缓存"),
                    ("Data", "企业微信 (\(shortProf)) 聊天记录与消息库", "⚠ 含本地聊天记录数据库，删除后本地记录不可恢复")
                ]
                for t in targets {
                    let p = (profPath as NSString).appendingPathComponent(t.sub)
                    if fm.fileExists(atPath: p) {
                        add("social:wecom:\(prof):\(t.sub)", wecomId, wecomName, t.name, t.detail, p)
                    }
                }
            }
        }

        let wxworkDir = "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Library/Application Support/WXWork"
        if fm.fileExists(atPath: wxworkDir) {
            add("social:wecom:wxwork", wecomId, wecomName, "企业微信全局数据 (WXWork)", "⚠ 含企业微信全局配置与本地数据，请核对或展开勾选", wxworkDir)
        }
    }

    // MARK: - 全应用垃圾缓存发现与分组归属

    private struct InstalledAppIndex {
        var byBundleId: [String: (id: String, name: String)]
        var byNormName: [String: (id: String, name: String)]
    }

    private static let knownAppNames: [String: (id: String, name: String)] = [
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
        "com.apple.safari": ("com.apple.Safari", "Safari 浏览器"),
        "com.microsoft.edgemac": ("com.microsoft.edgemac", "Microsoft Edge"),
        "company.thebrowser.browser": ("company.thebrowser.Browser", "Arc"),
        "org.mozilla.firefox": ("org.mozilla.firefox", "Firefox"),
        "com.microsoft.vscode": ("com.microsoft.VSCode", "Visual Studio Code"),
        "code": ("com.microsoft.VSCode", "Visual Studio Code"),
        "com.todesktop.230313mzl4w4u92": ("com.todesktop.230313mzl4w4u92", "Cursor"),
        "cursor": ("com.todesktop.230313mzl4w4u92", "Cursor")
    ]

    private static let safeAppSupportCacheSubdirs: [String] = [
        "Cache",
        "Caches",
        "GPUCache",
        "Code Cache",
        "DawnCache",
        "DawnGraphiteCache",
        "DawnWebGPUCache",
        "ShaderCache",
        "CachedData",
        "CacheStorage",
        "Service Worker/CacheStorage",
        "WebStorage",
        "logs",
        "Crashpad/completed",
        "Crashpad/pending"
    ]

    private static func normalizeAppToken(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: ".app", with: "")
            .replacingOccurrences(of: ".savedstate", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    private func discoverInstalledApps(home: String) -> InstalledAppIndex {
        var byBundleId = Self.knownAppNames
        var byNormName: [String: (id: String, name: String)] = [:]
        for (_, v) in Self.knownAppNames {
            byNormName[Self.normalizeAppToken(v.name)] = v
        }

        let appRoots = [
            "/Applications",
            "\(home)/Applications",
            "/Applications/Utilities"
        ]
        for root in appRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let appPath = (root as NSString).appendingPathComponent(entry)
                let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
                guard let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any],
                      let bid = dict["CFBundleIdentifier"] as? String,
                      !bid.isEmpty else { continue }
                let lowerBid = bid.lowercased()
                if lowerBid.hasPrefix("com.apple.") && lowerBid != "com.apple.safari" { continue }

                let rawName = (dict["CFBundleDisplayName"] as? String)
                    ?? (dict["CFBundleName"] as? String)
                    ?? String(entry.dropLast(4))
                let displayName = Self.knownAppNames[lowerBid]?.name ?? rawName
                let canonicalId = Self.knownAppNames[lowerBid]?.id ?? bid

                byBundleId[lowerBid] = (canonicalId, displayName)
                byNormName[Self.normalizeAppToken(rawName)] = (canonicalId, displayName)
                byNormName[Self.normalizeAppToken(String(entry.dropLast(4)))] = (canonicalId, displayName)
            }
        }
        return InstalledAppIndex(byBundleId: byBundleId, byNormName: byNormName)
    }

    private func resolveAppIdentity(for rawKey: String, installed: InstalledAppIndex) -> (appId: String, appName: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if let hit = installed.byBundleId[lower] {
            return (hit.id, hit.name)
        }
        let norm = Self.normalizeAppToken(trimmed)
        if let hit = installed.byNormName[norm] {
            return (hit.id, hit.name)
        }
        for (bid, info) in installed.byBundleId where lower.hasPrefix(bid + ".") {
            return (info.id, info.name)
        }
        let fallbackName = trimmed.hasSuffix(".savedState") ? String(trimmed.dropLast(".savedState".count)) : trimmed
        return (lower, fallbackName)
    }

    private func collectAllAppCaches(
        userLib: String,
        installedApps: InstalledAppIndex,
        add: (_ id: String, _ appId: String, _ appName: String, _ name: String, _ detail: String, _ path: String) -> Void
    ) {
        // 1. ~/Library/Containers/<bundleId>/Data/Library/Caches 与 Data/tmp
        let containersRoot = "\(userLib)/Containers"
        if let containers = try? fm.contentsOfDirectory(atPath: containersRoot) {
            for bid in containers {
                let lower = bid.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") { continue }
                let identity = resolveAppIdentity(for: bid, installed: installedApps)
                let base = (containersRoot as NSString).appendingPathComponent(bid)
                let cacheDir = "\(base)/Data/Library/Caches"
                add("app:container-cache:\(bid)", identity.appId, identity.appName, "\(identity.appName) 沙盒缓存", "应用沙盒 Caches 目录，安全可清", cacheDir)
                let tmpDir = "\(base)/Data/tmp"
                add("app:container-tmp:\(bid)", identity.appId, identity.appName, "\(identity.appName) 沙盒临时目录", "应用沙盒 tmp 临时文件，安全可清", tmpDir)
            }
        }

        // 2. ~/Library/Caches/<entry>
        let cachesRoot = "\(userLib)/Caches"
        if let entries = try? fm.contentsOfDirectory(atPath: cachesRoot) {
            for entry in entries {
                let lower = entry.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") || lower == "homebrew" || lower == "pip" { continue }
                let full = (cachesRoot as NSString).appendingPathComponent(entry)
                let identity = resolveAppIdentity(for: entry, installed: installedApps)
                add("app:cache:\(entry)", identity.appId, identity.appName, "\(identity.appName) 本地缓存", "第三方应用本地缓存 (~/Library/Caches/\(entry))", full)
            }
        }

        // 3. ~/Library/Application Support/<AppFolder>/<safeCacheSubdir>（仅扫描可再生缓存子目录，绝不动配置/数据库）
        let appSupportRoot = "\(userLib)/Application Support"
        let skipAppSupport: Set<String> = [
            "apple", "crashreporter", "mobilesync", "clouddocs", "addressbook",
            "callhistorydb", "dock", "knowledge", "syncservices", "icdd", "fileprovider"
        ]
        if let folders = try? fm.contentsOfDirectory(atPath: appSupportRoot) {
            for folder in folders {
                let lower = folder.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") || skipAppSupport.contains(lower) { continue }
                let folderPath = (appSupportRoot as NSString).appendingPathComponent(folder)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue else { continue }
                let identity = resolveAppIdentity(for: folder, installed: installedApps)
                for sub in Self.safeAppSupportCacheSubdirs {
                    let subPath = (folderPath as NSString).appendingPathComponent(sub)
                    if fm.fileExists(atPath: subPath) {
                        add(
                            "app:appsup:\(folder):\(sub)",
                            identity.appId,
                            identity.appName,
                            "\(identity.appName) \(sub)",
                            "Application Support 可再生缓存目录 (\(folder)/\(sub))",
                            subPath
                        )
                    }
                }
            }
        }

        // 4. ~/Library/WebKit/<bundleId>
        let webkitRoot = "\(userLib)/WebKit"
        if let entries = try? fm.contentsOfDirectory(atPath: webkitRoot) {
            for entry in entries {
                let lower = entry.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") { continue }
                let full = (webkitRoot as NSString).appendingPathComponent(entry)
                let identity = resolveAppIdentity(for: entry, installed: installedApps)
                add("app:webkit:\(entry)", identity.appId, identity.appName, "\(identity.appName) WebKit 缓存", "内置网页渲染缓存 (~/Library/WebKit)", full)
            }
        }

        // 5. ~/Library/Saved Application State/<bundleId>.savedState
        let savedStateRoot = "\(userLib)/Saved Application State"
        if let entries = try? fm.contentsOfDirectory(atPath: savedStateRoot) {
            for entry in entries where entry.hasSuffix(".savedState") {
                let lower = entry.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") { continue }
                let full = (savedStateRoot as NSString).appendingPathComponent(entry)
                let rawBid = String(entry.dropLast(".savedState".count))
                let identity = resolveAppIdentity(for: rawBid, installed: installedApps)
                add("app:savedstate:\(rawBid)", identity.appId, identity.appName, "\(identity.appName) 窗口状态缓存", "应用窗口恢复状态缓存，安全可清", full)
            }
        }
    }

    private func isSafeCleanPath(_ rawPath: String) -> Bool {
        let clean = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        guard clean.hasPrefix(home + "/") else { return false }

        let allowedPrefixes = [
            "\(home)/Library/Caches/",
            "\(home)/Library/Logs/",
            "\(home)/Library/Developer/Xcode/DerivedData",
            "\(home)/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches",
            "\(home)/Library/Containers/com.tencent.xinWeChat/Data/tmp",
            "\(home)/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/",
            "\(home)/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/",
            "\(home)/Library/Containers/com.tencent.WeWorkMac/Data/Library/Caches",
            "\(home)/Library/Containers/com.tencent.WeWorkMac/Data/Library/Application Support/WXWork",
            "\(home)/Library/Containers/com.tencent.WeWorkMac/Data/Documents/",
            "\(home)/Library/Containers/com.tencent.qq/Data/Library/Caches",
            "\(home)/Library/Containers/com.tencent.meeting/Data/Library/Caches",
            "\(home)/Library/Containers/com.apple.Safari/Data/Library/Caches",
            "\(home)/Library/Application Support/DingTalkMac/Caches",
            "\(home)/Downloads/"
        ]
        if allowedPrefixes.contains(where: { clean == $0 || clean.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) {
            return true
        }

        // 动态非 Apple 应用沙盒缓存 / tmp
        let containersPrefix = "\(home)/Library/Containers/"
        if clean.hasPrefix(containersPrefix) {
            let rel = String(clean.dropFirst(containersPrefix.count))
            let comps = rel.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count >= 3, !comps[0].lowercased().hasPrefix("com.apple.") {
                let tail = comps.dropFirst().joined(separator: "/")
                if tail == "Data/Library/Caches" || tail.hasPrefix("Data/Library/Caches/")
                    || tail == "Data/tmp" || tail.hasPrefix("Data/tmp/") {
                    return true
                }
            }
        }

        // 动态非 Apple 应用 WebKit / Saved Application State
        let webkitPrefix = "\(home)/Library/WebKit/"
        if clean.hasPrefix(webkitPrefix) {
            let rel = String(clean.dropFirst(webkitPrefix.count))
            if let first = rel.split(separator: "/").first, !first.lowercased().hasPrefix("com.apple.") {
                return true
            }
        }

        let savedPrefix = "\(home)/Library/Saved Application State/"
        if clean.hasPrefix(savedPrefix) {
            let rel = String(clean.dropFirst(savedPrefix.count))
            if let first = rel.split(separator: "/").first,
               first.hasSuffix(".savedState"),
               !first.lowercased().hasPrefix("com.apple.") {
                return true
            }
        }

        // 动态 ~/Library/Application Support/<AppFolder>/<safeCacheSubdir>
        let appSupPrefix = "\(home)/Library/Application Support/"
        if clean.hasPrefix(appSupPrefix) {
            let rel = String(clean.dropFirst(appSupPrefix.count))
            let comps = rel.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count >= 2, !comps[0].lowercased().hasPrefix("com.apple.") {
                let tail = comps.dropFirst().joined(separator: "/")
                return Self.safeAppSupportCacheSubdirs.contains { sub in
                    tail == sub || tail.hasPrefix(sub + "/")
                }
            }
        }

        return false
    }
}
