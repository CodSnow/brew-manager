import Foundation
import Darwin

/// Git 仓库对象库度量解析结果（git count-objects -v，所有 size* 单位已换算为字节）
struct GitObjectStats {
    var looseCount: Int = 0
    var looseBytes: Int64 = 0
    var inPackCount: Int = 0
    var packCount: Int = 0
    var packBytes: Int64 = 0
    var prunePackable: Int = 0
    var garbageCount: Int = 0
    var garbageBytes: Int64 = 0

    static func parse(countObjectsOutput: String) -> GitObjectStats {
        var s = GitObjectStats()
        for line in countObjectsOutput.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = Int64(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            switch key {
            case "count": s.looseCount = Int(val)
            case "size": s.looseBytes = val * 1024               // git 输出为 KiB
            case "in-pack": s.inPackCount = Int(val)
            case "packs": s.packCount = Int(val)
            case "size-pack": s.packBytes = val * 1024           // git 输出为 KiB
            case "prune-packable": s.prunePackable = Int(val)
            case "garbage": s.garbageCount = Int(val)
            case "size-garbage": s.garbageBytes = val * 1024     // git 输出为 KiB
            default: break
            }
        }
        return s
    }
}

/// 全新设计的 Git 仓库安全缓存清理插件（特化插件，走官方维护命令 + 多重锁与 LFS 远程校验）
final class GitRepositoryCleanPlugin: CleanDiscoveryPlugin {

    let id = "plugin.git.repositories"
    let displayName = "Git 仓库对象与 LFS 缓存优化"
    let priority = 850
    let category = "system"

    private let fm = FileManager.default
    private let runner = ProcessRunner.shared
    private let search = UnifiedFastSearchEngine.shared

    /// 默认扫描的常见代码工作区（支持前端传入自定义 workspaceRoots，严格排除 CloudStorage / iCloud）
    static func defaultWorkspaceRoots(home: String) -> [String] {
        [
            "\(home)/Documents/GitHub",
            "\(home)/Documents/gitlab",
            "\(home)/Projects",
            "\(home)/Developer",
            "\(home)/Code",
            "\(home)/workspace",
            "\(home)/work",
            "\(home)/src"
        ].filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// 检测真实可用的 git 可执行文件（避免在未装 Xcode CLT 的机器上调用 /usr/bin/git 弹出系统安装提示框）
    static func findUsableGitBinary() -> String? {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git"] {
            if fm.isExecutableFile(atPath: path) { return path }
        }
        // 仅当 xcode-select -p 指向真实存在的开发者目录时，才使用 /usr/bin/git shim
        if let res = try? ProcessRunner.shared.runTool("/usr/bin/xcode-select", ["-p"], timeout: 2),
           res.succeeded {
            let devDir = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !devDir.isEmpty && fm.fileExists(atPath: devDir) && fm.isExecutableFile(atPath: "/usr/bin/git") {
                return "/usr/bin/git"
            }
        }
        return nil
    }

    func discover(context: ScanExecutionContext) -> [DiscoveredCleanTarget] {
        guard let gitBin = Self.findUsableGitBinary() else { return [] }
        let roots = context.workspaceRoots.isEmpty
            ? Self.defaultWorkspaceRoots(home: context.homeReal)
            : context.workspaceRoots

        // 1. 使用剪枝版 getattrlistbulk 同趟单遍查找主 Git 仓库（.git）与第三方索引目录（.gitnexus）
        var repoPaths = Set<String>()
        var gitnexusDirs = Set<String>()
        for root in roots {
            guard !context.token.isCancelled else { break }
            let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            // 严禁扫描位于 CloudStorage / iCloud 同步目录内的 Git 仓库，防 SF_DATALESS 灾难
            if isCloudSyncedPath(realRoot, homeReal: context.homeReal) { continue }

            let found = search.findDirectories(
                under: realRoot,
                policy: .gitWorkspaceDefault,
                token: context.token,
                matchDirPredicate: { _, dirName, _ in dirName == ".git" || dirName == ".gitnexus" }
            )
            for item in found {
                let realDir = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path
                if isCloudSyncedPath(realDir, homeReal: context.homeReal) { continue }
                if item.name == ".git" {
                    let repoPath = (realDir as NSString).deletingLastPathComponent
                    repoPaths.insert(repoPath)
                } else if item.name == ".gitnexus" {
                    gitnexusDirs.insert(realDir)
                }
            }
        }

        guard !repoPaths.isEmpty || !gitnexusDirs.isEmpty else { return [] }

        // 2. 通过全局共享 5 并发工作池并行体检每个仓库及 .gitnexus 目录
        let lock = NSLock()
        var targets: [DiscoveredCleanTarget] = []
        var tasks: [() -> Void] = repoPaths.sorted().map { repoPath in
            return { [weak self] in
                guard let self, !context.token.isCancelled else { return }
                let foundTargets = self.inspectSingleRepository(repoPath: repoPath, gitBin: gitBin, context: context)
                guard !foundTargets.isEmpty else { return }
                lock.lock()
                targets.append(contentsOf: foundTargets)
                lock.unlock()
            }
        }
        for nexusDir in gitnexusDirs.sorted() {
            tasks.append { [weak self] in
                guard let self, !context.token.isCancelled else { return }
                guard let t = self.inspectGitnexusDirectory(nexusDir, context: context) else { return }
                lock.lock()
                targets.append(t)
                lock.unlock()
            }
        }
        SharedScanPool.shared.runAll(tasks, token: context.token)
        return targets
    }

    private func inspectGitnexusDirectory(
        _ nexusDir: String,
        context: ScanExecutionContext
    ) -> DiscoveredCleanTarget? {
        guard !CleanSafetyGuard.shared.isDangerousFileObject(nexusDir) else { return nil }
        let res = search.measureDirectory(at: nexusDir, token: context.token)
        guard res.totalAllocatedSize > 0 else { return nil }
        let repoPath = (nexusDir as NSString).deletingLastPathComponent
        let repoName = Self.displayRepoName(repoPath)
        let hasFD = context.runtime.hasOpenHandleFast(under: nexusDir)
        let item = CleanCategoryItem(
            id: "plugin:git:gitnexus:\(UInt(bitPattern: nexusDir.hashValue))",
            category: "system",
            name: "GitNexus 索引 · \(repoName)",
            detail: "仓库第三方代码图谱索引目录 (.gitnexus)，可安全移入同卷隔离区（支持一键撤销）",
            path: nexusDir,
            size: res.totalAllocatedSize,
            safety: "review",
            tier: 1,
            defaultChecked: false,
            cleanKind: "plugin-custom-exec",
            extraFormulae: [],
            subType: "git-gitnexus",
            recommended: false,
            modifiedAt: res.latestLeafModifiedAt,
            latestLeafModifiedAt: res.latestLeafModifiedAt,
            cooldownSeconds: 0,
            appId: "tool:gitnexus",
            appName: "GitNexus",
            displayGroup: "Git 仓库维护",
            isRunning: hasFD,
            hasOpenFileHandle: hasFD || res.containsSocketOrDataless || res.hitScanLimit,
            isMountedImage: false,
            canQuitAndClean: false,
            score: 0,
            skipReason: hasFD ? "正在写入 GitNexus 索引" : "按需隔离第三方索引目录"
        )
        return DiscoveredCleanTarget(
            pluginId: id,
            priority: priority,
            canonicalPath: nexusDir,
            item: item,
            metadata: ["repoPath": repoPath, "nexusDir": nexusDir, "op": "gitnexus"]
        )
    }

    // MARK: - 单仓库安全体检

    private func inspectSingleRepository(
        repoPath: String,
        gitBin: String,
        context: ScanExecutionContext
    ) -> [DiscoveredCleanTarget] {
        let gitDir = (repoPath as NSString).appendingPathComponent(".git")
        let repoName = Self.displayRepoName(repoPath)
        let activeReason = activeGitOperationReason(repoPath: repoPath, gitDir: gitDir, runtime: context.runtime)
        var results: [DiscoveredCleanTarget] = []

        // 体检 A：git count-objects -v（松散对象、碎片 pack、垃圾对象）
        if let res = try? runner.runTool(gitBin, ["-C", repoPath, "count-objects", "-v"], timeout: 8),
           res.succeeded {
            let stats = GitObjectStats.parse(countObjectsOutput: res.stdout)
            let estimatedReclaimable = stats.looseBytes + stats.garbageBytes
            let needsHousekeeping = estimatedReclaimable >= 20 * 1024 * 1024
                || stats.looseCount >= 2_000
                || stats.packCount >= 20
                || stats.garbageCount > 0

            if needsHousekeeping {
                let displayBytes = max(estimatedReclaimable, stats.packBytes / 10)
                let summaryDetail = "松散对象 \(stats.looseCount) 个（\(Self.fmtBytes(stats.looseBytes))），"
                    + "Pack \(stats.packCount) 个（\(Self.fmtBytes(stats.packBytes))）"
                    + (stats.garbageBytes > 0 ? "，残损垃圾 \(Self.fmtBytes(stats.garbageBytes))" : "")
                    + "；执行安全增量压缩（保留 2 周宽限期与完整 reflog，绝不动工作区文件）"

                let item = CleanCategoryItem(
                    id: "git:gc:\(repoPath)",
                    category: "system",
                    name: "Git 对象库整理 · \(repoName)",
                    detail: summaryDetail,
                    path: gitDir,
                    size: displayBytes,
                    safety: "review",
                    tier: 1,
                    defaultChecked: false,
                    cleanKind: "plugin-custom-exec",
                    extraFormulae: [],
                    subType: "git-maintenance",
                    recommended: false,
                    modifiedAt: nil,
                    latestLeafModifiedAt: nil,
                    cooldownSeconds: 0,
                    appId: "tool:git",
                    appName: "Git 仓库维护",
                    displayGroup: "Git 仓库对象与 LFS 缓存",
                    isRunning: activeReason != nil,
                    hasOpenFileHandle: context.runtime.hasOpenHandleFast(under: gitDir),
                    isMountedImage: false,
                    canQuitAndClean: false,
                    score: 0,
                    skipReason: activeReason ?? "按需整理对象库（不默认勾选）"
                )
                results.append(DiscoveredCleanTarget(
                    pluginId: id,
                    priority: priority,
                    canonicalPath: gitDir,
                    item: item,
                    metadata: ["repoPath": repoPath, "op": "maintenance"]
                ))
            }
        }

        // 体检 B：Git LFS 本地陈旧对象（严格核验非共享 storage + 非 file:// 远程）
        let lfsObjectsDir = (gitDir as NSString).appendingPathComponent("lfs/objects")
        if fm.fileExists(atPath: lfsObjectsDir) {
            let lfsScan = search.measureDirectory(at: lfsObjectsDir, token: context.token, collectTopLevelChildren: false)
            if !lfsScan.wasCancelled && lfsScan.totalAllocatedSize >= 20 * 1024 * 1024 {
                let safetyCheck = evaluateGitLFSSafety(repoPath: repoPath, gitBin: gitBin)
                if safetyCheck.canPrune, let dry = try? runner.runTool(gitBin, ["-C", repoPath, "lfs", "prune", "--dry-run"], timeout: 10),
                   dry.succeeded,
                   let prunableCount = Self.parseLfsDryRunPrunableCount(dry.stdout),
                   prunableCount > 0 {
                    let item = CleanCategoryItem(
                        id: "git:lfs:\(repoPath)",
                        category: "system",
                        name: "Git LFS 过期本地缓存 · \(repoName)",
                        detail: "⚠ 预计清理 \(prunableCount) 个已推送旧版 LFS 对象（强制 --verify-remote 校验远端，注意 LFS prune 不受 reflog 保护）",
                        path: lfsObjectsDir,
                        size: lfsScan.totalAllocatedSize,
                        safety: "caution",
                        tier: 2,
                        defaultChecked: false,
                        cleanKind: "plugin-custom-exec",
                        extraFormulae: [],
                        subType: "git-lfs-prune",
                        recommended: false,
                        modifiedAt: nil,
                        latestLeafModifiedAt: lfsScan.latestLeafModifiedAt,
                        cooldownSeconds: 0,
                        appId: "tool:git-lfs",
                        appName: "Git LFS",
                        displayGroup: "Git 仓库对象与 LFS 缓存",
                        isRunning: activeReason != nil,
                        hasOpenFileHandle: context.runtime.hasOpenHandleFast(under: lfsObjectsDir),
                        isMountedImage: false,
                        canQuitAndClean: false,
                        score: 0,
                        skipReason: activeReason ?? "需人工核对远端同步状态"
                    )
                    results.append(DiscoveredCleanTarget(
                        pluginId: id,
                        priority: priority,
                        canonicalPath: lfsObjectsDir,
                        item: item,
                        metadata: ["repoPath": repoPath, "op": "lfs-prune"]
                    ))
                }
            }
        }

        // 体检 C：失效 Worktree 元数据（git worktree prune --dry-run）
        let worktreesDir = (gitDir as NSString).appendingPathComponent("worktrees")
        if fm.fileExists(atPath: worktreesDir),
           let wtRes = try? runner.runTool(gitBin, ["-C", repoPath, "worktree", "prune", "--dry-run", "--expire=14.days.ago"], timeout: 5),
           wtRes.succeeded,
           !wtRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let wtScan = search.measureDirectory(at: worktreesDir, token: context.token, collectTopLevelChildren: false)
            let item = CleanCategoryItem(
                id: "git:worktree:\(repoPath)",
                category: "system",
                name: "Git 失效 Worktree 记录 · \(repoName)",
                detail: "清理已删除工作树超过 14 天的残留元数据（git worktree prune --expire=14.days.ago）",
                path: worktreesDir,
                size: max(4096, wtScan.totalAllocatedSize),
                safety: "review",
                tier: 1,
                defaultChecked: false,
                cleanKind: "plugin-custom-exec",
                extraFormulae: [],
                subType: "git-worktree-prune",
                recommended: false,
                modifiedAt: nil,
                latestLeafModifiedAt: wtScan.latestLeafModifiedAt,
                cooldownSeconds: 0,
                appId: "tool:git",
                appName: "Git 仓库维护",
                displayGroup: "Git 仓库对象与 LFS 缓存",
                isRunning: activeReason != nil,
                hasOpenFileHandle: context.runtime.hasOpenHandleFast(under: worktreesDir),
                isMountedImage: false,
                canQuitAndClean: false,
                score: 0,
                skipReason: activeReason ?? "按需清理失效工作树记录"
            )
            results.append(DiscoveredCleanTarget(
                pluginId: id,
                priority: priority,
                canonicalPath: worktreesDir,
                item: item,
                metadata: ["repoPath": repoPath, "op": "worktree-prune"]
            ))
        }

        // 体检 D：检测超过 24 小时且无活跃 gc.pid 的陈旧 .git/gc.log（解除自动 GC 阻塞）
        let gcLogPath = (gitDir as NSString).appendingPathComponent("gc.log")
        let gcPidPath = (gitDir as NSString).appendingPathComponent("gc.pid")
        if fm.fileExists(atPath: gcLogPath),
           !fm.fileExists(atPath: gcPidPath),
           !CleanSafetyGuard.shared.isDangerousFileObject(gcLogPath),
           let attrs = try? fm.attributesOfItem(atPath: gcLogPath),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) > 24 * 3600 {
            let logSize = (attrs[.size] as? NSNumber)?.int64Value ?? 4096
            let item = CleanCategoryItem(
                id: "plugin:git:gclog:\(UInt(bitPattern: repoPath.hashValue))",
                category: "system",
                name: "Git 陈旧 gc.log · \(repoName)",
                detail: "超过 24 小时且无活跃 gc.pid 的 .git/gc.log，移入隔离区可解除 Git 自动 GC 阻塞",
                path: gcLogPath,
                size: max(logSize, 1),
                safety: "review",
                tier: 1,
                defaultChecked: false,
                cleanKind: "plugin-custom-exec",
                extraFormulae: [],
                subType: "git-gclog",
                recommended: false,
                modifiedAt: modDate.timeIntervalSince1970,
                latestLeafModifiedAt: modDate.timeIntervalSince1970,
                cooldownSeconds: 24 * 3600,
                appId: "tool:git",
                appName: "Git",
                displayGroup: "Git 仓库维护",
                isRunning: activeReason != nil,
                hasOpenFileHandle: context.runtime.hasOpenHandleFast(under: gcLogPath),
                isMountedImage: false,
                canQuitAndClean: false,
                score: 0,
                skipReason: activeReason ?? "按需移除陈旧 gc.log 解除 GC 阻塞"
            )
            results.append(DiscoveredCleanTarget(
                pluginId: id,
                priority: priority,
                canonicalPath: gcLogPath,
                item: item,
                metadata: ["repoPath": repoPath, "gcLogPath": gcLogPath, "op": "gc-log"]
            ))
        }

        return results
    }

    // MARK: - 执行期安全门禁与官方命令执行

    func executeCustomTarget(
        _ target: DiscoveredCleanTarget,
        batch: inout CleanTransactionBatch,
        liveRuntime: FastRuntimeActivitySnapshot,
        onLine: @escaping (String) -> Void
    ) -> Bool {
        guard let gitBin = Self.findUsableGitBinary(),
              let repoPath = target.metadata["repoPath"],
              let op = target.metadata["op"] else {
            onLine("✗ 未找到可用 git 可执行文件或参数缺失")
            return false
        }

        let gitDir = (repoPath as NSString).appendingPathComponent(".git")
        // 执行瞬间 TOCTOU 复检：确保无活跃 git 锁文件、无 rebase/merge 中途态、无活跃 FD
        if let busyReason = activeGitOperationReason(repoPath: repoPath, gitDir: gitDir, runtime: liveRuntime) {
            onLine("⚠ 已安全跳过 Git 仓库 \(repoPath)：\(busyReason)")
            return true
        }

        switch op {
        case "maintenance":
            let gcLog = (gitDir as NSString).appendingPathComponent("gc.log")
            if fm.fileExists(atPath: gcLog) {
                if let tx = try? CleanQuarantineManager.shared.stageEntry(
                    batchId: batch.batchId, originalPath: gcLog, itemId: target.item.id,
                    appId: "tool:git", appName: "Git", category: "system", size: 4096, storageMode: .quarantine
                ) {
                    batch.items.append(tx)
                }
            }

            let cmd = [
                "-C", repoPath, "maintenance", "run",
                "--task=loose-objects", "--task=incremental-repack", "--task=pack-refs"
            ]
            onLine("$ git " + cmd.joined(separator: " "))
            batch.cliCommands.append("git " + cmd.joined(separator: " "))
            if let res = try? runner.runTool(gitBin, cmd, timeout: 180), res.succeeded {
                onLine("✓ Git 安全增量对象整理完成：\(repoPath)")
                CleanScanCache.shared.invalidatePaths([gitDir])
                return true
            }
            let fallback = ["-C", repoPath, "gc", "--quiet"]
            onLine("$ git " + fallback.joined(separator: " "))
            batch.cliCommands.append("git " + fallback.joined(separator: " "))
            guard let res2 = try? runner.runTool(gitBin, fallback, timeout: 300), res2.succeeded else {
                onLine("✗ Git 对象库整理失败：\(repoPath)")
                return false
            }
            onLine("✓ Git 对象库安全整理完成（保留 2 周宽限期与完整 reflog）：\(repoPath)")
            CleanScanCache.shared.invalidatePaths([gitDir])
            return true

        case "lfs-prune":
            let check = evaluateGitLFSSafety(repoPath: repoPath, gitBin: gitBin)
            guard check.canPrune else {
                onLine("⚠ 安全拦截 Git LFS 清理（\(check.blockReason ?? "不满足远端校验条件")）：\(repoPath)")
                return true
            }
            let cmd = ["-C", repoPath, "lfs", "prune", "--verify-remote", "--when-unverified=halt"]
            onLine("$ git " + cmd.joined(separator: " "))
            batch.cliCommands.append("git " + cmd.joined(separator: " "))
            guard let res = try? runner.runTool(gitBin, cmd, timeout: 300), res.succeeded else {
                onLine("⚠ Git LFS 清理已中止（远端未确认或网络不可达，本地对象已全部安全保留）：\(repoPath)")
                return false
            }
            let msg = res.combined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !msg.isEmpty { onLine(msg) }
            onLine("✓ Git LFS 过期本地对象已安全清理：\(repoPath)")
            CleanScanCache.shared.invalidatePaths([(gitDir as NSString).appendingPathComponent("lfs/objects")])
            return true

        case "worktree-prune":
            let cmd = ["-C", repoPath, "worktree", "prune", "--expire=14.days.ago"]
            onLine("$ git " + cmd.joined(separator: " "))
            batch.cliCommands.append("git " + cmd.joined(separator: " "))
            guard let res = try? runner.runTool(gitBin, cmd, timeout: 30), res.succeeded else {
                onLine("✗ Git worktree prune 失败：\(repoPath)")
                return false
            }
            onLine("✓ 已清理失效 Worktree 元数据：\(repoPath)")
            CleanScanCache.shared.invalidatePaths([(gitDir as NSString).appendingPathComponent("worktrees")])
            return true

        case "gc-log":
            let gcLog = target.metadata["gcLogPath"] ?? (gitDir as NSString).appendingPathComponent("gc.log")
            guard fm.fileExists(atPath: gcLog) else { return true }
            do {
                let tx = try CleanQuarantineManager.shared.stageEntry(
                    batchId: batch.batchId,
                    originalPath: gcLog,
                    itemId: target.item.id,
                    appId: "tool:git",
                    appName: "Git",
                    category: "system",
                    size: target.item.size,
                    storageMode: .quarantine
                )
                batch.items.append(tx)
                onLine("✓ 已将陈旧 .git/gc.log 移入隔离区（可一键撤销）：\(repoPath)")
                CleanScanCache.shared.invalidatePaths([gitDir])
                return true
            } catch {
                onLine("✗ 隔离陈旧 gc.log 失败：\(error.localizedDescription)")
                return false
            }

        case "gitnexus":
            guard let nexusDir = target.metadata["nexusDir"], fm.fileExists(atPath: nexusDir) else { return true }
            guard !CleanSafetyGuard.shared.isDangerousFileObject(nexusDir) else {
                onLine("⚠ 安全拦截：.gitnexus 含危险文件对象 \(nexusDir)")
                return false
            }
            do {
                let tx = try CleanQuarantineManager.shared.stageEntry(
                    batchId: batch.batchId,
                    originalPath: nexusDir,
                    itemId: target.item.id,
                    appId: "tool:gitnexus",
                    appName: "GitNexus",
                    category: "system",
                    size: target.item.size,
                    storageMode: .quarantine
                )
                batch.items.append(tx)
                onLine("✓ 已将 .gitnexus 索引目录移入隔离区（可一键撤销）：\(nexusDir)")
                CleanScanCache.shared.invalidatePaths([nexusDir])
                return true
            } catch {
                onLine("✗ 隔离 .gitnexus 失败：\(error.localizedDescription)")
                return false
            }

        default:
            return false
        }
    }

    // MARK: - 仓库并发锁与 LFS 安全门禁检测

    /// 检测活跃 Git 锁文件、进行中的 merge/rebase/cherry-pick 状态以及活跃 FD
    func activeGitOperationReason(repoPath: String, gitDir: String, runtime: FastRuntimeActivitySnapshot) -> String? {
        let lockMarkers: [(rel: String, label: String)] = [
            ("index.lock", "存在活跃 index.lock"),
            ("HEAD.lock", "存在活跃 HEAD.lock"),
            ("shallow.lock", "存在活跃 shallow.lock"),
            ("packed-refs.lock", "存在活跃 packed-refs.lock"),
            ("gc.pid", "后台 git gc 正在运行"),
            ("MERGE_HEAD", "仓库处于 Merge 合并中途"),
            ("rebase-merge", "仓库处于 Rebase 变基中途"),
            ("rebase-apply", "仓库处于 Rebase/AM 中途"),
            ("CHERRY_PICK_HEAD", "仓库处于 Cherry-Pick 中途"),
            ("BISECT_LOG", "仓库处于 Bisect 二分调试中途")
        ]
        for m in lockMarkers {
            let full = (gitDir as NSString).appendingPathComponent(m.rel)
            if fm.fileExists(atPath: full) {
                return m.label
            }
        }
        if runtime.hasOpenHandleFast(under: gitDir) {
            return "进程正在读写 .git 目录句柄"
        }
        if runtime.runningExecPaths.contains(where: { $0.hasSuffix("/git") || $0.hasSuffix("/git-lfs") }) {
            let objDir = (gitDir as NSString).appendingPathComponent("objects")
            if let mtime = (try? URL(fileURLWithPath: objDir).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970,
               (Date().timeIntervalSince1970 - mtime) < 300 {
                return "Git 进程活跃且对象库近期有写入"
            }
        }
        return nil
    }

    /// Git LFS 专项安全核验
    func evaluateGitLFSSafety(repoPath: String, gitBin: String) -> (canPrune: Bool, blockReason: String?) {
        if let customStorage = try? runner.runTool(gitBin, ["-C", repoPath, "config", "--get", "lfs.storage"], timeout: 3),
           customStorage.succeeded,
           !customStorage.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (false, "检测到自定义 lfs.storage 共享存储目录，禁止执行 prune")
        }

        guard let remotesRes = try? runner.runTool(gitBin, ["-C", repoPath, "remote", "-v"], timeout: 4),
              remotesRes.succeeded else {
            return (false, "无法读取 Git 远程仓库配置")
        }

        let lines = remotesRes.stdout.split(separator: "\n").map(String.init)
        guard !lines.isEmpty else {
            return (false, "无远程仓库，无法确认远端备份")
        }

        var hasVerifiedNetworkRemote = false
        for line in lines {
            let comps = line.split(whereSeparator: { $0.isWhitespace })
            guard comps.count >= 2 else { continue }
            let url = String(comps[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = url.lowercased()
            if lower.hasPrefix("file://") || url.hasPrefix("/") || url.hasPrefix("./") || url.hasPrefix("../") {
                return (false, "远程仓库为本地 file:// 路径（规避 standalone adapter 假校验删档缺陷）")
            }
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("ssh://") || url.contains("@") {
                hasVerifiedNetworkRemote = true
            }
        }

        return hasVerifiedNetworkRemote
            ? (true, nil)
            : (false, "未检测到受支持的 HTTP(S)/SSH 远程仓库")
    }

    static func parseLfsDryRunPrunableCount(_ output: String) -> Int? {
        let pattern = #"([0-9]+)\s+files?\s+would\s+be\s+pruned"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = output as NSString
        guard let match = regex.firstMatch(in: output, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else { return nil }
        return Int(ns.substring(with: match.range(at: 1)))
    }

    private func isCloudSyncedPath(_ realPath: String, homeReal: String) -> Bool {
        let lower = realPath.lowercased()
        let homeLower = homeReal.lowercased()
        return lower.hasPrefix("\(homeLower)/library/cloudstorage/")
            || lower.hasPrefix("\(homeLower)/library/mobile documents/")
    }

    private static func displayRepoName(_ path: String) -> String {
        let comps = path.split(separator: "/").map(String.init)
        if comps.count >= 2 { return "\(comps[comps.count - 2])/\(comps[comps.count - 1])" }
        return comps.last ?? path
    }

    private static func fmtBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
