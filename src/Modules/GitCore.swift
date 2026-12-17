import Foundation
import Darwin

/// Git 项目 `.git` 缓存扫描与按时间范围安全瘦身核心
final class GitCore {

    static let shared = GitCore()

    private let fm = FileManager.default
    private let runner = ProcessRunner.shared
    private let customFoldersDefaultsKey = "BrewManager.gitCustomFolders"

    private final class ScanCoordinatorState {
        let lock = NSLock()
        var generation: UInt64 = 0
        var activeToken: ScanCancellationToken?
    }
    private let scanState = ScanCoordinatorState()

    private static let skipDirNames: Set<String> = [
        "node_modules", ".build", "DerivedData", "Pods", "venv", ".venv",
        "target", "dist", "build", ".Trash", "Library", ".cache", ".npm", ".cargo"
    ]

    private init() {}

    // MARK: - 搜索目录管理（默认代码目录 + 用户自定义目录）

    func defaultSearchFolders() -> [String] {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let candidates = [
            "\(home)/Documents/GitHub",
            "\(home)/Projects",
            "\(home)/Code",
            "\(home)/Workspace",
            "\(home)/Developer",
            "\(home)/src",
            "\(home)/work",
            "\(home)/git",
            "\(home)/repos"
        ]
        return candidates.filter { fm.fileExists(atPath: $0) }
    }

    func customSearchFolders() -> [String] {
        let saved = UserDefaults.standard.stringArray(forKey: customFoldersDefaultsKey) ?? []
        return saved.filter { isAllowedSearchFolder($0) && fm.fileExists(atPath: $0) }
    }

    @discardableResult
    func addCustomFolders(_ rawPaths: [String]) -> [String] {
        var current = customSearchFolders()
        var seen = Set(current.map { $0.lowercased() })
        for raw in rawPaths {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard isAllowedSearchFolder(std), fm.fileExists(atPath: std) else { continue }
            if seen.insert(std.lowercased()).inserted {
                current.append(std)
            }
        }
        UserDefaults.standard.set(current, forKey: customFoldersDefaultsKey)
        return current
    }

    @discardableResult
    func removeCustomFolder(_ rawPath: String) -> [String] {
        let std = URL(fileURLWithPath: rawPath).standardizedFileURL.path.lowercased()
        let next = customSearchFolders().filter { $0.lowercased() != std }
        UserDefaults.standard.set(next, forKey: customFoldersDefaultsKey)
        return next
    }

    func isAllowedSearchFolder(_ rawPath: String) -> Bool {
        let std = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let lower = std.lowercased()
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path.lowercased()
        if lower == "/" || lower == home || lower == "\(home)/library" || lower.hasPrefix("\(home)/library/") {
            return false
        }
        let blockedPrefixes = ["/system", "/library", "/applications", "/usr", "/bin", "/sbin", "/private"]
        if blockedPrefixes.contains(where: { lower == $0 || lower.hasPrefix($0 + "/") }) {
            return false
        }
        return lower.hasPrefix(home + "/") || lower.hasPrefix("/volumes/")
    }

    // MARK: - 5 并发流式扫描 `.git` 仓库（两阶段：骨架首屏 + 增量结果流式推送）

    func cancelCurrentScan() {
        scanState.lock.lock()
        scanState.generation &+= 1
        scanState.activeToken?.cancel()
        scanState.activeToken = nil
        scanState.lock.unlock()
    }

    func scanProgressive(
        force: Bool = false,
        onEvent: ((GitScanStreamEvent) -> Void)? = nil,
        completion: @escaping (GitScanOverview?, Bool) -> Void
    ) {
        let st = scanState
        st.lock.lock()
        st.activeToken?.cancel()
        st.generation &+= 1
        let gen = st.generation
        let token = ScanCancellationToken(generation: gen)
        st.activeToken = token
        st.lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completion(nil, true)
                return
            }
            let startedAt = Date()
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

            let defaults = self.defaultSearchFolders()
            let customs = self.customSearchFolders()
            var allRoots: [String] = []
            var seenRoots = Set<String>()
            for r in defaults + customs {
                let std = URL(fileURLWithPath: r).standardizedFileURL.path
                if seenRoots.insert(std.lowercased()).inserted {
                    allRoots.append(std)
                }
            }

            let repoPaths = self.discoverGitRepos(in: allRoots, maxDepth: 5, token: token)
            guard !token.isCancelled else {
                completion(nil, true)
                return
            }

            // 阶段 1：立即发送全部已发现仓库骨架，前端首屏秒级呈现
            let skeletons: [GitRepoInfo] = repoPaths.map { repoPath in
                GitRepoInfo(
                    id: repoPath,
                    name: (repoPath as NSString).lastPathComponent,
                    path: repoPath,
                    gitDirPath: (repoPath as NSString).appendingPathComponent(".git"),
                    gitSize: -1,
                    packSize: 0,
                    lfsSize: 0,
                    lastCommitAt: nil,
                    modifiedAt: nil,
                    hasUncommitted: false,
                    branch: ""
                )
            }
            onEvent?(GitScanStreamEvent(
                phase: "skeleton",
                generation: gen,
                done: 0,
                total: repoPaths.count,
                skeletonRepos: skeletons,
                partialRepos: nil,
                defaultFolders: defaults,
                customFolders: customs
            ))

            if repoPaths.isEmpty {
                let empty = GitScanOverview(
                    repos: [], totalGitSize: 0,
                    searchFolders: allRoots, defaultFolders: defaults, customFolders: customs,
                    scanDurationMs: Int(Date().timeIntervalSince(startedAt) * 1000)
                )
                completion(empty, false)
                return
            }

            // 阶段 2：5 并发工作池扫描每个仓库体积与 Git 状态，扫到即增量流式推送
            let gitBin = GitRepositoryCleanPlugin.findUsableGitBinary()
            let pool = OperationQueue()
            pool.name = "com.brewmanager.git.scanpool"
            pool.maxConcurrentOperationCount = 5
            pool.qualityOfService = .userInitiated

            let lock = NSLock()
            var repos: [GitRepoInfo] = []
            var pendingBatch: [GitRepoInfo] = []
            var completedCount = 0
            var lastEmit = CFAbsoluteTimeGetCurrent()
            let total = repoPaths.count

            for repoPath in repoPaths {
                pool.addOperation {
                    guard !token.isCancelled else { return }
                    FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                    let info = self.measureSingleRepo(repoPath: repoPath, gitBin: gitBin, force: force, token: token)
                    guard !token.isCancelled else { return }

                    var emitList: [GitRepoInfo]? = nil
                    var doneSnapshot = 0

                    lock.lock()
                    repos.append(info)
                    pendingBatch.append(info)
                    completedCount += 1
                    doneSnapshot = completedCount
                    let now = CFAbsoluteTimeGetCurrent()
                    if pendingBatch.count >= 2 || (now - lastEmit) >= 0.10 || doneSnapshot == total {
                        emitList = pendingBatch
                        pendingBatch.removeAll(keepingCapacity: true)
                        lastEmit = now
                    }
                    lock.unlock()

                    if let emitList, !emitList.isEmpty {
                        onEvent?(GitScanStreamEvent(
                            phase: "progress",
                            generation: gen,
                            done: doneSnapshot,
                            total: total,
                            skeletonRepos: nil,
                            partialRepos: emitList,
                            defaultFolders: nil,
                            customFolders: nil
                        ))
                    }
                }
            }
            pool.waitUntilAllOperationsAreFinished()

            st.lock.lock()
            let stillLatest = (st.generation == gen) && !token.isCancelled
            st.lock.unlock()
            guard stillLatest else {
                completion(nil, true)
                return
            }

            repos.sort { $0.gitSize > $1.gitSize }
            let totalBytes = repos.reduce(Int64(0)) { $0 + max(0, $1.gitSize) }
            let overview = GitScanOverview(
                repos: repos,
                totalGitSize: totalBytes,
                searchFolders: allRoots,
                defaultFolders: defaults,
                customFolders: customs,
                scanDurationMs: Int(Date().timeIntervalSince(startedAt) * 1000)
            )
            completion(overview, false)
        }
    }

    func scan(force: Bool = false, token: ScanCancellationToken? = nil) -> GitScanOverview {
        let sem = DispatchSemaphore(value: 0)
        var result: GitScanOverview?
        scanProgressive(force: force, onEvent: nil) { overview, _ in
            result = overview
            sem.signal()
        }
        sem.wait()
        return result ?? GitScanOverview(
            repos: [], totalGitSize: 0,
            searchFolders: [], defaultFolders: [], customFolders: [],
            scanDurationMs: 0
        )
    }

    private func measureSingleRepo(
        repoPath: String,
        gitBin: String?,
        force: Bool,
        token: ScanCancellationToken?
    ) -> GitRepoInfo {
        let gitDir = (repoPath as NSString).appendingPathComponent(".git")
        let gitSize = FastAPFSScanner.shared.fastDirectorySize(
            at: gitDir,
            token: token,
            useCache: !force,
            maxEntries: 600_000,
            maxDepth: 24
        )
        let objectsDir = (gitDir as NSString).appendingPathComponent("objects")
        let packSize = fm.fileExists(atPath: objectsDir)
            ? FastAPFSScanner.shared.fastDirectorySize(at: objectsDir, token: token, useCache: !force, maxEntries: 400_000, maxDepth: 12)
            : 0
        let lfsDir = (gitDir as NSString).appendingPathComponent("lfs/objects")
        let lfsSize = fm.fileExists(atPath: lfsDir)
            ? FastAPFSScanner.shared.fastDirectorySize(at: lfsDir, token: token, useCache: !force, maxEntries: 200_000, maxDepth: 12)
            : 0

        let modDate = (try? URL(fileURLWithPath: gitDir).resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970

        var lastCommitAt: Double? = nil
        var branch = ""
        var hasUncommitted = false
        if let gitBin, token?.isCancelled != true {
            if let logRes = try? runner.runTool(gitBin, ["-C", repoPath, "log", "-1", "--format=%ct"], timeout: 4),
               logRes.succeeded,
               let ts = Double(logRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
                lastCommitAt = ts
            }
            if let brRes = try? runner.runTool(gitBin, ["-C", repoPath, "rev-parse", "--abbrev-ref", "HEAD"], timeout: 4),
               brRes.succeeded {
                branch = brRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let stRes = try? runner.runTool(gitBin, ["-C", repoPath, "status", "--porcelain", "--untracked-files=no"], timeout: 4),
               stRes.succeeded {
                hasUncommitted = !stRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }

        return GitRepoInfo(
            id: repoPath,
            name: (repoPath as NSString).lastPathComponent,
            path: repoPath,
            gitDirPath: gitDir,
            gitSize: gitSize,
            packSize: packSize,
            lfsSize: lfsSize,
            lastCommitAt: lastCommitAt,
            modifiedAt: modDate,
            hasUncommitted: hasUncommitted,
            branch: branch
        )
    }

    // MARK: - 按时间范围清理 / 瘦身

    func cleanRepos(
        repoPaths: [String],
        timeRange: String,
        cleanMode: String,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int, Int64) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
            _ = self.findGitBinary()
            var totalFreed: Int64 = 0
            var failed = 0

            let expireArg: String
            let rangeLabel: String
            switch timeRange {
            case "7d":
                expireArg = "7.days.ago"
                rangeLabel = "7 天前"
            case "30d":
                expireArg = "30.days.ago"
                rangeLabel = "30 天前"
            case "90d":
                expireArg = "90.days.ago"
                rangeLabel = "90 天前"
            case "365d":
                expireArg = "365.days.ago"
                rangeLabel = "1 年前"
            default:
                expireArg = "now"
                rangeLabel = "全部过期缓存"
            }

            if cleanMode == "remove-git" {
                var batch = CleanQuarantineManager.shared.beginBatch(storageMode: .quarantine)
                for repoPath in repoPaths {
                    let stdRepo = URL(fileURLWithPath: repoPath).standardizedFileURL.path
                    guard self.isAllowedSearchFolder(stdRepo) else {
                        onLine("⚠ 安全拦截：跳过受保护路径 \(stdRepo)")
                        failed += 1
                        continue
                    }
                    let gitDir = (stdRepo as NSString).appendingPathComponent(".git")
                    guard self.fm.fileExists(atPath: gitDir) else { continue }
                    let beforeSize = FastAPFSScanner.shared.fastDirectorySize(at: gitDir, useCache: false)
                    do {
                        let tx = try CleanQuarantineManager.shared.stageEntry(
                            batchId: batch.batchId,
                            originalPath: gitDir,
                            itemId: "git:\(stdRepo)",
                            appId: "git",
                            appName: (stdRepo as NSString).lastPathComponent,
                            category: "git",
                            size: beforeSize,
                            storageMode: .quarantine
                        )
                        batch.items.append(tx)
                        totalFreed += beforeSize
                        CleanScanCache.shared.invalidatePaths([gitDir])
                        onLine("✓ 已将 \((stdRepo as NSString).lastPathComponent)/.git 移入隔离区（可一键还原）")
                    } catch {
                        failed += 1
                        onLine("✗ 移除失败 \(gitDir)：\(error.localizedDescription)")
                    }
                }
                if !batch.items.isEmpty {
                    batch.summary = "清理 Git 历史（\(batch.items.count) 个仓库）"
                    CleanQuarantineManager.shared.commitBatch(batch)
                    onLine("ℹ 批次号：\(batch.batchId) · 可在「恢复中心」一键还原 .git")
                }
                completion(failed == 0 ? 0 : 1, totalFreed)
                return
            }

            guard let gitBin = GitRepositoryCleanPlugin.findUsableGitBinary() else {
                onLine("✗ 未找到 git 可执行文件")
                completion(1, 0)
                return
            }

            for repoPath in repoPaths {
                let stdRepo = URL(fileURLWithPath: repoPath).standardizedFileURL.path
                let gitDir = (stdRepo as NSString).appendingPathComponent(".git")
                guard self.isAllowedSearchFolder(stdRepo), self.fm.fileExists(atPath: gitDir) else { continue }

                let repoName = (stdRepo as NSString).lastPathComponent
                let beforeSize = FastAPFSScanner.shared.fastDirectorySize(at: gitDir, useCache: false)
                onLine("正在瘦身 \(repoName)（清理范围：\(rangeLabel)）…")

                _ = try? self.runner.runTool(
                    gitBin,
                    ["-C", stdRepo, "reflog", "expire", "--expire=\(expireArg)", "--expire-unreachable=\(expireArg)", "--all"],
                    timeout: 30
                )
                let gcRes = try? self.runner.runTool(
                    gitBin,
                    ["-C", stdRepo, "gc", "--prune=\(expireArg)"],
                    timeout: 120
                )
                if gcRes?.succeeded != true {
                    failed += 1
                    onLine("⚠ \(repoName) git gc 执行异常：\(gcRes?.combined ?? "未知错误")")
                }

                // 若存在 .git/lfs/objects，按时间范围清理本地可重拉的 LFS 缓存文件
                let lfsObjects = (gitDir as NSString).appendingPathComponent("lfs/objects")
                if self.fm.fileExists(atPath: lfsObjects) {
                    self.pruneLfsObjects(at: lfsObjects, timeRange: timeRange, onLine: onLine, repoName: repoName)
                }

                CleanScanCache.shared.invalidatePaths([gitDir])
                let afterSize = FastAPFSScanner.shared.fastDirectorySize(at: gitDir, useCache: false)
                let freed = max(Int64(0), beforeSize - afterSize)
                totalFreed += freed
                onLine("✓ \(repoName) 完成瘦身（释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))）")
            }

            completion(failed == 0 ? 0 : 1, totalFreed)
        }
    }

    // MARK: - 内部辅助

    private func discoverGitRepos(in roots: [String], maxDepth: Int, token: ScanCancellationToken?) -> [String] {
        var found: [String] = []
        var seen = Set<String>()
        var policy = DirectoryPrunePolicy.gitWorkspaceDefault
        policy.maxDepth = maxDepth

        for root in roots {
            if token?.isCancelled == true { break }
            let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            let matches = UnifiedFastSearchEngine.shared.findDirectories(
                under: realRoot,
                policy: policy,
                token: token,
                matchDirPredicate: nil,
                matchParentByChildDirName: [".git"]
            )
            for m in matches {
                let key = m.path.lowercased()
                if seen.insert(key).inserted {
                    found.append(m.path)
                }
            }
        }
        return found
    }

    private func pruneLfsObjects(at lfsObjectsDir: String, timeRange: String, onLine: (String) -> Void, repoName: String) {
        let cutoffDays: Double?
        switch timeRange {
        case "7d": cutoffDays = 7
        case "30d": cutoffDays = 30
        case "90d": cutoffDays = 90
        case "365d": cutoffDays = 365
        default: cutoffDays = nil
        }
        let now = Date().timeIntervalSince1970
        guard let enumerator = fm.enumerator(atPath: lfsObjectsDir) else { return }
        var removed = 0
        for case let rel as String in enumerator {
            let full = (lfsObjectsDir as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            if let days = cutoffDays {
                let attrs = try? fm.attributesOfItem(atPath: full)
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? now
                if (now - mtime) < days * 86400 { continue }
            }
            if (try? fm.removeItem(atPath: full)) != nil {
                removed += 1
            }
        }
        if removed > 0 {
            onLine("  · \(repoName)：已清理 \(removed) 个本地 LFS 缓存对象")
        }
    }

    private func findGitBinary() -> String? {
        ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"].first { fm.isExecutableFile(atPath: $0) }
    }
}
