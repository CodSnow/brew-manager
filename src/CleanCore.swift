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

        func addDirItem(
            id: String,
            category: String,
            name: String,
            detail: String,
            path: String,
            safety: String = "safe",
            defaultChecked: Bool = true
        ) {
            let cleanPath = URL(fileURLWithPath: path).standardizedFileURL.path
            guard fm.fileExists(atPath: cleanPath) else { return }
            let size = Scanner.directorySize(cleanPath)
            guard size > 0 else { return }
            coveredPaths.insert(cleanPath.lowercased())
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
                modifiedAt: itemModifiedAt(cleanPath)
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
                    modifiedAt: nil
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
                    modifiedAt: itemModifiedAt(core.cacheDir)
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
                    modifiedAt: nil
                ))
            }
        }

        // 2. 浏览器缓存（仅限 Caches，绝不触碰书签/密码/历史记录/Cookies）
        let browserSpecs: [(id: String, name: String, path: String)] = [
            ("browser:chrome", "Google Chrome 缓存", "\(userLib)/Caches/Google/Chrome"),
            ("browser:safari-container", "Safari 网页缓存", "\(userLib)/Containers/com.apple.Safari/Data/Library/Caches"),
            ("browser:safari", "Safari 系统缓存", "\(userLib)/Caches/com.apple.Safari"),
            ("browser:edge", "Microsoft Edge 缓存", "\(userLib)/Caches/Microsoft Edge"),
            ("browser:arc", "Arc 浏览器缓存", "\(userLib)/Caches/company.thebrowser.Browser"),
            ("browser:firefox", "Firefox 缓存", "\(userLib)/Caches/Firefox")
        ]
        for b in browserSpecs {
            addDirItem(
                id: b.id,
                category: "browser",
                name: b.name,
                detail: "仅清理网页与图片缓存，不影响书签、密码与登录态",
                path: b.path
            )
        }

        // 3. 常见社交与办公软件缓存（仅清理 Caches / Temp，绝不触碰聊天数据库与接收文件）
        let socialSpecs: [(id: String, name: String, detail: String, path: String)] = [
            ("social:wechat-cache", "微信 (WeChat) 应用缓存", "仅清理缓存目录，保留聊天记录与接收文件", "\(userLib)/Containers/com.tencent.xinWeChat/Data/Library/Caches"),
            ("social:wechat-tmp", "微信 (WeChat) 临时目录", "沙盒临时文件，安全可清", "\(userLib)/Containers/com.tencent.xinWeChat/Data/tmp"),
            ("social:wecom-cache", "企业微信 (WeCom) 应用缓存", "仅清理缓存目录，保留会话与文档", "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Library/Caches"),
            ("social:wecom-lib", "企业微信 (WeCom) 媒体缓存", "本地图片/更新缓存", "\(userLib)/Caches/com.tencent.WeWorkMac"),
            ("social:dingtalk-cache", "钉钉 (DingTalk) 应用缓存", "仅清理缓存目录，保留会话记录", "\(userLib)/Caches/com.alibaba.DingTalkMac"),
            ("social:dingtalk-web", "钉钉 (DingTalk) 内核与网页缓存", "内置浏览器及资源缓存", "\(userLib)/Application Support/DingTalkMac/Caches"),
            ("social:qq-cache", "QQ 应用缓存", "仅清理缓存目录，保留聊天记录与文件", "\(userLib)/Containers/com.tencent.qq/Data/Library/Caches"),
            ("social:qq-lib", "QQ 本地缓存", "本地图片与临时缓存", "\(userLib)/Caches/com.tencent.qq"),
            ("social:lark", "飞书 (Lark) 缓存", "仅清理本地缓存，保留会话数据", "\(userLib)/Caches/com.electron.lark"),
            ("social:feishu", "飞书 (Feishu) 缓存", "仅清理本地缓存，保留会话数据", "\(userLib)/Caches/com.bytedance.feishu"),
            ("social:meeting-c", "腾讯会议缓存", "会议音视频与资源缓存", "\(userLib)/Containers/com.tencent.meeting/Data/Library/Caches"),
            ("social:meeting", "腾讯会议本地缓存", "应用本地缓存", "\(userLib)/Caches/com.tencent.meeting"),
            ("social:baidunetdisk", "百度网盘缓存", "缩略图与界面缓存，不动已下载文件", "\(userLib)/Caches/com.baidu.BaiduNetdisk-mac")
        ]
        for s in socialSpecs {
            addDirItem(
                id: s.id,
                category: "social",
                name: s.name,
                detail: s.detail,
                path: s.path
            )
        }

        // 3.1 微信 / 企业微信 聊天记录与自动下载文件（需核对，默认不勾选，支持展开逐项勾选）
        collectWeChatAndWeComData(home: home, userLib: userLib) { id, name, detail, path in
            addDirItem(
                id: id,
                category: "social",
                name: name,
                detail: detail,
                path: path,
                safety: "caution",
                defaultChecked: false
            )
        }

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
        addDirItem(
            id: "sys:logs",
            category: "system",
            name: "用户应用运行日志 (~/Library/Logs)",
            detail: "历史运行与崩溃日志，安全可清",
            path: "\(userLib)/Logs"
        )

        // 扫描 ~/Library/Caches 下尚未列出的大型第三方应用缓存（>= 5MB，跳过 com.apple.*、Homebrew 与已分类目录）
        let cachesRoot = "\(userLib)/Caches"
        coveredPaths.insert(core.cacheDir.lowercased())
        coveredPaths.insert("\(cachesRoot)/google".lowercased())
        if let entries = try? fm.contentsOfDirectory(atPath: cachesRoot) {
            for entry in entries {
                let lower = entry.lowercased()
                if lower.hasPrefix(".") || lower.hasPrefix("com.apple.") || lower == "homebrew" { continue }
                let full = URL(fileURLWithPath: (cachesRoot as NSString).appendingPathComponent(entry)).standardizedFileURL.path
                if coveredPaths.contains(full.lowercased()) { continue }
                let size = Scanner.directorySize(full)
                guard size >= 5 * 1024 * 1024 else { continue }
                items.append(CleanCategoryItem(
                    id: "sys:cache:\(entry)",
                    category: "system",
                    name: "\(entry) 缓存",
                    detail: "第三方应用本地缓存 (~/Library/Caches)",
                    path: full,
                    size: size,
                    safety: "safe",
                    defaultChecked: true,
                    cleanKind: "trash-dir",
                    extraFormulae: [],
                    subType: "",
                    recommended: false,
                    modifiedAt: itemModifiedAt(full)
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
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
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
                    modifiedAt: itemModifiedAt(full)
                ))
            }
            items.append(contentsOf: dlCandidates)
        }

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
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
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
                            guard allowedChildren[cp] != nil, self.isSafeCleanPath(cp) else {
                                onLine("⚠ 安全拦截：已跳过非受控子路径 \(cp)")
                                failed += 1
                                continue
                            }
                            guard self.fm.fileExists(atPath: cp) else { continue }
                            do {
                                try self.fm.trashItem(at: URL(fileURLWithPath: cp), resultingItemURL: nil)
                                onLine("✓ 已移至废纸篓：\((cp as NSString).lastPathComponent)（\(cp)）")
                            } catch {
                                onLine("✗ 清理失败 \(cp)：\(error.localizedDescription)")
                                failed += 1
                            }
                        }
                    } else {
                        guard self.isSafeCleanPath(item.path) else {
                            onLine("⚠ 安全拦截：已跳过非受控路径 \(item.path)")
                            failed += 1
                            continue
                        }
                        guard self.fm.fileExists(atPath: item.path) else { continue }
                        do {
                            try self.fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                            onLine("✓ 已移至废纸篓：\(item.name)（\(item.path)）")
                        } catch {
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

    private func collectWeChatAndWeComData(
        home: String,
        userLib: String,
        add: (_ id: String, _ name: String, _ detail: String, _ path: String) -> Void
    ) {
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
                            add("social:wx3:\(acct):\(t.sub)", t.name, t.detail, p)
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
                        add("social:wx4:\(acct):\(t.sub)", t.name, t.detail, p)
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
                        add("social:wecom:\(prof):\(t.sub)", t.name, t.detail, p)
                    }
                }
            }
        }

        let wxworkDir = "\(userLib)/Containers/com.tencent.WeWorkMac/Data/Library/Application Support/WXWork"
        if fm.fileExists(atPath: wxworkDir) {
            add("social:wecom:wxwork", "企业微信全局数据 (WXWork)", "⚠ 含企业微信全局配置与本地数据，请核对或展开勾选", wxworkDir)
        }
    }

    private func isSafeCleanPath(_ rawPath: String) -> Bool {
        let clean = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        guard clean.hasPrefix(home + "/") else { return false }

        let allowedPrefixes = [
            "\(home)/Library/Caches/",
            "\(home)/Library/Logs",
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
        return allowedPrefixes.contains { clean == $0 || clean.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }
}
