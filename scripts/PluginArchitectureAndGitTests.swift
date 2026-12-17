import Foundation
import Darwin

// 第六章 6.17 插件框架、剪枝搜索引擎与 Git 安全清理回归测试（对应文档全部 5 个核心用例）
func runPluginArchitectureAndGitTests() throws {
    let fm = FileManager.default
    let sandboxRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("BrewManagerPluginGitTests-\(UUID().uuidString)")
    try fm.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandboxRoot) }

    func check(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("✗ ASSERTION FAILED: \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. 验证 UnifiedFastSearchEngine.findDirectories：剪枝跳过 node_modules 与 .venv，并精准发现嵌套主 .git 仓库
    do {
        let realRepoGit = sandboxRoot.appendingPathComponent("workspace/project-a/.git")
        try fm.createDirectory(at: realRepoGit, withIntermediateDirectories: true)

        let ignoredRepoGit = sandboxRoot.appendingPathComponent("workspace/project-b/node_modules/pkg/.git")
        try fm.createDirectory(at: ignoredRepoGit, withIntermediateDirectories: true)

        let worktreeDir = sandboxRoot.appendingPathComponent("workspace/project-a-wt")
        try fm.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        try "gitdir: ../project-a/.git/worktrees/wt1\n".write(
            to: worktreeDir.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )

        let hits = UnifiedFastSearchEngine.shared.findDirectories(
            under: sandboxRoot.path,
            policy: .gitWorkspaceDefault,
            matchParentByChildDirName: [".git"]
        )

        let paths = Set(hits.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        let expected = URL(fileURLWithPath: sandboxRoot.appendingPathComponent("workspace/project-a").path).standardizedFileURL.path
        check(paths == [expected], "必须精准找到主 Git 仓库并剪枝 node_modules 与 linked worktree 文件, got \(paths)")
        print("✓ testPrunedBulkFindFindsGitReposAndSkipsNodeModules")
    }

    // 2. 验证 PathDeduplicationGuard：高优先级特化插件抢占路径后，拒绝低优先级公共插件重复收录同路径或父/子目录
    do {
        let guarder = PathDeduplicationGuard()
        let childPath = sandboxRoot.appendingPathComponent("App/Default/GPUCache").path
        let parentPath = sandboxRoot.appendingPathComponent("App/Default").path
        let deeperPath = sandboxRoot.appendingPathComponent("App/Default/GPUCache/sub").path
        let siblingPath = sandboxRoot.appendingPathComponent("App/Default/Code Cache").path

        check(guarder.tryClaim(childPath), "first claim must succeed")
        check(!guarder.tryClaim(childPath), "同路径禁止重复收录")
        check(!guarder.tryClaim(parentPath), "包裹已抢占子目录的父目录必须拒绝防双算")
        check(!guarder.tryClaim(deeperPath), "已抢占目录内的子目录必须拒绝防双算")
        check(guarder.tryClaim(siblingPath), "互不重叠的兄弟目录应正常放行")
        print("✓ testPathDeduplicationGuardArbitratesParentChildConflicts")
    }

    // 3. 验证 GitObjectStats 解析器严格按 KiB 换算字节
    do {
        let sample = """
        count: 3706
        size: 17164
        in-pack: 147149
        packs: 9
        size-pack: 46619
        prune-packable: 12
        garbage: 2
        size-garbage: 4200
        """
        let stats = GitObjectStats.parse(countObjectsOutput: sample)
        check(stats.looseCount == 3706, "looseCount mismatch")
        check(stats.looseBytes == 17164 * 1024, "looseBytes mismatch")
        check(stats.packCount == 9, "packCount mismatch")
        check(stats.packBytes == 46619 * 1024, "packBytes mismatch")
        check(stats.garbageCount == 2, "garbageCount mismatch")
        check(stats.garbageBytes == 4200 * 1024, "garbageBytes mismatch")
        print("✓ testGitCountObjectsParserConvertsKiBToBytes")
    }

    // 4. 验证 Git 并发锁拦截与 LFS file:// 远程禁清（回归 Git LFS Issue #6379）
    do {
        if let gitBin = GitRepositoryCleanPlugin.findUsableGitBinary() {
            let repo = sandboxRoot.appendingPathComponent("demo-repo")
            try fm.createDirectory(at: repo, withIntermediateDirectories: true)
            _ = try BrewCore.shared.runTool(gitBin, ["-C", repo.path, "init"], timeout: 5)
            _ = try BrewCore.shared.runTool(gitBin, ["-C", repo.path, "remote", "add", "origin", "file:///tmp/local-bare.git"], timeout: 5)

            let plugin = GitRepositoryCleanPlugin()
            let emptyRuntime = FastRuntimeActivitySnapshot(
                runningBundleIds: [], runningExecPaths: [], openVnodePaths: [],
                activeAncestorDirs: [], mountedImagePaths: [], spotlightHealthy: true
            )

            let lfsCheck = plugin.evaluateGitLFSSafety(repoPath: repo.path, gitBin: gitBin)
            check(!lfsCheck.canPrune, "本地 file:// 远程必须强制拦截 git lfs prune，防止假校验删档")

            let gitDir = repo.appendingPathComponent(".git").path
            check(plugin.activeGitOperationReason(repoPath: repo.path, gitDir: gitDir, runtime: emptyRuntime) == nil, "clean repo must not be locked")
            try Data().write(to: URL(fileURLWithPath: "\(gitDir)/index.lock"))
            check(plugin.activeGitOperationReason(repoPath: repo.path, gitDir: gitDir, runtime: emptyRuntime) != nil, "index.lock must block maintenance")
            print("✓ testGitActiveLockAndLFSFileRemoteSafetyGuards")
        } else {
            print("· skipped testGitActiveLockAndLFSFileRemoteSafetyGuards (git not found)")
        }
    }

    // 5. 验证 Telegram 深层防火墙：仅放行 postbox/media，严格封禁同级 postbox/db 与父容器
    do {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let base = "\(home)/Library/Group Containers/6N38VWS5BX.ru.keepcoder.Telegram"
        let guarder = CleanSafetyGuard.shared

        check(guarder.isSafeDeepSpecializedPath("\(base)/stable/account-123456/postbox/media", homeReal: home), "postbox/media must be allowed")
        check(guarder.isSafeDeepSpecializedPath("\(base)/stable/account-123456/postbox/media/photo.jpg", homeReal: home), "postbox/media child must be allowed")
        check(!guarder.isSafeDeepSpecializedPath("\(base)/stable/account-123456/postbox/db", homeReal: home), "严禁放行 Telegram 聊天数据库 postbox/db")
        check(!guarder.isSafeDeepSpecializedPath(base, homeReal: home), "严禁放行 Telegram Group Container 父目录")
        print("✓ testTelegramFirewallAllowsOnlyPostboxMediaAndBlocksDB")
    }

    // 6. 验证六重安全门禁责任链（6 个独立 SafetyGate）、WeChat 插件注册、>24h gc.log 与 .gitnexus 同趟发现
    do {
        check(SafetyGatePipeline.standard.gates.count == 6, "SafetyGatePipeline must have 6 gates")
        check(SafetyGatePipeline.standard.gates.first?.name == "FilesystemFlagGate", "First gate must be FilesystemFlagGate")
        check(CleanPluginRegistry.shared.plugin(byId: "plugin.app.wechat") != nil, "WeChatCleanPlugin must be registered")
        for pid in ["plugin.public.app_caches", "plugin.public.sandbox", "plugin.public.logs", "plugin.public.dev_downloads"] {
            check(CleanPluginRegistry.shared.plugin(byId: pid) != nil, "\(pid) must be registered")
        }
        let execNames = Set(CleanExecutorDispatcher.shared.executors.map { $0.name })
        check(execNames.contains("SkeletonQuarantineExecutor") && execNames.contains("GitMaintenanceExecutor") && execNames.contains("BrewCliExecutor"), "All 3 CleanExecutors must be registered")

        let repoRoot = sandboxRoot.appendingPathComponent("git-gclog-nexus")
        let gitSub = repoRoot.appendingPathComponent(".git")
        let nexusSub = repoRoot.appendingPathComponent(".gitnexus")
        try fm.createDirectory(at: gitSub, withIntermediateDirectories: true)
        try fm.createDirectory(at: nexusSub, withIntermediateDirectories: true)
        let gcLog = gitSub.appendingPathComponent("gc.log")
        try Data("gc blocked".utf8).write(to: gcLog)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-36 * 3600)], ofItemAtPath: gcLog.path)
        try Data(repeating: 0xAA, count: 4096).write(to: nexusSub.appendingPathComponent("graph.bin"))

        if GitRepositoryCleanPlugin.findUsableGitBinary() != nil {
            let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
            let fastRt = FastRuntimeActivitySnapshot(
                runningBundleIds: [], runningExecPaths: [], openVnodePaths: [],
                activeAncestorDirs: [], mountedImagePaths: [], spotlightHealthy: true
            )
            let ctx = ScanExecutionContext(
                homeReal: homeReal,
                userLibReal: "\(homeReal)/Library",
                installedApps: InstalledAppIndex(byBundleId: [:], byNormName: [:], byURLScheme: [:], byTokenSignature: [:], allBundleIds: []),
                runtime: fastRt,
                legacyRuntime: fastRt.toLegacySnapshot(),
                brewSnapshot: nil,
                includeDownloads: false,
                workspaceRoots: [sandboxRoot.path],
                token: ScanCancellationToken(generation: 99)
            )
            let targets = GitRepositoryCleanPlugin().discover(context: ctx)
            check(targets.contains(where: { $0.metadata["op"] == "gc-log" }), "must discover >24h .git/gc.log")
            check(targets.contains(where: { $0.metadata["op"] == "gitnexus" }), "must discover .gitnexus in same pass")
        }

        print("✓ testSixGatesWeChatPluginGitGcLogAndGitnexusDiscovery")
    }
}

@main
struct PluginArchitectureAndGitTestsRunner {
    static func main() {
        do {
            try runPluginArchitectureAndGitTests()
            print("ALL 6 PLUGIN ARCHITECTURE & GIT TESTS PASSED")
        } catch {
            fputs("Test runner error: \(error)\n", stderr)
            exit(1)
        }
    }
}
