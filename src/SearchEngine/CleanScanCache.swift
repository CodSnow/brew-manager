import Foundation
import CoreServices
import AppKit

typealias UnifiedScanCache = CleanScanCache

/// 基于 macOS 目录级 FSEvents 的定向失效扫描缓存（UnifiedScanCache：零 syscall 归一化 + L1 有界淘汰 + Single-Flight + L2 持久化断点续传）
final class CleanScanCache {

    static let shared = CleanScanCache()

    private struct CachedScan {
        let result: FastScanResult
        let mode: FastScanMode
        let costBytes: Int
        var lastAccessTick: UInt64
    }

    private struct PersistedEntry: Codable {
        let key: String
        let allocatedSize: Int64
        let privateSize: Int64
        let sharedCloneBytes: Int64
        let leafFileCount: Int
        let latestLeafModifiedAt: Double?
        let datalessFileCount: Int
        let containsSocketOrDataless: Bool
        let permissionDeniedCount: Int
    }

    private struct PersistedSnapshot: Codable {
        let schemaVersion: Int
        let volumeUUID: String
        let lastEventId: UInt64
        let entries: [PersistedEntry]
    }

    private let lock = NSLock()
    private var entries: [String: CachedScan] = [:]
    private var inFlight: [String: DispatchGroup] = [:]
    private var accessTick: UInt64 = 0
    private var currentCostBytes: Int = 0

    private let maxEntries: Int = 512
    private let maxCostBytes: Int = 8 * 1024 * 1024
    private let maxStoredChildrenPerDir: Int = 200

    private let prefixRewrites: [(from: String, to: String)]
    private let watchQueue = DispatchQueue(label: "com.brewmanager.clean.fsevents", qos: .utility)
    private var eventStream: FSEventStreamRef?
    private var lastSeenEventId: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private var currentVolumeUUID: String = ""

    private init() {
        var rewrites: [(String, String)] = []
        let candidates = ["/var", "/tmp", "/etc", NSHomeDirectory(), "/Applications", "/opt/homebrew", "/usr/local"]
        for c in candidates {
            let std = (c as NSString).standardizingPath
            let real = URL(fileURLWithPath: std).resolvingSymlinksInPath().path
            if std != real {
                rewrites.append((std.lowercased(), real.lowercased()))
            }
        }
        rewrites.sort { $0.0.count > $1.0.count }
        self.prefixRewrites = rewrites
    }

    deinit {
        stopWatching()
    }

    private static var persistentCacheURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base.appendingPathComponent("BrewManager/unified-scan-cache-v1.json")
    }

    /// 应用启动后开启目录级 FSEvents 监听（支持从 L2 磁盘缓存恢复并按 sinceWhen 增量回放）
    func startWatching() {
        startWatchingWithPersistentReplay()
    }

    func startWatchingWithPersistentReplay() {
        watchQueue.async { [weak self] in
            guard let self, self.eventStream == nil else { return }
            let candidateRoots = Self.allModuleWatchRoots()
            guard !candidateRoots.isEmpty else { return }

            let volUUID = self.readRootVolumeUUID()
            self.currentVolumeUUID = volUUID
            let sinceWhen = self.loadPersistedCacheIfValid(expectedVolumeUUID: volUUID)

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, eventFlags, eventIds in
                guard let clientInfo else { return }
                let cache = Unmanaged<CleanScanCache>.fromOpaque(clientInfo).takeUnretainedValue()
                guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
                var maxId: FSEventStreamEventId = 0
                for i in 0..<numEvents {
                    let flags = eventFlags[i]
                    let eid = eventIds[i]
                    if eid > maxId { maxId = eid }
                    let path = cache.normalizeKeyZeroSyscall(paths[i])
                    let mustRescanAll = (flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0
                        || (flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs)) != 0
                    cache.invalidate(affectedPath: path, broadSubtree: mustRescanAll)
                }
                if maxId > 0 {
                    cache.lock.lock()
                    if maxId > cache.lastSeenEventId { cache.lastSeenEventId = maxId }
                    cache.lock.unlock()
                }
            }

            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                candidateRoots as CFArray,
                sinceWhen,
                0.5,
                flags
            ) else { return }

            FSEventStreamSetDispatchQueue(stream, self.watchQueue)
            FSEventStreamStart(stream)
            self.eventStream = stream

            let curId = FSEventsGetCurrentEventId()
            self.lock.lock()
            if self.lastSeenEventId == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                self.lastSeenEventId = curId
            }
            self.lock.unlock()
        }
    }

    func flushToDiskAndStop() {
        savePersistedCache()
        stopWatching()
    }

    func stopWatching() {
        watchQueue.sync {
            if let stream = eventStream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                eventStream = nil
            }
        }
    }

    func evictMemory(aggressive: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if aggressive {
            entries.removeAll()
            currentCostBytes = 0
        } else {
            let targetCost = maxCostBytes / 2
            evictIfNeededLocked(targetEntries: maxEntries / 2, targetCostBytes: targetCost)
        }
    }

    func directorySize(at path: String, token: ScanCancellationToken? = nil, useCache: Bool = true) -> Int64 {
        if !useCache {
            return FastAPFSScanner.shared.scanDirectory(
                at: path, token: token, maxEntries: 1_500_000, maxDepth: 32, collectTopLevelChildren: false, mode: .sizeOnly
            ).totalAllocatedSize
        }
        return getOrScan(at: path, mode: .sizeOnly, collectTopLevelChildren: false, token: token).totalAllocatedSize
    }

    func getOrScan(
        at path: String,
        mode: FastScanMode = .cleanAudit,
        collectTopLevelChildren: Bool = true,
        token: ScanCancellationToken? = nil
    ) -> FastScanResult {
        if let hit = lookup(path: path, requiredMode: mode) {
            if !collectTopLevelChildren || !hit.topLevelChildren.isEmpty || hit.leafFileCount == 0 {
                return hit
            }
        }

        let key = normalizeKeyZeroSyscall(path) + (collectTopLevelChildren ? "#c" : "#s")
        lock.lock()
        if let existingGroup = inFlight[key] {
            lock.unlock()
            existingGroup.wait()
            if let hit = lookup(path: path, requiredMode: mode) {
                return hit
            }
        } else {
            let g = DispatchGroup()
            g.enter()
            inFlight[key] = g
            lock.unlock()
            defer {
                lock.lock()
                inFlight.removeValue(forKey: key)
                lock.unlock()
                g.leave()
            }
            let res = FastAPFSScanner.shared.scanDirectory(
                at: path,
                token: token,
                maxEntries: 1_500_000,
                maxDepth: 32,
                collectTopLevelChildren: collectTopLevelChildren,
                mode: mode
            )
            store(path: path, result: res, mode: mode)
            return res
        }

        return FastAPFSScanner.shared.scanDirectory(
            at: path,
            token: token,
            maxEntries: 1_500_000,
            maxDepth: 32,
            collectTopLevelChildren: collectTopLevelChildren,
            mode: mode
        )
    }

    func lookup(path: String, requiredMode: FastScanMode = .cleanAudit) -> FastScanResult? {
        let key = normalizeKeyZeroSyscall(path)
        lock.lock()
        defer { lock.unlock() }
        guard var hit = entries[key] else { return nil }
        if requiredMode == .cleanAudit && hit.mode == .sizeOnly {
            return nil
        }
        accessTick &+= 1
        hit.lastAccessTick = accessTick
        entries[key] = hit
        return hit.result
    }

    func store(path: String, result: FastScanResult, mode: FastScanMode = .cleanAudit) {
        // 被取消或触及上限的不完整结果不写入缓存
        guard !result.wasCancelled, !result.hitScanLimit else { return }
        let key = normalizeKeyZeroSyscall(path)

        var storedResult = result
        if storedResult.topLevelChildren.count > maxStoredChildrenPerDir {
            let truncated = Array(
                storedResult.topLevelChildren
                    .sorted { $0.allocatedSize > $1.allocatedSize }
                    .prefix(maxStoredChildrenPerDir)
            )
            storedResult = FastScanResult(
                totalAllocatedSize: storedResult.totalAllocatedSize,
                totalPrivateSize: storedResult.totalPrivateSize,
                sharedCloneBytes: storedResult.sharedCloneBytes,
                latestLeafModifiedAt: storedResult.latestLeafModifiedAt,
                leafFileCount: storedResult.leafFileCount,
                datalessFileCount: storedResult.datalessFileCount,
                containsSocketOrDataless: storedResult.containsSocketOrDataless,
                permissionDeniedCount: storedResult.permissionDeniedCount,
                permissionDeniedPaths: Array(storedResult.permissionDeniedPaths.prefix(10)),
                hitScanLimit: storedResult.hitScanLimit,
                wasCancelled: storedResult.wasCancelled,
                topLevelChildren: truncated
            )
        }

        let cost = 256 + storedResult.topLevelChildren.count * 128

        lock.lock()
        if let old = entries[key] {
            currentCostBytes = max(0, currentCostBytes - old.costBytes)
        }
        accessTick &+= 1
        entries[key] = CachedScan(result: storedResult, mode: mode, costBytes: cost, lastAccessTick: accessTick)
        currentCostBytes += cost
        evictIfNeededLocked(targetEntries: maxEntries, targetCostBytes: maxCostBytes)
        lock.unlock()
    }

    private func evictIfNeededLocked(targetEntries: Int, targetCostBytes: Int) {
        guard entries.count > targetEntries || currentCostBytes > targetCostBytes else { return }
        let sortedKeys = entries.sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }.map { $0.key }
        for k in sortedKeys {
            if entries.count <= targetEntries && currentCostBytes <= targetCostBytes { break }
            if let removed = entries.removeValue(forKey: k) {
                currentCostBytes = max(0, currentCostBytes - removed.costBytes)
            }
        }
    }

    func invalidate(affectedPath: String, broadSubtree: Bool = false) {
        let lowerEvent = normalizeKeyZeroSyscall(affectedPath)
        let eventPrefix = lowerEvent.hasSuffix("/") ? lowerEvent : lowerEvent + "/"
        lock.lock()
        defer { lock.unlock() }
        if broadSubtree && lowerEvent == normalizeKeyZeroSyscall(NSHomeDirectory()) {
            entries.removeAll()
            currentCostBytes = 0
            return
        }
        var kept: [String: CachedScan] = [:]
        var newCost = 0
        for (cachedKey, val) in entries {
            let cachedPrefix = cachedKey.hasSuffix("/") ? cachedKey : cachedKey + "/"
            let insideCached = (lowerEvent == cachedKey) || lowerEvent.hasPrefix(cachedPrefix)
            let ancestorChanged = cachedKey.hasPrefix(eventPrefix)
            if !(insideCached || ancestorChanged) {
                kept[cachedKey] = val
                newCost += val.costBytes
            }
        }
        entries = kept
        currentCostBytes = newCost
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        currentCostBytes = 0
        lock.unlock()
    }

    /// 零 syscall 路径归一化：通过启动预计算前缀映射取代每次 resolvingSymlinksInPath()
    func normalizeKeyZeroSyscall(_ path: String) -> String {
        var std = (path as NSString).standardizingPath.lowercased()
        if std.count > 1 && std.hasSuffix("/") {
            std.removeLast()
        }
        for rw in prefixRewrites {
            if std == rw.from {
                return rw.to
            }
            if std.hasPrefix(rw.from + "/") {
                return rw.to + String(std.dropFirst(rw.from.count))
            }
        }
        return std
    }

    private func readRootVolumeUUID() -> String {
        var st = stat()
        guard stat("/", &st) == 0 else { return "" }
        guard let cfUUID = FSEventsCopyUUIDForDevice(st.st_dev) else { return "" }
        let str = CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String? ?? ""
        return str
    }

    private func loadPersistedCacheIfValid(expectedVolumeUUID: String) -> FSEventStreamEventId {
        let url = Self.persistentCacheURL
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(PersistedSnapshot.self, from: data),
              snap.schemaVersion == 1,
              !expectedVolumeUUID.isEmpty,
              snap.volumeUUID == expectedVolumeUUID,
              snap.lastEventId > 0 else {
            return FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        }
        let curId = FSEventsGetCurrentEventId()
        guard snap.lastEventId <= curId else {
            return FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        }

        lock.lock()
        for e in snap.entries.prefix(maxEntries) {
            let res = FastScanResult(
                totalAllocatedSize: e.allocatedSize,
                totalPrivateSize: e.privateSize,
                sharedCloneBytes: e.sharedCloneBytes,
                latestLeafModifiedAt: e.latestLeafModifiedAt,
                leafFileCount: e.leafFileCount,
                datalessFileCount: e.datalessFileCount,
                containsSocketOrDataless: e.containsSocketOrDataless,
                permissionDeniedCount: e.permissionDeniedCount,
                permissionDeniedPaths: [],
                hitScanLimit: false,
                wasCancelled: false,
                topLevelChildren: []
            )
            accessTick &+= 1
            entries[e.key] = CachedScan(result: res, mode: .sizeOnly, costBytes: 256, lastAccessTick: accessTick)
            currentCostBytes += 256
        }
        lastSeenEventId = snap.lastEventId
        lock.unlock()
        return snap.lastEventId
    }

    private func savePersistedCache() {
        let url = Self.persistentCacheURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        lock.lock()
        let eid = lastSeenEventId
        let uuid = currentVolumeUUID
        let persisted = entries.prefix(maxEntries).map { (k, v) in
            PersistedEntry(
                key: k,
                allocatedSize: v.result.totalAllocatedSize,
                privateSize: v.result.totalPrivateSize,
                sharedCloneBytes: v.result.sharedCloneBytes,
                leafFileCount: v.result.leafFileCount,
                latestLeafModifiedAt: v.result.latestLeafModifiedAt,
                datalessFileCount: v.result.datalessFileCount,
                containsSocketOrDataless: v.result.containsSocketOrDataless,
                permissionDeniedCount: v.result.permissionDeniedCount
            )
        }
        lock.unlock()

        guard !uuid.isEmpty, eid > 0, eid != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) else { return }
        let snap = PersistedSnapshot(schemaVersion: 1, volumeUUID: uuid, lastEventId: eid, entries: persisted)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 返回覆盖全部功能模块（垃圾清理 + Brew Cellar/Caskroom + 桌面应用 + npm）的目录级监听根列表
    static func allModuleWatchRoots() -> [String] {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        var roots: [String] = [
            "\(home)/Library/Caches",
            "\(home)/Library/Application Support",
            "\(home)/Library/Logs",
            "\(home)/Library/Containers",
            "\(home)/Library/WebKit",
            "\(home)/Library/Saved Application State",
            "\(home)/Library/Developer/Xcode/DerivedData",
            "\(home)/Applications",
            "\(home)/.npm",
            "/Applications"
        ]
        if BrewCore.shared.isInstalled {
            roots.append(BrewCore.shared.cellar)
            roots.append(BrewCore.shared.caskroom)
            roots.append(BrewCore.shared.cacheDir)
        }
        var unique: [String] = []
        var seen = Set<String>()
        for r in roots where FileManager.default.fileExists(atPath: r) {
            let real = URL(fileURLWithPath: r).resolvingSymlinksInPath().path
            if seen.insert(real.lowercased()).inserted {
                unique.append(real)
            }
        }
        return unique
    }

    /// 供卸载/升级/清理完成回调主动调用，立即同步失效受影响路径的体积缓存
    func invalidatePaths(_ paths: [String]) {
        for p in paths where !p.isEmpty {
            invalidate(affectedPath: p, broadSubtree: false)
        }
    }
}

// MARK: - CleanSafetyGuard 性能优化扩展：O(1) 祖先句柄索引 + 2s TTL 快照 + 外部探测硬超时

/// 支持 O(1) 句柄查询的增强运行时快照
struct FastRuntimeActivitySnapshot {
    let runningBundleIds: Set<String>
    let runningExecPaths: Set<String>
    let openVnodePaths: Set<String>       // 已剪枝：仅含白名单清理根目录下的打开文件
    let activeAncestorDirs: Set<String>   // 所有打开文件的逐层祖先目录哈希集，实现 O(1) 前缀查询
    let mountedImagePaths: Set<String>
    let spotlightHealthy: Bool

    /// O(1) 判定某文件或目录树下是否存在活跃打开句柄（消除全表 hasPrefix 线性遍历）
    func hasOpenHandleFast(under path: String) -> Bool {
        let key = URL(fileURLWithPath: path).resolvingSymlinksInPath().path.lowercased()
        return activeAncestorDirs.contains(key) || openVnodePaths.contains(key)
    }

    /// 将单条打开文件路径拆解其全部祖先目录（向上止于 homeLower），供 O(1) 索引与单元测试调用
    static func buildAncestorIndex(from openPaths: Set<String>, stopAt homeLower: String) -> Set<String> {
        var ancestors = Set<String>()
        let appSupPrefix = homeLower + "/library/application support/"
        for p in openPaths {
            var cursor = (p as NSString).deletingLastPathComponent
            while !cursor.isEmpty && cursor != "/" && cursor.count >= homeLower.count {
                if !ancestors.insert(cursor).inserted {
                    break // 该祖先链已被其他路径填充过，提前剪枝
                }
                if cursor == homeLower { break }
                cursor = (cursor as NSString).deletingLastPathComponent
            }
            // 同应用内任一文件打开，同步标记其 Application Support/<App> 根活跃
            if p.hasPrefix(appSupPrefix) {
                let rel = String(p.dropFirst(appSupPrefix.count))
                if let appDir = rel.split(separator: "/").first {
                    ancestors.insert(appSupPrefix + String(appDir))
                }
            }
        }
        return ancestors
    }

    func toLegacySnapshot() -> RuntimeActivitySnapshot {
        RuntimeActivitySnapshot(
            runningBundleIds: runningBundleIds,
            runningExecPaths: runningExecPaths,
            openVnodePaths: openVnodePaths,
            openDirRoots: activeAncestorDirs,
            mountedImagePaths: mountedImagePaths,
            spotlightHealthy: spotlightHealthy
        )
    }
}

private final class RuntimeSnapshotCacheStore {
    static let shared = RuntimeSnapshotCacheStore()
    let lock = NSLock()
    var snapshot: FastRuntimeActivitySnapshot?
    var capturedAt: Double = 0
}

extension CleanSafetyGuard {

    /// 采集剪枝后的 O(1) 运行时快照：
    /// - 展开 listChildren 时可传 forceRefresh: false 复用 2 秒内快照；
    /// - 清理执行前 TOCTOU 复检必须传 forceRefresh: true！
    func captureFastRuntimeSnapshot(
        includeMountedImages: Bool,
        checkSpotlight: Bool,
        forceRefresh: Bool
    ) -> FastRuntimeActivitySnapshot {
        let ttl: TimeInterval = 2.0
        let now = Date().timeIntervalSince1970
        if !forceRefresh {
            RuntimeSnapshotCacheStore.shared.lock.lock()
            let cached = RuntimeSnapshotCacheStore.shared.snapshot
            let ts = RuntimeSnapshotCacheStore.shared.capturedAt
            RuntimeSnapshotCacheStore.shared.lock.unlock()
            if let cached, (now - ts) < ttl {
                return cached
            }
        }

        // 并发跑 libproc、hdiutil（3s 硬超时）与 Spotlight 探针（3s 硬超时），互相不阻塞
        let group = DispatchGroup()
        var execPaths = Set<String>()
        var prunedOpenPaths = Set<String>()
        var ancestors = Set<String>()
        var mounted = Set<String>()
        var spotlightOk = true
        var runningBundles = Set<String>()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let work: () -> Set<String> = {
                Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() }.filter { !$0.isEmpty })
            }
            runningBundles = Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let (execs, opens, anc) = self.capturePrunedLibprocSnapshot()
            execPaths = execs
            prunedOpenPaths = opens
            ancestors = anc
            group.leave()
        }

        if includeMountedImages {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                mounted = self.collectMountedDiskImagePathsBounded(timeout: 3.0)
                group.leave()
            }
        }

        if checkSpotlight {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                spotlightOk = self.isSpotlightHealthyBounded(timeout: 3.0)
                group.leave()
            }
        }

        group.wait()

        let snap = FastRuntimeActivitySnapshot(
            runningBundleIds: runningBundles,
            runningExecPaths: execPaths,
            openVnodePaths: prunedOpenPaths,
            activeAncestorDirs: ancestors,
            mountedImagePaths: mounted,
            spotlightHealthy: spotlightOk
        )

        RuntimeSnapshotCacheStore.shared.lock.lock()
        RuntimeSnapshotCacheStore.shared.snapshot = snap
        RuntimeSnapshotCacheStore.shared.capturedAt = Date().timeIntervalSince1970
        RuntimeSnapshotCacheStore.shared.lock.unlock()
        return snap
    }

    /// 剪枝版 libproc 采集：仅保留位于清理相关根目录下的 VNODE，并构建 O(1) 祖先索引
    private func capturePrunedLibprocSnapshot() -> (Set<String>, Set<String>, Set<String>) {
        var execPaths = Set<String>()
        var openPaths = Set<String>()

        let myUid = getuid()
        let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path.lowercased()
        let brewCacheReal = URL(fileURLWithPath: BrewCore.shared.cacheDir).resolvingSymlinksInPath().path.lowercased()
        let relevantPrefixes: [String] = [
            homeReal + "/library/",
            homeReal + "/downloads/",
            brewCacheReal + "/"
        ]

        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return (execPaths, openPaths, []) }
        let capacity = Int(estimatedCount) * 2 + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard actualCount > 0 else { return (execPaths, openPaths, []) }
        let pidEnd = min(Int(actualCount), capacity)

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let vnodeSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)

        for i in 0..<pidEnd {
            let pid = pids[i]
            guard pid > 0 else { continue }
            if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
                execPaths.insert(String(cString: pathBuf).lowercased())
            }

            var bsdInfo = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize,
                  bsdInfo.pbi_uid == myUid else { continue }

            let fdBytesNeeded = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytesNeeded > 0 else { continue }
            let fdCap = Int(fdBytesNeeded) / fdStride + 32
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCap)
            let gotBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fdCap * fdStride))
            guard gotBytes > 0 else { continue }
            let fdCount = min(Int(gotBytes) / fdStride, fdCap)

            for j in 0..<fdCount where Int32(fds[j].proc_fdtype) == PROX_FDTYPE_VNODE {
                var vnode = vnode_fdinfowithpath()
                if proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeSize) > 0 {
                    let p = withUnsafePointer(to: &vnode.pvip.vip_path) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                            String(cString: $0)
                        }
                    }.lowercased()
                    // 仅保留落入清理相关路径的句柄，过滤 90%+ 无关代码与系统框架句柄
                    if relevantPrefixes.contains(where: { p.hasPrefix($0) }) {
                        openPaths.insert(p)
                    }
                }
            }
        }

        let ancestors = FastRuntimeActivitySnapshot.buildAncestorIndex(from: openPaths, stopAt: homeReal)
        return (execPaths, openPaths, ancestors)
    }

    private func collectMountedDiskImagePathsBounded(timeout: TimeInterval) -> Set<String> {
        var mounted = Set<String>()
        guard let res = try? ProcessRunner.shared.runTool("/usr/bin/hdiutil", ["info", "-plist"], timeout: timeout),
              res.succeeded,
              let data = res.stdout.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            return mounted
        }
        for im in images {
            if let raw = im["image-path"] as? String, !raw.isEmpty {
                let decoded = raw.removingPercentEncoding ?? raw
                mounted.insert(URL(fileURLWithPath: decoded).resolvingSymlinksInPath().path.lowercased())
                mounted.insert(URL(fileURLWithPath: raw).standardizedFileURL.path.lowercased())
            }
        }
        return mounted
    }

    private func isSpotlightHealthyBounded(timeout: TimeInterval) -> Bool {
        guard let res = try? ProcessRunner.shared.runTool("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == 'com.apple.finder'"], timeout: timeout),
              res.succeeded else {
            return false
        }
        return res.stdout.contains("/System/Library/CoreServices/Finder.app")
    }
}
