import Foundation
import Darwin

// 第六章 6.16 全模块扫描提速与依赖簇算法回归测试（对应文档全部 4 个核心用例，可直接 swiftc 编译运行）
func runUnifiedFastScannerTests() throws {
    let fm = FileManager.default
    let sandboxRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("BrewManagerUnifiedScanTests-\(UUID().uuidString)")
    try fm.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandboxRoot) }

    func check(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("✗ ASSERTION FAILED: \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. 验证 DependencyClusterEngine：菱形共享依赖、独占依赖、嵌套 requested 根节点的精确划分与 O(M) 体积增量刷新
    do {
        func makePkg(_ name: String, requested: Bool, deps: [String], size: Int64 = -1) -> PackageInfo {
            var p = PackageInfo.empty(id: "formula:\(name)", name: name, kind: "formula")
            p.requested = requested
            p.dependencies = deps
            p.size = size
            p.uninstallable = requested
            return p
        }

        let snap = ScanSnapshot(packages: [
            makePkg("rootA", requested: true, deps: ["depExclusiveA", "depShared", "rootSub"]),
            makePkg("rootB", requested: true, deps: ["depExclusiveB", "depShared"]),
            makePkg("rootSub", requested: true, deps: ["depUnderSub"]),
            makePkg("depExclusiveA", requested: false, deps: []),
            makePkg("depExclusiveB", requested: false, deps: []),
            makePkg("depShared", requested: false, deps: []),
            makePkg("depUnderSub", requested: false, deps: [])
        ], scannedAt: Date())

        let topology = DependencyClusterEngine.buildTopology(from: snap)
        let byRoot = Dictionary(uniqueKeysWithValues: topology.definitions.map { ($0.root, $0) })

        check(byRoot["rootA"]?.members == ["rootA", "depExclusiveA"], "rootA members mismatch")
        check(byRoot["rootA"]?.exclusiveCount == 1, "rootA exclusiveCount must be 1")
        check(byRoot["rootA"]?.sharedCount == 3, "rootA sharedCount must be 3")

        check(byRoot["rootB"]?.members == ["rootB", "depExclusiveB"], "rootB members mismatch")
        check(byRoot["rootB"]?.exclusiveCount == 1, "rootB exclusiveCount must be 1")
        check(byRoot["rootB"]?.sharedCount == 1, "rootB sharedCount must be 1")

        let clustersBatch1 = DependencyClusterEngine.materializeClusters(
            topology: topology,
            sizesByName: [
                "rootA": 100,
                "depExclusiveA": 250,
                "rootB": 500,
                "depExclusiveB": 100
            ]
        )
        check(clustersBatch1.first?.root == "rootB", "rootB must sort first")
        check(clustersBatch1.first?.size == 600, "rootB size must be 600")
        let clusterA = clustersBatch1.first { $0.root == "rootA" }
        check(clusterA?.size == 350, "rootA size must be 350")
        print("✓ testDependencyClusterExclusiveVsSharedAndInstantSizeRefresh")
    }

    // 2. 验证 .pkg 离散文件批量 lstat 去重器：硬链接只计 1 次，缺失文件与软链安全忽略
    do {
        let f1 = sandboxRoot.appendingPathComponent("bin1")
        let f2 = sandboxRoot.appendingPathComponent("bin2_hardlink")
        let link = sandboxRoot.appendingPathComponent("bin_symlink")
        let missing = sandboxRoot.appendingPathComponent("does_not_exist")

        try Data(repeating: 0xCC, count: 512 * 1024).write(to: f1)
        try fm.linkItem(at: f1, to: f2)
        try fm.createSymbolicLink(at: link, withDestinationURL: f1)

        let bytes = FastAPFSScanner.shared.measureFilesBatch([
            f1.path, f2.path, link.path, missing.path
        ])
        check(bytes >= 512 * 1024, "measureFilesBatch must be >= 512KB")
        check(bytes < 700 * 1024, "批量 lstat 必须对同一 inode 硬链接去重并跳过软链")
        print("✓ testMeasureFilesBatchHardlinkDedupAndResilience")
    }

    // 3. 验证 PipCore 单遍 site-packages 扫描：正确识别 Pillow -> PIL 异名包体积
    do {
        let siteDir = sandboxRoot.appendingPathComponent("site-packages")
        let pilDir = siteDir.appendingPathComponent("PIL")
        let distInfoDir = siteDir.appendingPathComponent("pillow-10.4.0.dist-info")
        try fm.createDirectory(at: pilDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: distInfoDir, withIntermediateDirectories: true)

        try Data(repeating: 0x11, count: 256 * 1024).write(to: pilDir.appendingPathComponent("Image.py"))
        try "PIL\n".write(to: distInfoDir.appendingPathComponent("top_level.txt"), atomically: true, encoding: .utf8)

        let sizeMap = PipCore.shared.buildSitePackagesSizeMap(at: siteDir.path)
        guard let pillowBytes = sizeMap["pillow"] else {
            check(false, "pillow must exist in sizeMap")
            return
        }
        check(pillowBytes >= 256 * 1024, "应通过 top_level.txt 精准关联 Pillow -> PIL 目录体积")
        print("✓ testPipSinglePassSitePackagesTopLevelMapping")
    }

    // 4. 验证批量扫描取消令牌：已取消状态立即终止并返回 0，绝不回写脏缓存
    do {
        let dir = sandboxRoot.appendingPathComponent("cancel-target")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 64 * 1024).write(to: dir.appendingPathComponent("payload.bin"))

        let token = ScanCancellationToken(generation: 7)
        token.cancel()
        let bytes = FastAPFSScanner.shared.fastDirectorySize(at: dir.path, token: token, useCache: true)
        check(bytes == 0, "cancelled fastDirectorySize must return 0")
        check(CleanScanCache.shared.lookup(path: dir.path) == nil, "被取消的不完整扫描绝不能污染 CleanScanCache")
        print("✓ testFastDirectorySizeRespectsCancellationAndSkipsCacheWrite")
    }
}

@main
struct UnifiedFastScannerTestsRunner {
    static func main() {
        do {
            try runUnifiedFastScannerTests()
            print("ALL 4 UNIFIED FAST SCANNER TESTS PASSED")
        } catch {
            fputs("Test runner error: \(error)\n", stderr)
            exit(1)
        }
    }
}
