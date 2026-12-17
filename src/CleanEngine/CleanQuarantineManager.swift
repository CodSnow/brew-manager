import Foundation
import AppKit
import Darwin

/// 事务化隔离区与急救恢复中心：
/// - 隔离区根目录：~/Library/Application Support/BrewManager/Quarantine/<batchId>/
/// - 事务清单目录：~/Library/Application Support/BrewManager/history/<batchId>.json
/// 以上两处目录均注册在 Tier 3 永久黑名单中，严禁任何清理任务自删。
final class CleanQuarantineManager {

    static let shared = CleanQuarantineManager()

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.brewmanager.clean.quarantine.io")
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    let appSupportRoot: String
    let quarantineRoot: String
    let historyRoot: String

    private init() {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        self.appSupportRoot = "\(home)/Library/Application Support/BrewManager"
        self.quarantineRoot = "\(appSupportRoot)/Quarantine"
        self.historyRoot = "\(appSupportRoot)/history"
        ensureBaseDirs()
    }

    private func ensureBaseDirs() {
        try? fm.createDirectory(atPath: quarantineRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(atPath: historyRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// 探测当前进程是否拥有操作 ~/.Trash 的权限（间接判断 FDA）
    func hasTrashDirectAccess() -> Bool {
        let trash = (NSHomeDirectory() as NSString).appendingPathComponent(".Trash")
        return (try? fm.contentsOfDirectory(atPath: trash)) != nil
    }

    // MARK: - 批次生命周期

    func makeBatchId() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let shortUUID = String(UUID().uuidString.prefix(8)).lowercased()
        return "clean-\(fmt.string(from: Date()))-\(shortUUID)"
    }

    func beginBatch(storageMode: CleanStorageMode) -> CleanTransactionBatch {
        ensureBaseDirs()
        let batchId = makeBatchId()
        if storageMode == .quarantine {
            let batchDir = (quarantineRoot as NSString).appendingPathComponent(batchId)
            try? fm.createDirectory(atPath: batchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return CleanTransactionBatch(
            batchId: batchId,
            createdAt: Date().timeIntervalSince1970,
            storageMode: storageMode,
            totalSize: 0,
            itemCount: 0,
            status: "active",
            items: [],
            brewRemovedFormulae: [],
            cliCommands: [],
            summary: ""
        )
    }

    /// 计算隔离区存储路径（同卷 APFS 原子迁移目标）
    func quarantineDestination(batchId: String, originalPath: String, entryId: String) -> String {
        let cleanOrig = URL(fileURLWithPath: originalPath).standardizedFileURL.path
        let homePrefix = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
        let relPath = cleanOrig.hasPrefix(homePrefix)
            ? String(cleanOrig.dropFirst(homePrefix.count))
            : String(cleanOrig.drop(while: { $0 == "/" }))
        let batchDir = (quarantineRoot as NSString).appendingPathComponent(batchId)
        var dest = (batchDir as NSString).appendingPathComponent(relPath)
        if fm.fileExists(atPath: dest) {
            dest = "\(dest).\(entryId.prefix(6))"
        }
        return dest
    }

    /// 捕获指定路径当前的 POSIX 元数据并构建事务记录（供提权移动后直接入账）
    func captureTransactionMetadata(
        originalPath: String,
        storedPath: String,
        itemId: String,
        appId: String?,
        appName: String?,
        category: String,
        storageMode: CleanStorageMode,
        size: Int64
    ) -> CleanTransactionItem {
        let cleanOrig = URL(fileURLWithPath: originalPath).standardizedFileURL.path
        let parentDir = (cleanOrig as NSString).deletingLastPathComponent
        var st = stat()
        let exists = lstat(cleanOrig, &st) == 0
        let wasDir = exists && ((st.st_mode & S_IFMT) == S_IFDIR)
        let perms = exists ? Int(st.st_mode & 0o7777) : (wasDir ? 0o755 : 0o644)
        var parentSt = stat()
        let parentPerms = (lstat(parentDir, &parentSt) == 0) ? Int(parentSt.st_mode & 0o7777) : 0o755
        return CleanTransactionItem(
            entryId: UUID().uuidString.lowercased(),
            itemId: itemId,
            appId: appId,
            appName: appName,
            category: category,
            originalPath: cleanOrig,
            parentDirectory: parentDir,
            storedPath: storedPath,
            storageMode: storageMode,
            size: size,
            wasDirectory: wasDir,
            posixPermissions: perms,
            parentPermissions: parentPerms,
            status: "active",
            restoredAt: nil
        )
    }

    /// 事务化移入隔离区或废纸篓：完整捕获原 POSIX 权限、父目录权限与真实目标路径
    func stageEntry(
        batchId: String,
        originalPath: String,
        itemId: String,
        appId: String?,
        appName: String?,
        category: String,
        size: Int64,
        storageMode: CleanStorageMode
    ) throws -> CleanTransactionItem {
        ensureBaseDirs()
        let cleanOrig = URL(fileURLWithPath: originalPath).standardizedFileURL.path
        let parentDir = (cleanOrig as NSString).deletingLastPathComponent

        var st = stat()
        guard lstat(cleanOrig, &st) == 0 else {
            throw NSError(domain: "CleanQuarantine", code: 2, userInfo: [NSLocalizedDescriptionKey: "路径不存在：\(cleanOrig)"])
        }
        let wasDir = (st.st_mode & S_IFMT) == S_IFDIR
        let perms = Int(st.st_mode & 0o7777)

        var parentSt = stat()
        let parentPerms = (lstat(parentDir, &parentSt) == 0) ? Int(parentSt.st_mode & 0o7777) : 0o755

        let entryId = UUID().uuidString.lowercased()
        let storedPath: String

        switch storageMode {
        case .quarantine:
            let dest = quarantineDestination(batchId: batchId, originalPath: cleanOrig, entryId: entryId)
            let destParent = (dest as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: destParent, withIntermediateDirectories: true)
            // 同卷 APFS 原子重命名（零物理块拷贝、保留全部扩展属性与权限）
            try fm.moveItem(atPath: cleanOrig, toPath: dest)
            storedPath = dest

        case .trash:
            var trashedNSURL: NSURL?
            try fm.trashItem(at: URL(fileURLWithPath: cleanOrig), resultingItemURL: &trashedNSURL)
            storedPath = trashedNSURL?.path ?? ""

        case .cli:
            storedPath = ""
        }

        return CleanTransactionItem(
            entryId: entryId,
            itemId: itemId,
            appId: appId,
            appName: appName,
            category: category,
            originalPath: cleanOrig,
            parentDirectory: parentDir,
            storedPath: storedPath,
            storageMode: storageMode,
            size: size,
            wasDirectory: wasDir,
            posixPermissions: perms,
            parentPermissions: parentPerms,
            status: "active",
            restoredAt: nil
        )
    }

    func commitBatch(_ batch: CleanTransactionBatch) {
        ioQueue.sync {
            ensureBaseDirs()
            var finalBatch = batch
            finalBatch.itemCount = finalBatch.items.count
            finalBatch.totalSize = finalBatch.items.reduce(Int64(0)) { $0 + max(0, $1.size) }
            if finalBatch.items.isEmpty && finalBatch.brewRemovedFormulae.isEmpty && finalBatch.cliCommands.isEmpty {
                // 空批次直接回收空目录
                let batchDir = (quarantineRoot as NSString).appendingPathComponent(finalBatch.batchId)
                try? fm.removeItem(atPath: batchDir)
                return
            }
            let manifestPath = manifestPath(for: finalBatch.batchId)
            if let data = try? encoder.encode(finalBatch) {
                try? data.write(to: URL(fileURLWithPath: manifestPath), options: .atomic)
            }
        }
    }

    // MARK: - 历史查询与空间汇总

    func listBatches() -> [CleanTransactionBatch] {
        ioQueue.sync {
            loadAllBatchesUnlocked()
        }
    }

    func summary(expiryDays: Double = 7.0) -> CleanQuarantineSummary {
        ioQueue.sync {
            let batches = loadAllBatchesUnlocked()
            let now = Date().timeIntervalSince1970
            let expirySec = expiryDays * 86400.0

            var activeBatches = 0
            var expiredBatches = 0
            for b in batches where b.storageMode == .quarantine && b.status != "purged" && b.status != "restored" {
                let hasActiveItem = b.items.contains { $0.status == "active" }
                if hasActiveItem {
                    activeBatches += 1
                    if (now - b.createdAt) >= expirySec {
                        expiredBatches += 1
                    }
                }
            }
            let totalSize = Scanner.directorySize(quarantineRoot)
            return CleanQuarantineSummary(
                totalSize: totalSize,
                activeBatchCount: activeBatches,
                expiredBatchCount: expiredBatches,
                quarantineRoot: quarantineRoot,
                batches: batches
            )
        }
    }

    // MARK: - 通道 A：一键无损撤销与安全合并

    func restore(
        batchId: String,
        filterAppId: String? = nil,
        filterEntryIds: Set<String>? = nil,
        conflictPolicy: CleanRestoreConflictPolicy = .safeMerge,
        onLine: @escaping (String) -> Void
    ) -> CleanRestoreResult {
        ioQueue.sync {
            guard var batch = loadBatchUnlocked(batchId: batchId) else {
                onLine("✗ 未找到清理批次记录：\(batchId)")
                return CleanRestoreResult(
                    batchId: batchId, restoredCount: 0, mergedCount: 0, skippedCount: 0, failedCount: 1,
                    requiresFinderPutBack: false, finderRevealPaths: [],
                    messages: ["未找到批次记录 \(batchId)"]
                )
            }

            var restored = 0
            var merged = 0
            var skipped = 0
            var failed = 0
            var finderReveal: [String] = []
            var messages: [String] = []
            let canTouchTrash = hasTrashDirectAccess()

            for idx in batch.items.indices {
                var entry = batch.items[idx]
                guard entry.status == "active" else { continue }
                if let fApp = filterAppId, !fApp.isEmpty, entry.appId?.lowercased() != fApp.lowercased() {
                    continue
                }
                if let fIds = filterEntryIds, !fIds.contains(entry.entryId) {
                    continue
                }

                // 废纸篓模式且无 FDA：无法直接用 FileManager 迁回，收集路径由 Finder 精准选中引导「放回原处」
                if entry.storageMode == .trash && !canTouchTrash {
                    if !entry.storedPath.isEmpty {
                        finderReveal.append(entry.storedPath)
                    }
                    skipped += 1
                    let msg = "⚠ 未开启完全磁盘访问权限，已在访达废纸篓定位：\(entry.originalPath)"
                    messages.append(msg)
                    onLine(msg)
                    continue
                }

                guard !entry.storedPath.isEmpty, fm.fileExists(atPath: entry.storedPath) else {
                    failed += 1
                    let msg = "✗ 暂存文件已不存在（可能已被手动清空），可使用「急救修复目录结构」重建骨架：\(entry.originalPath)"
                    messages.append(msg)
                    onLine(msg)
                    continue
                }

                do {
                    // 1. 先确保父目录骨架存在并恢复权限
                    if !fm.fileExists(atPath: entry.parentDirectory) {
                        do {
                            try fm.createDirectory(
                                atPath: entry.parentDirectory,
                                withIntermediateDirectories: true,
                                attributes: [.posixPermissions: entry.parentPermissions]
                            )
                        } catch {
                            _ = Self.adminMove(from: nil, to: nil, ensureDir: entry.parentDirectory, chmodOctal: nil)
                        }
                    }

                    // 2. 目标路径为空：直接 O(1) 原子迁回（权限不足时自动尝试管理员提权迁回，如 /Applications/*.app）
                    if !fm.fileExists(atPath: entry.originalPath) {
                        do {
                            try fm.moveItem(atPath: entry.storedPath, toPath: entry.originalPath)
                            try? fm.setAttributes([.posixPermissions: entry.posixPermissions], ofItemAtPath: entry.originalPath)
                        } catch {
                            let ok = Self.adminMove(
                                from: entry.storedPath,
                                to: entry.originalPath,
                                ensureDir: entry.parentDirectory,
                                chmodOctal: String(entry.posixPermissions, radix: 8)
                            )
                            if !ok { throw error }
                        }
                        if entry.originalPath.lowercased().hasSuffix(".app") {
                            let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
                            if fm.isExecutableFile(atPath: lsregister) {
                                _ = try? ProcessRunner.shared.runTool(lsregister, ["-f", entry.originalPath], timeout: 10)
                            }
                        }
                        entry.status = "restored"
                        entry.restoredAt = Date().timeIntervalSince1970
                        restored += 1
                        let msg = "✓ 已无损还原：\(entry.originalPath)"
                        messages.append(msg)
                        onLine(msg)
                    } else {
                        // 3. 应用重启后已在原位置重建文件/目录：按冲突策略处理，绝不粗暴覆盖
                        switch conflictPolicy {
                        case .skipExisting:
                            skipped += 1
                            let msg = "· 原路径已存在新文件，已跳过：\(entry.originalPath)"
                            messages.append(msg)
                            onLine(msg)

                        case .safeMerge:
                            if entry.wasDirectory {
                                let mergedFiles = try mergeDirectoryMissingOnly(from: entry.storedPath, into: entry.originalPath)
                                let hasLeftover = (try? fm.subpathsOfDirectory(atPath: entry.storedPath).contains { sub in
                                    var isDir: ObjCBool = false
                                    let p = (entry.storedPath as NSString).appendingPathComponent(sub)
                                    return fm.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
                                }) ?? false
                                entry.status = "restored"
                                entry.restoredAt = Date().timeIntervalSince1970
                                merged += 1
                                let msg = hasLeftover
                                    ? "✓ 已安全合并补缺（补回 \(mergedFiles) 项，冲突旧文件仍保留于隔离区以防丢失）：\(entry.originalPath)"
                                    : "✓ 已安全合并补缺（补回 \(mergedFiles) 项，保留应用新建文件）：\(entry.originalPath)"
                                messages.append(msg)
                                onLine(msg)
                            } else {
                                // 单文件冲突：保留应用新建的活跃文件，把历史原件放至旁路 .restored 文件供查阅
                                let sidecar = "\(entry.originalPath).restored-\(Int(Date().timeIntervalSince1970))"
                                try fm.moveItem(atPath: entry.storedPath, toPath: sidecar)
                                entry.status = "restored"
                                entry.restoredAt = Date().timeIntervalSince1970
                                merged += 1
                                let msg = "✓ 原文件已被应用重建，历史原件已旁路恢复至：\(sidecar)"
                                messages.append(msg)
                                onLine(msg)
                            }

                        case .backupAndOverwrite:
                            let backupPath = "\(entry.originalPath).bak-\(Int(Date().timeIntervalSince1970))"
                            try fm.moveItem(atPath: entry.originalPath, toPath: backupPath)
                            try fm.moveItem(atPath: entry.storedPath, toPath: entry.originalPath)
                            try? fm.setAttributes([.posixPermissions: entry.posixPermissions], ofItemAtPath: entry.originalPath)
                            entry.status = "restored"
                            entry.restoredAt = Date().timeIntervalSince1970
                            restored += 1
                            let msg = "✓ 已备份现存文件为 \(backupPath) 并完整回滚原件：\(entry.originalPath)"
                            messages.append(msg)
                            onLine(msg)
                        }
                    }
                    batch.items[idx] = entry
                } catch {
                    failed += 1
                    let msg = "✗ 还原失败 \(entry.originalPath)：\(error.localizedDescription)"
                    messages.append(msg)
                    onLine(msg)
                }
            }

            // 更新批次状态并清理空的隔离区目录
            let remainingActive = batch.items.filter { $0.status == "active" }.count
            if remainingActive == 0 {
                batch.status = "restored"
                if batch.storageMode == .quarantine {
                    let batchDir = (quarantineRoot as NSString).appendingPathComponent(batch.batchId)
                    let hasRemainingFiles = (try? fm.subpathsOfDirectory(atPath: batchDir).contains { sub in
                        var isDir: ObjCBool = false
                        let p = (batchDir as NSString).appendingPathComponent(sub)
                        return fm.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
                    }) ?? false
                    if !hasRemainingFiles {
                        try? fm.removeItem(atPath: batchDir)
                    }
                }
            } else if restored > 0 || merged > 0 {
                batch.status = "partial_restored"
            }
            saveBatchUnlocked(batch)

            // 若有废纸篓无 FDA 条目，在主线程调用访达高亮选中
            if !finderReveal.isEmpty {
                let urls = finderReveal.map { URL(fileURLWithPath: $0) }
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                }
            }

            return CleanRestoreResult(
                batchId: batchId,
                restoredCount: restored,
                mergedCount: merged,
                skippedCount: skipped,
                failedCount: failed,
                requiresFinderPutBack: !finderReveal.isEmpty,
                finderRevealPaths: finderReveal,
                messages: messages
            )
        }
    }

    /// 递归安全合并：仅迁回目标目录中缺失的文件，保留应用新生成的活跃文件
    private func mergeDirectoryMissingOnly(from srcDir: String, into dstDir: String) throws -> Int {
        var movedCount = 0
        guard let entries = try? fm.contentsOfDirectory(atPath: srcDir) else { return 0 }
        for name in entries {
            let src = (srcDir as NSString).appendingPathComponent(name)
            let dst = (dstDir as NSString).appendingPathComponent(name)
            var isSrcDir: ObjCBool = false
            guard fm.fileExists(atPath: src, isDirectory: &isSrcDir) else { continue }
            if !fm.fileExists(atPath: dst) {
                try fm.moveItem(atPath: src, toPath: dst)
                movedCount += 1
            } else if isSrcDir.boolValue {
                var isDstDir: ObjCBool = false
                if fm.fileExists(atPath: dst, isDirectory: &isDstDir), isDstDir.boolValue {
                    movedCount += try mergeDirectoryMissingOnly(from: src, into: dst)
                }
            }
        }
        return movedCount
    }

    // MARK: - 通道 B：清理后应用报错急救箱（专治 ENOENT 与属主权限异常）

    func repairFirstAid(
        batchId: String?,
        appId: String?,
        targetAppSupportDir: String? = nil,
        onLine: @escaping (String) -> Void
    ) -> CleanFirstAidResult {
        ioQueue.sync {
            let batches: [CleanTransactionBatch]
            if let bid = batchId, let single = loadBatchUnlocked(batchId: bid) {
                batches = [single]
            } else {
                batches = loadAllBatchesUnlocked()
            }

            var dirsToEnsure: [(path: String, perms: Int)] = []
            var seenDirs = Set<String>()
            var resolvedAppName = appId ?? "所选应用"
            var candidateRoots = Set<String>()

            for b in batches {
                for item in b.items {
                    if let fApp = appId, !fApp.isEmpty, item.appId?.lowercased() != fApp.lowercased() {
                        continue
                    }
                    if let name = item.appName, !name.isEmpty {
                        resolvedAppName = name
                    }
                    if !seenDirs.contains(item.parentDirectory) {
                        seenDirs.insert(item.parentDirectory)
                        dirsToEnsure.append((item.parentDirectory, item.parentPermissions))
                    }
                    if item.wasDirectory && !seenDirs.contains(item.originalPath) {
                        seenDirs.insert(item.originalPath)
                        dirsToEnsure.append((item.originalPath, item.posixPermissions))
                    }
                    if let appSupRoot = extractAppSupportRoot(from: item.originalPath) {
                        candidateRoots.insert(appSupRoot)
                    }
                }
            }

            if let explicitDir = targetAppSupportDir, !explicitDir.isEmpty {
                let std = URL(fileURLWithPath: explicitDir).standardizedFileURL.path
                if !seenDirs.contains(std) {
                    dirsToEnsure.append((std, 0o755))
                }
                if let root = extractAppSupportRoot(from: std) {
                    candidateRoots.insert(root)
                }
            }

            var recreated: [String] = []
            var permIssues: [String] = []
            var messages: [String] = []
            var fixCommands: [String] = []
            let myUid = getuid()
            let userName = NSUserName()

            // 1. 重建缺失目录骨架并恢复原始 POSIX 权限
            for (dirPath, perms) in dirsToEnsure.sorted(by: { $0.path.count < $1.path.count }) {
                if !fm.fileExists(atPath: dirPath) {
                    do {
                        try fm.createDirectory(atPath: dirPath, withIntermediateDirectories: true, attributes: [.posixPermissions: perms])
                        recreated.append(dirPath)
                        let msg = "✓ 已重建缺失目录骨架：\(dirPath)（权限 \(String(perms, radix: 8))）"
                        messages.append(msg)
                        onLine(msg)
                    } catch {
                        let msg = "✗ 重建目录失败 \(dirPath)：\(error.localizedDescription)"
                        permIssues.append(msg)
                        messages.append(msg)
                        onLine(msg)
                    }
                }
            }

            // 2. 属主与可写性巡检（例如检测 Clash Party Issue #848 中的 root:staff 异常）
            for root in candidateRoots.sorted() where fm.fileExists(atPath: root) {
                var st = stat()
                if lstat(root, &st) == 0 {
                    let wrongOwner = (st.st_uid != myUid)
                    let notWritable = !fm.isWritableFile(atPath: root)
                    if wrongOwner || notWritable {
                        let detail = wrongOwner
                            ? "目录属主异常（UID=\(st.st_uid)，当前用户 UID=\(myUid)）：\(root)"
                            : "当前用户对目录无写入权限：\(root)"
                        permIssues.append(detail)
                        messages.append("⚠ \(detail)")
                        onLine("⚠ \(detail)")
                        let quoted = "'" + root.replacingOccurrences(of: "'", with: "'\\''") + "'"
                        fixCommands.append("sudo chown -R \(userName):staff \(quoted) && chmod -R u+rwX \(quoted)")
                    }
                }
            }

            if recreated.isEmpty && permIssues.isEmpty {
                let okMsg = "✓ 目录骨架与属主权限巡检正常，请完全退出并重启 \(resolvedAppName) 即可生效"
                messages.append(okMsg)
                onLine(okMsg)
            }

            return CleanFirstAidResult(
                appName: resolvedAppName,
                recreatedDirs: recreated,
                permissionIssues: permIssues,
                suggestedFixCommand: fixCommands.joined(separator: " && "),
                messages: messages
            )
        }
    }

    private func extractAppSupportRoot(from path: String) -> String? {
        let prefix = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/Library/Application Support/"
        guard path.hasPrefix(prefix) else { return nil }
        let rel = String(path.dropFirst(prefix.count))
        guard let first = rel.split(separator: "/").first else { return nil }
        return prefix + String(first)
    }

    // MARK: - 隔离区彻底释放（物理回收 APFS 空间，保留 JSON 清单供目录急救与 CLI 审计）

    func purgeBatches(batchIds: [String], onLine: @escaping (String) -> Void) -> Int64 {
        ioQueue.sync {
            var reclaimed: Int64 = 0
            for bid in batchIds {
                guard var batch = loadBatchUnlocked(batchId: bid) else { continue }
                let batchDir = (quarantineRoot as NSString).appendingPathComponent(bid)
                if fm.fileExists(atPath: batchDir) {
                    let sz = Scanner.directorySize(batchDir)
                    do {
                        try fm.removeItem(atPath: batchDir)
                        reclaimed += sz
                        onLine("✓ 已彻底清空隔离区批次 \(bid)（释放约 \(ByteCountFormatter.string(fromByteCount: sz, countStyle: .file))）")
                    } catch {
                        onLine("✗ 清空隔离区批次 \(bid) 失败：\(error.localizedDescription)")
                        continue
                    }
                }
                for i in batch.items.indices where batch.items[i].status == "active" {
                    batch.items[i].status = "purged"
                }
                batch.status = "purged"
                saveBatchUnlocked(batch)
            }
            return reclaimed
        }
    }

    func purgeExpiredBatches(olderThanDays: Double = 7.0, onLine: @escaping (String) -> Void) -> Int64 {
        let now = Date().timeIntervalSince1970
        let cutoff = olderThanDays * 86400.0
        let expiredIds = listBatches()
            .filter { $0.storageMode == .quarantine && $0.status != "purged" && $0.status != "restored" && (now - $0.createdAt) >= cutoff }
            .map { $0.batchId }
        guard !expiredIds.isEmpty else { return 0 }
        return purgeBatches(batchIds: expiredIds, onLine: onLine)
    }

    // MARK: - 内部持久化辅助

    private func manifestPath(for batchId: String) -> String {
        (historyRoot as NSString).appendingPathComponent("\(batchId).json")
    }

    private func loadBatchUnlocked(batchId: String) -> CleanTransactionBatch? {
        let path = manifestPath(for: batchId)
        guard let data = fm.contents(atPath: path) else { return nil }
        return try? decoder.decode(CleanTransactionBatch.self, from: data)
    }

    private func saveBatchUnlocked(_ batch: CleanTransactionBatch) {
        let path = manifestPath(for: batch.batchId)
        if let data = try? encoder.encode(batch) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private func loadAllBatchesUnlocked() -> [CleanTransactionBatch] {
        guard let files = try? fm.contentsOfDirectory(atPath: historyRoot) else { return [] }
        var result: [CleanTransactionBatch] = []
        for f in files where f.hasSuffix(".json") {
            let full = (historyRoot as NSString).appendingPathComponent(f)
            if let data = fm.contents(atPath: full),
               let batch = try? decoder.decode(CleanTransactionBatch.self, from: data) {
                result.append(batch)
            }
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    private static func adminMove(from src: String?, to dst: String?, ensureDir: String?, chmodOctal: String?) -> Bool {
        var cmds: [String] = []
        if let ensureDir, !ensureDir.isEmpty {
            cmds.append("mkdir -p \(shellQuote(ensureDir))")
        }
        if let src, let dst {
            cmds.append("mv \(shellQuote(src)) \(shellQuote(dst))")
            if let chmodOctal, !chmodOctal.isEmpty {
                cmds.append("chmod \(chmodOctal) \(shellQuote(dst)) 2>/dev/null || true")
            }
        }
        guard !cmds.isEmpty else { return false }
        let script = cmds.joined(separator: " && ")
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", osa]
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}
