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

    // 5. 扫描吞吐与 FSEvents 缓存加速回归测试（1500 文件冷扫 < 1.0s，热缓存命中 < 5ms）
    do {
        let perfRoot = sandboxRoot.appendingPathComponent("perf-1500")
        let payload = Data(repeating: 0x5A, count: 1024)
        for d in 0..<30 {
            let sub = perfRoot.appendingPathComponent("dir-\(d)")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<50 {
                try payload.write(to: sub.appendingPathComponent("file-\(f).dat"))
            }
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let coldRes = FastAPFSScanner.shared.scanDirectory(at: perfRoot.path, collectTopLevelChildren: true)
        let coldElapsed = CFAbsoluteTimeGetCurrent() - t0
        check(coldRes.leafFileCount == 1500, "coldRes.leafFileCount must be 1500, got \(coldRes.leafFileCount)")
        check(coldRes.topLevelChildren.count == 30, "topLevelChildren.count must be 30")
        check(coldElapsed < 1.0, "1500 files getattrlistbulk cold scan must finish < 1.0s, took \(coldElapsed)s")

        CleanScanCache.shared.store(path: perfRoot.path, result: coldRes)
        let t1 = CFAbsoluteTimeGetCurrent()
        let warmBytes = FastAPFSScanner.shared.fastDirectorySize(at: perfRoot.path, useCache: true)
        let warmElapsed = CFAbsoluteTimeGetCurrent() - t1
        check(warmBytes == coldRes.totalAllocatedSize, "warm cache size must match cold size")
        check(warmElapsed < 0.01, "CleanScanCache hit must finish < 10ms, took \(warmElapsed)s")
        print(String(format: "✓ testFastAPFSScannerThroughputAndCacheSpeedup (cold=%.1fms, warm=%.3fms)", coldElapsed * 1000, warmElapsed * 1000))
    }

    // 6. 200 包依赖簇 O(M) 体积增量刷新性能回归测试（< 20ms）
    do {
        var pkgs: [PackageInfo] = []
        for i in 0..<200 {
            var p = PackageInfo.empty(id: "formula:pkg\(i)", name: "pkg\(i)", kind: "formula")
            p.requested = (i % 4 == 0)
            p.dependencies = (i + 1 < 200 && i % 4 == 0) ? ["pkg\(i + 1)", "pkg\(min(199, i + 2))"] : []
            p.size = Int64((i + 1) * 1024)
            pkgs.append(p)
        }
        let snap = ScanSnapshot(packages: pkgs, scannedAt: Date())
        let topology = DependencyClusterEngine.buildTopology(from: snap)
        let sizesByName = Dictionary(uniqueKeysWithValues: pkgs.map { ($0.name, $0.size) })

        let t0 = CFAbsoluteTimeGetCurrent()
        let clusters = DependencyClusterEngine.materializeClusters(topology: topology, sizesByName: sizesByName)
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        check(clusters.count == 50, "200 pkgs with 1/4 requested must produce 50 clusters")
        check(elapsed < 0.02, "O(M) materializeClusters for 200 pkgs must finish < 20ms, took \(elapsed)s")
        print(String(format: "✓ testDependencyClusterO_M_RefreshSpeed (elapsed=%.3fms)", elapsed * 1000))
    }

    // 7. 全域 FSEvents 监听根与图标内存缓存回归验证
    do {
        let roots = CleanScanCache.allModuleWatchRoots().map { $0.lowercased() }
        check(roots.contains(where: { $0.hasSuffix("/library/caches") }), "allModuleWatchRoots must include ~/Library/Caches")
        check(CleanCore.cachedAppIconIfPresent(forBundlePath: nil) == nil, "nil bundlePath must safely return nil")
        check(CleanCore.cachedAppIconIfPresent(forBundlePath: "/nonexistent/App.app") == nil, "nonexistent app must return nil cleanly")
        check(CleanCore.shared.resolveMissingIcons(appIds: []).isEmpty, "empty appIds must return empty map")
        let cancelTok = ScanCancellationToken(generation: 100)
        cancelTok.cancel()
        check(NpmCore.shared.gitnexusData(token: cancelTok).isEmpty, "gitnexusData must respect cancellation token")
        print("✓ testAllModuleWatchRootsAndIconCache")
    }
}

@main
struct UnifiedFastScannerTestsRunner {
    static func main() {
        do {
            try runUnifiedFastScannerTests()
            print("ALL 7 UNIFIED FAST SCANNER TESTS PASSED")
        } catch {
            fputs("Test runner error: \(error)\n", stderr)
            exit(1)
        }
    }
}
