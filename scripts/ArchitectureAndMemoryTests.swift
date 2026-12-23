import Foundation
import WebKit

private func assert(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("✗ ASSERT FAILED: \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct ArchitectureAndMemoryTests {
    static func main() {
        testBoundedScanCacheEvictionAndChildTruncation()
        testScanSnapshotPrebuiltIndexAndBatchApplySizes()
        testWeakScriptMessageHandlerBreaksRetainCycle()
        testProcessRunnerBoundedOutputAndFastExit()
        testMemoryCoreCoverageSelfProtectionAndPidReuseGuard()
        testFirewallAndGitCoreRedLines()
        print("ALL 6 ARCHITECTURE & MEMORY TESTS PASSED")
    }

    static func testBoundedScanCacheEvictionAndChildTruncation() {
        UnifiedScanCache.shared.invalidateAll()
        let manyChildren = (0..<250).map { i in
            TopLevelChildMetric(
                name: "child-\(i)",
                path: "/tmp/test-root/child-\(i)",
                isDir: true,
                allocatedSize: Int64(i * 1024),
                privateSize: Int64(i * 1024),
                topModifiedAt: nil,
                latestLeafModifiedAt: nil,
                isDangerousObject: false,
                datalessFileCount: 0,
                permissionDeniedCount: 0
            )
        }
        let res = FastScanResult(
            totalAllocatedSize: 123_456,
            totalPrivateSize: 123_456,
            sharedCloneBytes: 0,
            latestLeafModifiedAt: nil,
            leafFileCount: 250,
            datalessFileCount: 0,
            containsSocketOrDataless: false,
            permissionDeniedCount: 0,
            permissionDeniedPaths: [],
            hitScanLimit: false,
            wasCancelled: false,
            topLevelChildren: manyChildren
        )
        UnifiedScanCache.shared.store(path: "/tmp/test-root-trunc", result: res, mode: .cleanAudit)
        let hit = UnifiedScanCache.shared.lookup(path: "/tmp/test-root-trunc", requiredMode: .cleanAudit)
        assert(hit != nil, "cache should hit")
        assert(hit!.topLevelChildren.count == 200, "topLevelChildren should truncate to 200, got \(hit!.topLevelChildren.count)")
        assert(UnifiedScanCache.shared.lookup(path: "/tmp/test-root-trunc", requiredMode: .sizeOnly) != nil, ".cleanAudit should satisfy .sizeOnly")

        UnifiedScanCache.shared.evictMemory(aggressive: true)
        assert(UnifiedScanCache.shared.lookup(path: "/tmp/test-root-trunc", requiredMode: .sizeOnly) == nil, "aggressive evict should clear cache")
        print("✓ testBoundedScanCacheEvictionAndChildTruncation")
    }

    static func testScanSnapshotPrebuiltIndexAndBatchApplySizes() {
        let p1 = PackageInfo(
            id: "formula:wget", name: "wget", kind: "formula", version: "1.24", desc: "", homepage: "",
            size: 100, path: "/opt/homebrew/Cellar/wget", extraPaths: [], pkgutilIDs: [], sizeMethod: "fast",
            installedAt: nil, requested: true, outdated: false, pinned: false, dependencies: [], dependents: [],
            isLeaf: true, caveats: "", uninstallable: true, protectionReason: "", icon: nil, latestVersion: ""
        )
        let p2 = PackageInfo(
            id: "formula:jq", name: "jq", kind: "formula", version: "1.7", desc: "", homepage: "",
            size: 200, path: "/opt/homebrew/Cellar/jq", extraPaths: [], pkgutilIDs: [], sizeMethod: "fast",
            installedAt: nil, requested: true, outdated: false, pinned: false, dependencies: [], dependents: [],
            isLeaf: true, caveats: "", uninstallable: true, protectionReason: "", icon: nil, latestVersion: ""
        )
        var snap = ScanSnapshot(packages: [p1, p2], scannedAt: Date())
        assert(snap.byName["wget"]?.size == 100, "prebuilt index should have wget=100")
        snap.applySizes(["wget": 999, "jq": 888])
        assert(snap.byName["wget"]?.size == 999 && snap.byName["jq"]?.size == 888, "applySizes should update both in one rebuild")
        print("✓ testScanSnapshotPrebuiltIndexAndBatchApplySizes")
    }

    static func testWeakScriptMessageHandlerBreaksRetainCycle() {
        final class DummyHandler: NSObject, WKScriptMessageHandler {
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {}
        }
        weak var weakDummy: DummyHandler?
        let uc = WKUserContentController()
        do {
            let dummy = DummyHandler()
            weakDummy = dummy
            uc.add(WeakScriptMessageHandler(dummy), name: "brew")
        }
        assert(weakDummy == nil, "WeakScriptMessageHandler must not retain target even when WKUserContentController holds wrapper")
        uc.removeScriptMessageHandler(forName: "brew")
        print("✓ testWeakScriptMessageHandlerBreaksRetainCycle")
    }

    static func testProcessRunnerBoundedOutputAndFastExit() {
        let out = try? ProcessRunner.shared.runData("/bin/echo", ["hello-world"], timeout: 5, maxOutputBytes: 5)
        assert(out != nil && out!.succeeded, "echo should succeed")
        assert(out!.stdout.count <= 5, "stdout should be bounded to 5 bytes, got \(out!.stdout.count)")
        print("✓ testProcessRunnerBoundedOutputAndFastExit")
    }

    static func testMemoryCoreCoverageSelfProtectionAndPidReuseGuard() {
        let selfPid = getpid()
        let selfCheck = MemoryCore.shared.evaluateSafetyAndEligibility(pid: selfPid)
        assert(!selfCheck.allowed && selfCheck.level == "L3", "self PID must be L3 protected")

        let launchdCheck = MemoryCore.shared.evaluateSafetyAndEligibility(pid: 1)
        assert(!launchdCheck.allowed && launchdCheck.level == "L3", "PID 1 must be L3 protected")

        let fakeToken = ProcessIdentityToken(
            pid: selfPid,
            startTimeSec: 12345,
            startTimeUsec: 678,
            uid: getuid(),
            executablePath: "/nonexistent/fake"
        )
        let reuseRes = MemoryCore.shared.terminateTarget(pid: selfPid, mode: "graceful", expectedIdentity: fakeToken)
        assert(!reuseRes.ok, "mismatched identity or self PID must be rejected")

        let snap = MemoryCore.shared.captureSnapshot(mode: "all", topLimit: 120)
        assert(snap.processCount > 10, "MemoryCore should enumerate running processes, got \(snap.processCount)")
        assert(snap.totalBytes > 0 && snap.usedBytes > 0, "System memory summary must be positive")
        print("✓ testMemoryCoreCoverageSelfProtectionAndPidReuseGuard")
    }

    static func testFirewallAndGitCoreRedLines() {
        let home = NSHomeDirectory()
        assert(PathSafetyFirewall.isCloudSyncedPath("\(home)/Library/CloudStorage/OneDrive/repo"), "CloudStorage must be blocked")
        assert(PathSafetyFirewall.isCloudSyncedPath("\(home)/Library/Mobile Documents/com~apple~CloudDocs"), "iCloud Drive must be blocked")
        assert(!PathSafetyFirewall.validate("/System/Applications/Safari.app", scope: .appBundle), "/System/Applications must not pass appBundle scope")
        assert(!PathSafetyFirewall.validate("\(home)/Library/Application Support/.gitnexus", scope: .gitnexusData), "Library .gitnexus must be blocked")
        print("✓ testFirewallAndGitCoreRedLines")
    }
}
