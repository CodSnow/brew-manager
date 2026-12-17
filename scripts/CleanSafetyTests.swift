import Foundation
import Darwin

// 第六章 6.7 核心安全回归测试套件（对应文档全部 5 个核心用例，可直接 swift 运行）
func runCleanSafetyTests() throws {
    let fm = FileManager.default
    let sandboxRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("BrewManagerCleanTests-\(UUID().uuidString)")
    try fm.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandboxRoot) }

    func check(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("✗ ASSERTION FAILED: \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. 验证 F-02 & F-06：mihomo-party 既命中 Tier 3 代理黑名单，又能通过无序词元集与 party.mihomo.app 准确关联
    let guarder = CleanSafetyGuard.shared
    check(guarder.isHardBlacklistedName("mihomo-party"), "mihomo-party must hit Tier 3 blacklist")
    check(guarder.isHardBlacklistedName("CloudKit"), "CloudKit must hit Tier 3 blacklist")
    check(guarder.isHardBlacklistedName("GeoServices"), "GeoServices must hit Tier 3 blacklist")
    check(guarder.isHardBlacklistedName("AudioUnitCache"), "AudioUnitCache must hit Tier 3 blacklist")
    check(guarder.isHardBlacklistedName("BrewManager"), "BrewManager must hit Tier 3 blacklist")

    let sigBundle = CleanSafetyGuard.tokenSignature(CleanSafetyGuard.extractMeaningfulTokens("party.mihomo.app"))
    let sigFolder = CleanSafetyGuard.tokenSignature(CleanSafetyGuard.extractMeaningfulTokens("mihomo-party"))
    check(sigBundle != nil && sigBundle == sigFolder, "tokenSignature must match party.mihomo.app <-> mihomo-party")
    print("✓ testMihomoPartyHardBlacklistAndTokenIdentity")

    // 2. 验证 F-09：向 10 天前创建的目录内已有文件追加写入 1 字节，inspectDirectoryMetrics 必须刷新 latestLeafModifiedAt
    let logsDir = sandboxRoot.appendingPathComponent("logs")
    try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
    let logFile = logsDir.appendingPathComponent("core-2026-12-11.log")
    try "init\n".data(using: .utf8)!.write(to: logFile)
    let tenDaysAgo = Date().addingTimeInterval(-10 * 86400)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: logFile.path)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: logsDir.path)

    let fh = try FileHandle(forWritingTo: logFile)
    fh.seekToEndOfFile()
    fh.write("heartbeat\n".data(using: .utf8)!)
    try fh.close()

    let metrics = guarder.inspectDirectoryMetrics(at: logsDir.path)
    let leafMtime = metrics.latestLeafModifiedAt ?? 0
    check(Date().timeIntervalSince1970 - leafMtime < 10.0, "latestLeafModifiedAt must reflect appended leaf write")
    print("✓ testAPFSParentMtimeBypassEliminated")

    // 3. 验证 F-01 / F-04 / F-19：Tier 1 / Tier 2 与未通过冷却期的 Tier 0 绝不进入 recommended，且 defaultChecked 严格同步
    let now = Date().timeIntervalSince1970
    var items: [CleanCategoryItem] = [
        CleanCategoryItem(
            id: "t1:logs", category: "apps", name: "App logs", detail: "", path: "/tmp/a",
            size: 50 * 1024 * 1024, safety: "review", tier: 1, defaultChecked: true,
            cleanKind: "skeleton-leaf-clean", extraFormulae: [], subType: "",
            recommended: true, modifiedAt: now - 40 * 86400, latestLeafModifiedAt: now - 40 * 86400,
            cooldownSeconds: 14 * 86400, appId: "com.demo.app", appName: "Demo",
            displayGroup: nil, isRunning: false, hasOpenFileHandle: false, isMountedImage: false,
            canQuitAndClean: true, score: 0, skipReason: nil
        ),
        CleanCategoryItem(
            id: "dl:archive.zip", category: "downloads", name: "archive.zip", detail: "", path: "/tmp/archive.zip",
            size: 20 * 1024 * 1024, safety: "caution", tier: 2, defaultChecked: true,
            cleanKind: "trash-file", extraFormulae: [], subType: "archive",
            recommended: true, modifiedAt: now - 10 * 86400, latestLeafModifiedAt: now - 10 * 86400,
            cooldownSeconds: 0, appId: nil, appName: nil, displayGroup: nil,
            isRunning: false, hasOpenFileHandle: false, isMountedImage: false,
            canQuitAndClean: false, score: 0, skipReason: nil
        ),
        CleanCategoryItem(
            id: "t0:gpu", category: "apps", name: "App GPUCache", detail: "", path: "/tmp/gpu",
            size: 12 * 1024 * 1024, safety: "safe", tier: 0, defaultChecked: false,
            cleanKind: "skeleton-leaf-clean", extraFormulae: [], subType: "",
            recommended: false, modifiedAt: now - 5 * 86400, latestLeafModifiedAt: now - 5 * 86400,
            cooldownSeconds: 72 * 3600, appId: "com.demo.ok", appName: "DemoOK",
            displayGroup: nil, isRunning: false, hasOpenFileHandle: false, isMountedImage: false,
            canQuitAndClean: true, score: 0, skipReason: nil
        ),
        CleanCategoryItem(
            id: "t0:hot", category: "apps", name: "Hot Cache", detail: "", path: "/tmp/hot",
            size: 12 * 1024 * 1024, safety: "safe", tier: 0, defaultChecked: true,
            cleanKind: "skeleton-leaf-clean", extraFormulae: [], subType: "",
            recommended: true, modifiedAt: now - 10 * 86400, latestLeafModifiedAt: now - 7200,
            cooldownSeconds: 72 * 3600, appId: "com.demo.hot", appName: "DemoHot",
            displayGroup: nil, isRunning: false, hasOpenFileHandle: false, isMountedImage: false,
            canQuitAndClean: true, score: 0, skipReason: nil
        )
    ]
    CleanCore.shared.applyRecommendationEngine(to: &items)
    check(!items[0].recommended && !items[0].defaultChecked, "Tier 1 must not be recommended")
    check(!items[1].recommended && !items[1].defaultChecked, "Tier 2 must not be recommended")
    check(items[2].recommended && items[2].defaultChecked, "Tier 0 passing all gates must be recommended")
    check(!items[3].recommended && !items[3].defaultChecked, "Tier 0 within cooldown must not be recommended")
    print("✓ testRecommendationEngineFailClosed")

    // 4. 验证 F-12：软链接、指向 ~/Documents 的祖先软链逃逸与黑名单拦截
    let targetFile = sandboxRoot.appendingPathComponent("real.txt")
    try "secret".write(to: targetFile, atomically: true, encoding: .utf8)
    let symlinkFile = sandboxRoot.appendingPathComponent("link.txt")
    try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: targetFile)
    check(guarder.isDangerousFileObject(symlinkFile.path), "symlink must be flagged dangerous")
    check(!guarder.isDangerousFileObject(targetFile.path), "regular file must be safe")

    let home = NSHomeDirectory()
    check(!guarder.isSafeCleanPath("\(home)/Library/Caches/CloudKit/item"), "CloudKit blocked")
    check(!guarder.isSafeCleanPath("\(home)/Library/Logs/BrewManager/clean-audit.log"), "BrewManager logs blocked")
    check(!guarder.isSafeCleanPath("\(home)/Library/Application Support/mihomo-party/logs/core.log"), "mihomo-party blocked")
    check(!guarder.isSafeCleanPath("\(home)/Library/Application Support/BrewManager/Quarantine/b1"), "Quarantine blocked")
    print("✓ testSymlinkEscapeAndDangerousObjectDetection")

    // 5. 验证 F-14：同卷 APFS 隔离区免 FDA 一键撤销、安全冲突合并补缺与 ENOENT 急救目录骨架重建
    let mgr = CleanQuarantineManager.shared
    let appDir = sandboxRoot.appendingPathComponent("mock-app/logs")
    try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
    let oldLog = appDir.appendingPathComponent("old.log")
    try "old-data".write(to: oldLog, atomically: true, encoding: .utf8)

    var batch = mgr.beginBatch(storageMode: .quarantine)
    let tx = try mgr.stageEntry(
        batchId: batch.batchId,
        originalPath: oldLog.path,
        itemId: "test:old-log",
        appId: "com.mock.app",
        appName: "MockApp",
        category: "apps",
        size: 8,
        storageMode: .quarantine
    )
    batch.items.append(tx)
    mgr.commitBatch(batch)
    check(!fm.fileExists(atPath: oldLog.path) && fm.fileExists(atPath: tx.storedPath), "staged to quarantine")

    try fm.removeItem(at: appDir)
    let firstAid = mgr.repairFirstAid(batchId: batch.batchId, appId: "com.mock.app") { _ in }
    check(fm.fileExists(atPath: appDir.path) && firstAid.recreatedDirs.contains(appDir.path), "firstAid recreated skeleton")

    try "fresh-active-data".write(to: oldLog, atomically: true, encoding: .utf8)
    let restoreRes = mgr.restore(batchId: batch.batchId, conflictPolicy: .safeMerge) { _ in }
    check(restoreRes.failedCount == 0 && restoreRes.mergedCount == 1, "safeMerge succeeded")
    let currentText = try String(contentsOf: oldLog, encoding: .utf8)
    check(currentText == "fresh-active-data", "safeMerge preserved fresh active file")

    _ = mgr.purgeBatches(batchIds: [batch.batchId]) { _ in }
    try? fm.removeItem(atPath: "\(mgr.historyRoot)/\(batch.batchId).json")
    print("✓ testQuarantineRestoreSafeMergeAndFirstAidRepair")

    // 6. 验证 SQLite WAL 活跃探针：近期 -wal 必须被拦截，过期 -wal 不误报
    let walDir = sandboxRoot.appendingPathComponent("sqlite-wal-test")
    try fm.createDirectory(at: walDir, withIntermediateDirectories: true)
    let walFile = walDir.appendingPathComponent("Cookies.sqlite-wal")
    try Data([0x01, 0x02]).write(to: walFile)
    check(guarder.hasActiveSQLiteWAL(in: walDir.path, withinSeconds: 120), "fresh -wal must be detected as active")
    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: walFile.path)
    check(!guarder.hasActiveSQLiteWAL(in: walDir.path, withinSeconds: 120), "stale -wal should not block")
    print("✓ testSQLiteWALActiveBlocksClean")

    // 7. 验证 Downloads 语义分类映射与 Brew 核心基线保护名单
    check(CleanCore.classifyDownloadSubType(entry: "App.dmg", isDir: false).subType == "installer", ".dmg must map to installer")
    check(CleanCore.classifyDownloadSubType(entry: "bundle.tar.gz", isDir: false).subType == "archive", ".gz must map to archive")
    check(CleanCore.classifyDownloadSubType(entry: "MyFolder", isDir: true).subType == "folder", "dir must map to folder")
    check(ActionRunner.shared.isProtectedFromAutoremove("python@3.12"), "python@3.12 must be protected")
    check(ActionRunner.shared.isProtectedFromAutoremove("openssl@3"), "openssl@3 must be protected")
    check(ActionRunner.shared.isProtectedFromAutoremove("ca-certificates"), "ca-certificates must be protected")
    check(ActionRunner.shared.isProtectedFromAutoremove("node"), "node must be protected")
    print("✓ testDownloadSubTypeAndBrewProtection")

    // 8. 验证 .icloud 无数据云占位符保护：本地体积计为 0B 且标记 containsSocketOrDataless
    let icloudDir = sandboxRoot.appendingPathComponent("icloud-placeholder-test")
    try fm.createDirectory(at: icloudDir, withIntermediateDirectories: true)
    let placeholder = icloudDir.appendingPathComponent(".notes.txt.icloud")
    try Data(repeating: 0xEE, count: 4096).write(to: placeholder)
    let icloudRes = FastAPFSScanner.shared.scanDirectory(at: icloudDir.path)
    check(icloudRes.datalessFileCount == 1, "datalessFileCount must be 1")
    check(icloudRes.containsSocketOrDataless, "must flag containsSocketOrDataless for .icloud placeholder")
    check(icloudRes.totalAllocatedSize == 0, ".icloud placeholder must count as 0B")
    print("✓ testICloudDatalessPlaceholderProtection")

    // 9. 验证 JetBrains / PyCharm 路径防火墙：禁止整目录与 LocalHistory，仅放行白名单缓存子目录
    check(!guarder.isSafeCleanPath("\(home)/Library/Caches/JetBrains"), "JetBrains root must be blocked")
    check(!guarder.isSafeCleanPath("\(home)/Library/Caches/JetBrains/PyCharm2024.1"), "PyCharm2024.1 whole dir must be blocked")
    check(!guarder.isSafeCleanPath("\(home)/Library/Caches/JetBrains/PyCharm2024.1/LocalHistory"), "PyCharm LocalHistory must be blocked")
    check(guarder.isSafeCleanPath("\(home)/Library/Caches/JetBrains/PyCharm2024.1/caches"), "PyCharm caches subdir must be allowed")
    check(guarder.isSafeCleanPath("\(home)/Library/Caches/JetBrains/PyCharm2024.1/jcef_cache"), "PyCharm jcef_cache subdir must be allowed")
    print("✓ testJetBrainsPathFirewall")

    // 10. 验证 HOMEBREW_NO_AUTOREMOVE=1 注入与主线程调用 gracefullyQuitApps 不死锁
    check(BrewCore.shared.baseEnvironment()["HOMEBREW_NO_AUTOREMOVE"] == "1", "HOMEBREW_NO_AUTOREMOVE=1 must be injected")
    let quitEmpty = CleanCore.shared.gracefullyQuitApps(bundleIds: [], timeout: 0.1)
    check(quitEmpty.isEmpty, "gracefullyQuitApps with empty list must return cleanly on main thread")
    print("✓ testBrewNoAutoremoveEnvAndQuitMainThreadSafety")
}

@main
struct CleanSafetyTestRunner {
    static func main() throws {
        try runCleanSafetyTests()
        print("ALL 10 CLEAN SAFETY REGRESSION TESTS PASSED")
    }
}
