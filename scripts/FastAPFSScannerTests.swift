import Foundation
import Darwin

// 第六章 6.11 扫描性能与只读安全专项回归测试套件（对应文档全部 6 个核心用例，可直接 swiftc 编译运行）
func runFastAPFSScannerTests() throws {
    let fm = FileManager.default
    let sandboxRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("BrewManagerFastScanTests-\(UUID().uuidString)")
    try fm.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandboxRoot) }

    func check(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("✗ ASSERTION FAILED: \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. 验证硬链接去重：2 个指向同一 inode 的 1MB 硬链接文件，物理占用只计 1 次
    do {
        let dir = sandboxRoot.appendingPathComponent("hardlinks")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let fileA = dir.appendingPathComponent("a.bin")
        let fileB = dir.appendingPathComponent("b.bin")
        try Data(repeating: 0xAB, count: 1024 * 1024).write(to: fileA)
        try fm.linkItem(at: fileA, to: fileB)

        let res = FastAPFSScanner.shared.scanDirectory(at: dir.path)
        check(res.leafFileCount == 2, "leafFileCount must be 2, got \(res.leafFileCount)")
        check(res.totalAllocatedSize >= 1024 * 1024, "totalAllocatedSize must be >= 1MB")
        check(res.totalAllocatedSize < 1500 * 1024, "硬链接共享物理块绝不能被双倍计量, got \(res.totalAllocatedSize)")
        print("✓ testHardlinkDeduplicationInGetattrlistbulk")
    }

    // 2. 验证 O_NOFOLLOW 与目录软链环路阻断：指向父目录的软链绝不陷入死循环
    do {
        let loopSandbox = sandboxRoot.appendingPathComponent("loop-test")
        let sub = loopSandbox.appendingPathComponent("loop-parent/child")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let normalFile = sub.appendingPathComponent("ok.txt")
        try Data(repeating: 0x55, count: 4096).write(to: normalFile)

        // 构造指向祖先目录的符号链接环
        let loopLink = sub.appendingPathComponent("back-to-root")
        try fm.createSymbolicLink(at: loopLink, withDestinationURL: loopSandbox)

        let start = Date()
        let res = FastAPFSScanner.shared.scanDirectory(at: loopSandbox.path)
        check(Date().timeIntervalSince(start) < 2.0, "软链环路必须立即阻断")
        check(res.containsSocketOrDataless, "遇到符号链接必须标记含危险对象")
        check(res.leafFileCount == 1, "leafFileCount must be 1, got \(res.leafFileCount)")
        print("✓ testSymlinkCycleAndO_NOFOLLOWProtection")
    }

    // 3. 验证单遍扫描同步聚合一级子项体积与最深叶 mtime（免二次遍历磁盘）
    do {
        let singlePassRoot = sandboxRoot.appendingPathComponent("single-pass")
        let deepDir = singlePassRoot.appendingPathComponent("folderA/sub1/sub2")
        try fm.createDirectory(at: deepDir, withIntermediateDirectories: true)
        let deepFile = deepDir.appendingPathComponent("data.bin")
        try Data(repeating: 0x01, count: 65536).write(to: deepFile)

        let res = FastAPFSScanner.shared.scanDirectory(at: singlePassRoot.path, collectTopLevelChildren: true)
        check(res.topLevelChildren.count == 1, "topLevelChildren.count must be 1, got \(res.topLevelChildren.count)")
        guard let child = res.topLevelChildren.first else {
            check(false, "missing topLevelChild")
            return
        }
        check(child.name == "folderA", "child.name must be folderA")
        check(child.isDir, "child.isDir must be true")
        check(child.allocatedSize >= 65536, "child.allocatedSize must be >= 65536")
        check(child.latestLeafModifiedAt != nil, "child.latestLeafModifiedAt must be non-nil")
        print("✓ testSinglePassTopLevelChildAggregation")
    }

    // 4. 验证扫描取消令牌：预置取消标志应立刻中止并返回 wasCancelled == true
    do {
        let token = ScanCancellationToken(generation: 99)
        token.cancel()
        let res = FastAPFSScanner.shared.scanDirectory(at: sandboxRoot.path, token: token)
        check(res.wasCancelled, "res.wasCancelled must be true")
        print("✓ testCancellationTokenAbortsImmediately")
    }

    // 5. 验证 O(1) 祖先路径句柄索引：精确命中父/祖目录，绝不误伤同前缀兄弟目录（如 /app 与 /app2）
    do {
        let home = "/users/tester"
        let openSet: Set<String> = [
            "/users/tester/library/application support/app/logs/core.log"
        ]
        let ancestors = FastRuntimeActivitySnapshot.buildAncestorIndex(from: openSet, stopAt: home)
        let snap = FastRuntimeActivitySnapshot(
            runningBundleIds: [],
            runningExecPaths: [],
            openVnodePaths: openSet,
            activeAncestorDirs: ancestors,
            mountedImagePaths: [],
            spotlightHealthy: true
        )

        check(snap.hasOpenHandleFast(under: "/users/tester/library/application support/app"), "must match parent app dir")
        check(snap.hasOpenHandleFast(under: "/users/tester/library/application support/app/logs"), "must match logs dir")
        check(snap.hasOpenHandleFast(under: "/users/tester/library/application support/app/logs/core.log"), "must match file itself")
        check(!snap.hasOpenHandleFast(under: "/users/tester/library/application support/app2"), "绝不能把 /app 误匹配到兄弟目录 /app2")
        print("✓ testO1AncestorOpenHandleIndexPrecision")
    }

    // 6. 验证增量缓存存储、命中与定向路径失效
    do {
        let dirA = sandboxRoot.appendingPathComponent("cacheA")
        let dirB = sandboxRoot.appendingPathComponent("cacheB")
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)

        let resA = FastAPFSScanner.shared.scanDirectory(at: dirA.path)
        let resB = FastAPFSScanner.shared.scanDirectory(at: dirB.path)

        CleanScanCache.shared.store(path: dirA.path, result: resA)
        CleanScanCache.shared.store(path: dirB.path, result: resB)
        check(CleanScanCache.shared.lookup(path: dirA.path) != nil, "cacheA must hit")
        check(CleanScanCache.shared.lookup(path: dirB.path) != nil, "cacheB must hit")

        // 仅模拟 cacheA 内子文件发生变动：应精准失效 cacheA，不影响 cacheB
        CleanScanCache.shared.invalidate(affectedPath: dirA.appendingPathComponent("sub/file.dat").path)
        check(CleanScanCache.shared.lookup(path: dirA.path) == nil, "cacheA must be invalidated")
        check(CleanScanCache.shared.lookup(path: dirB.path) != nil, "cacheB must remain cached")
        print("✓ testIncrementalScanCacheHitAndInvalidation")
    }
}

@main
struct FastAPFSScannerTestsRunner {
    static func main() {
        do {
            try runFastAPFSScannerTests()
            print("ALL FAST APFS SCANNER TESTS PASSED")
        } catch {
            fputs("Test runner error: \(error)\n", stderr)
            exit(1)
        }
    }
}
