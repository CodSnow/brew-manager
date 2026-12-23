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

            // 阶段 2：共享扫描池扫描每个仓库体积与 Git 状态，扫到即增量流式推送
            let gitBin = GitRepositoryCleanPlugin.findUsableGitBinary()
            let scanGroup = DispatchGroup()

            let lock = NSLock()
            var repos: [GitRepoInfo] = []
            var pendingBatch: [GitRepoInfo] = []
            var completedCount = 0
            var lastEmit = CFAbsoluteTimeGetCurrent()
            let total = repoPaths.count

            for repoPath in repoPaths {
                SharedScanPool.shared.enqueue({
                    guard !token.isCancelled else { return }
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
                }, group: scanGroup)
            }
            scanGroup.wait()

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

    private func measureGitDirSizesSinglePass(
        gitDir: String,
        force: Bool,
        token: ScanCancellationToken?
    ) -> (gitSize: Int64, packSize: Int64, lfsSize: Int64) {
        let scanRes: FastScanResult
        if force {
            scanRes = FastAPFSScanner.shared.scanDirectory(
                at: gitDir,
                token: token,
                maxEntries: 600_000,
                maxDepth: 24,
                collectTopLevelChildren: true,
                mode: .sizeOnly
            )
            if !scanRes.wasCancelled && !scanRes.hitScanLimit {
                UnifiedScanCache.shared.store(path: gitDir, result: scanRes, mode: .sizeOnly)
            }
        } else {
            scanRes = UnifiedScanCache.shared.getOrScan(
                at: gitDir,
                mode: .sizeOnly,
                collectTopLevelChildren: true,
                token: token
            )
        }
        var packSize: Int64 = 0
        var lfsSize: Int64 = 0
        for child in scanRes.topLevelChildren {
            if child.name == "objects" {
                packSize = child.allocatedSize
            } else if child.name == "lfs" {
                lfsSize = child.allocatedSize
            }
        }
        return (scanRes.totalAllocatedSize, packSize, lfsSize)
    }

    private func measureSingleRepo(
        repoPath: String,
        gitBin: String?,
        force: Bool,
        token: ScanCancellationToken?
    ) -> GitRepoInfo {
        let gitDir = (repoPath as NSString).appendingPathComponent(".git")
        let (gitSize, packSize, lfsSize) = measureGitDirSizesSinglePass(gitDir: gitDir, force: force, token: token)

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

    // MARK: - 安全瘦身（红线清零：仅允许 maintenance / lfs-prune --verify-remote / worktree-prune）

    private func activeGitOperationReason(gitDir: String) -> String? {
        let markers: [(rel: String, label: String)] = [
            ("index.lock", "存在活跃 index.lock"),
            ("HEAD.lock", "存在活跃 HEAD.lock"),
            ("shallow.lock", "存在活跃 shallow.lock"),
            ("packed-refs.lock", "存在活跃 packed-refs.lock"),
            ("gc.pid", "存在活跃 gc.pid"),
            ("MERGE_HEAD", "正在进行 git merge"),
            ("rebase-merge", "正在进行 git rebase"),
            ("rebase-apply", "正在进行 git rebase/am")
        ]
        for m in markers {
            let p = (gitDir as NSString).appendingPathComponent(m.rel)
            if fm.fileExists(atPath: p) {
                return m.label
            }
        }
        return nil
    }

    func cleanRepos(
        repoPaths: [String],
        timeRange: String,
        cleanMode: String,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int, Int64) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("⚠ 已有其他清理或包管理操作正在执行，请稍后再试")
            completion(1, 0)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            defer { ActionRunner.shared.releaseLock() }
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

            guard let gitBin = GitRepositoryCleanPlugin.findUsableGitBinary() else {
                onLine("✗ 未找到可用的 git 可执行文件")
                completion(1, 0)
                return
            }

            var totalFreed: Int64 = 0
            var failed = 0

            for repoPath in repoPaths {
                let stdRepo = PathSafetyFirewall.lexicalCleanPath(repoPath)
                let gitDir = (stdRepo as NSString).appendingPathComponent(".git")
                guard self.isAllowedSearchFolder(stdRepo),
                      !PathSafetyFirewall.isCloudSyncedPath(stdRepo),
                      self.fm.fileExists(atPath: gitDir) else {
                    onLine("⚠ 安全拦截：跳过受保护或云盘同步路径 \(stdRepo)")
                    failed += 1
                    continue
                }

                if let activeReason = self.activeGitOperationReason(gitDir: gitDir) {
                    onLine("⚠ 跳过 \(stdRepo)：\(activeReason)")
                    failed += 1
                    continue
                }

                let repoName = (stdRepo as NSString).lastPathComponent
                let beforeSize = UnifiedScanCache.shared.directorySize(at: gitDir, useCache: false)

                switch cleanMode {
                case "lfs-prune":
                    let lfsSafety = GitRepositoryCleanPlugin().evaluateGitLFSSafety(repoPath: stdRepo, gitBin: gitBin)
                    guard lfsSafety.canPrune else {
                        onLine("⚠ 安全拦截 Git LFS 清理（\(lfsSafety.blockReason ?? "不满足远端校验条件")）：\(repoName)")
                        failed += 1
                        continue
                    }
                    onLine("正在安全清理 \(repoName) 已推送远端的 LFS 缓存…")
                    let res = try? self.runner.runTool(gitBin, ["-C", stdRepo, "lfs", "prune", "--verify-remote", "--when-unverified=halt"], timeout: 120)
                    if res?.succeeded != true {
                        failed += 1
                        onLine("⚠ \(repoName) git lfs prune 失败：\(res?.combined ?? "未知错误")")
                    }
                case "worktree-prune":
                    onLine("正在清理 \(repoName) 超过 14 天的失效 worktree 引用…")
                    let res = try? self.runner.runTool(gitBin, ["-C", stdRepo, "worktree", "prune", "--expire=14.days.ago"], timeout: 30)
                    if res?.succeeded != true {
                        failed += 1
                        onLine("⚠ \(repoName) git worktree prune 失败：\(res?.combined ?? "未知错误")")
                    }
                default:
                    onLine("正在安全维护 \(repoName)（增量打包松散对象，保留 reflog 与历史提交）…")
                    let maint = try? self.runner.runTool(
                        gitBin,
                        ["-C", stdRepo, "maintenance", "run", "--task=loose-objects", "--task=incremental-repack", "--task=pack-refs"],
                        timeout: 120
                    )
                    if maint?.succeeded != true {
                        let gc = try? self.runner.runTool(gitBin, ["-C", stdRepo, "gc", "--quiet"], timeout: 120)
                        if gc?.succeeded != true {
                            failed += 1
                            onLine("⚠ \(repoName) git 维护失败：\(gc?.combined ?? maint?.combined ?? "未知错误")")
                        }
                    }
                }

                UnifiedScanCache.shared.invalidatePaths([gitDir])
                let afterSize = UnifiedScanCache.shared.directorySize(at: gitDir, useCache: false)
                let freed = max(Int64(0), beforeSize - afterSize)
                totalFreed += freed
                onLine("✓ \(repoName) 完成安全瘦身（释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))）")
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
}
