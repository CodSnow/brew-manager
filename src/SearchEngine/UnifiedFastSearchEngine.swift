import Foundation
import Darwin

/// 目录查找提前剪枝策略（阻止引擎进入 node_modules / CloudStorage / IndexedDB 等无关或高危子树）
struct DirectoryPrunePolicy {
    var maxDepth: Int
    var maxVisitedDirs: Int
    var skipDirNamesLower: Set<String>
    var skipHiddenDirsExcept: Set<String>   // 默认跳过以 "." 开头的隐藏目录，但允许显式放行 ".git"、".gitnexus" 等
    var stopDescendingAfterMatch: Bool      // 命中目标（如发现某目录含 .git）后不再向其子树继续下钻

    static let gitWorkspaceDefault = DirectoryPrunePolicy(
        maxDepth: 5,
        maxVisitedDirs: 25_000,
        skipDirNamesLower: [
            "node_modules", ".venv", "venv", "env", "__pycache__",
            "pods", "carthage", "deriveddata", "build", ".build", "dist", "out",
            "target", "vendor", "bower_components", ".next", ".nuxt", ".turbo",
            ".gradle", ".idea", ".vscode", ".trash", "library", "applications",
            "movies", "music", "pictures", "cloudstorage", "mobile documents"
        ],
        skipHiddenDirsExcept: [".git", ".gitnexus"],
        stopDescendingAfterMatch: true
    )

    static let appSupportDeepDefault = DirectoryPrunePolicy(
        maxDepth: 4,
        maxVisitedDirs: 15_000,
        skipDirNamesLower: [
            "node_modules", "indexeddb", "local storage", "session storage",
            "webstorage", "databases", "blob_storage", "file system",
            "extension state", "extensions", "user", "globalstorage",
            "workspacestorage", "sync data", "backups", "crashpad"
        ],
        skipHiddenDirsExcept: [],
        stopDescendingAfterMatch: true
    )
}

/// 批量目录查找结果
struct BulkMatchedDirectory {
    let path: String
    let name: String
    let depth: Int
    let matchedChildName: String? // 当按“包含某子目录（如 .git）”匹配时记录命中的子项名
}

/// 统一共享并发扫描池（全局受控 5 并发，防止多插件各自创建线程池引发 APFS VFS 锁争用）
final class SharedScanPool {
    static let shared = SharedScanPool()

    let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.brewmanager.unified.scanpool"
        q.maxConcurrentOperationCount = 5
        q.qualityOfService = .userInitiated
        return q
    }()

    private init() {}

    func enqueue(_ task: @escaping () -> Void, group: DispatchGroup) {
        group.enter()
        queue.addOperation {
            defer { group.leave() }
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
            task()
        }
    }

    /// 并发执行一批闭包并等待全部完成，统一配置线程级 setiopolicy_np（降权 + 关 atime + 防云拉取）
    func runAll(_ tasks: [() -> Void], token: ScanCancellationToken?) {
        guard !tasks.isEmpty else { return }
        let group = DispatchGroup()
        for task in tasks {
            group.enter()
            queue.addOperation {
                defer { group.leave() }
                guard token?.isCancelled != true else { return }
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                task()
            }
        }
        group.wait()
    }
}

/// 统一高性能搜索外观：
/// - 能力 1：轻量 getattrlistbulk 剪枝目录查找（仅请求 7 个最小属性，不触发 stat 风暴，替代 FileManager 与 mdfind）
/// - 能力 2：直通 FastAPFSScanner + CleanScanCache（FSEvents 定向失效 + 硬链接/APFS Clone 去重 + 单遍一级子项聚合）
final class UnifiedFastSearchEngine {

    static let shared = UnifiedFastSearchEngine()

    private struct DirIdentity: Hashable {
        let dev: dev_t
        let ino: UInt64
    }

    private struct WalkFrame {
        let path: String
        let depth: Int
    }

    private static let kDatalessFlag: UInt32 = 0x4000_0000
    private static let kBulkBufSize = 64 * 1024

    private init() {}

    /// 精简版 getattrlistbulk 目录查找器：
    /// - matchDirPredicate：判断当前扫描到的子目录本身是否为目标（如名为 GPUCache / Code Cache / postbox/media）；
    /// - matchParentByChildDirName：判断某目录内是否包含指定标记子目录（如 ".git"），命中时直接收集该父目录为仓库根。
    func findDirectories(
        under rawRoot: String,
        policy: DirectoryPrunePolicy,
        token: ScanCancellationToken? = nil,
        matchDirPredicate: ((_ dirPath: String, _ dirName: String, _ depth: Int) -> Bool)? = nil,
        matchParentByChildDirName: Set<String>? = nil
    ) -> [BulkMatchedDirectory] {
        guard token?.isCancelled != true else { return [] }
        let rootPath = URL(fileURLWithPath: rawRoot).standardizedFileURL.path

        var rootSt = stat()
        guard lstat(rootPath, &rootSt) == 0,
              (rootSt.st_mode & S_IFMT) == S_IFDIR,
              (rootSt.st_flags & Self.kDatalessFlag) == 0 else {
            return []
        }

        let rootDev = rootSt.st_dev
        var visited = Set<DirIdentity>([DirIdentity(dev: rootDev, ino: rootSt.st_ino)])
        var stack: [WalkFrame] = [WalkFrame(path: rootPath, depth: 0)]
        var matches: [BulkMatchedDirectory] = []
        var visitedCount = 0

        let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: Self.kBulkBufSize, alignment: 8)
        defer { rawBuf.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        // 最小属性集：仅拉取目录查找必需字段，省去 MODTIME / FNDRINFO / ALLOCSIZE / CLONEID 开销
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)

        while let frame = stack.popLast() {
            if token?.isCancelled == true { break }
            visitedCount += 1
            if visitedCount > policy.maxVisitedDirs { break }

            let fd = open(frame.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }

            var childDirsToPush: [WalkFrame] = []
            var matchedAsMarkerParent = false

            readLoop: while true {
                if token?.isCancelled == true { break }
                let ret = getattrlistbulk(fd, &attrList, rawBuf, Self.kBulkBufSize, 0)
                if ret == 0 { break }
                if ret < 0 {
                    if errno == EINTR { continue }
                    break
                }

                var offset = 0
                for _ in 0..<Int(ret) {
                    guard offset + MemoryLayout<UInt32>.size <= Self.kBulkBufSize else { break }
                    let entryPtr = rawBuf.advanced(by: offset)
                    let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                    guard entryLen >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                          offset + entryLen <= Self.kBulkBufSize else { break }
                    let entryEnd = entryPtr.advanced(by: entryLen)
                    defer { offset += entryLen }

                    var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                    let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                    var entryErr: UInt32 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                        entryErr = cursor.loadUnaligned(as: UInt32.self)
                        cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    }

                    var name = ""
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                        let refPtr = cursor
                        let ref = cursor.loadUnaligned(as: attrreference_t.self)
                        cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                        let off = Int(ref.attr_dataoffset)
                        let len = Int(ref.attr_length)
                        if off > 0 && len > 0 {
                            let start = refPtr.advanced(by: off)
                            if start >= entryPtr && start.advanced(by: len) <= entryEnd {
                                let slice = UnsafeRawBufferPointer(start: start, count: len).prefix { $0 != 0 }
                                name = String(decoding: slice, as: UTF8.self)
                            }
                        }
                    }

                    guard entryErr == 0, !name.isEmpty, name != ".", name != ".." else { continue }

                    var devId = rootDev
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                        devId = cursor.loadUnaligned(as: dev_t.self)
                        cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                    }

                    var objType: fsobj_type_t = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                        objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                        cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }

                    var flags: UInt32 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                        flags = cursor.loadUnaligned(as: UInt32.self)
                        cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    }

                    var fileId: UInt64 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                        fileId = cursor.loadUnaligned(as: UInt64.self)
                        cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                    }

                    // 严格只关心同卷、非云占位、非软链的真实目录
                    guard devId == rootDev,
                          objType == fsobj_type_t(VDIR.rawValue),
                          (flags & Self.kDatalessFlag) == 0 else { continue }

                    let lower = name.lowercased()

                    // 模式 A：按子目录标记命中父目录（例如发现 .git 目录 → 当前 frame.path 是主 Git 仓库根；linked worktree 的 .git 是普通文件会被自然过滤防重复）
                    if let markers = matchParentByChildDirName, markers.contains(lower) {
                        matches.append(BulkMatchedDirectory(
                            path: frame.path,
                            name: (frame.path as NSString).lastPathComponent,
                            depth: frame.depth,
                            matchedChildName: name
                        ))
                        if policy.stopDescendingAfterMatch {
                            matchedAsMarkerParent = true
                            break readLoop
                        }
                        continue
                    }

                    // 隐藏目录与剪枝目录过滤
                    if name.hasPrefix(".") && !policy.skipHiddenDirsExcept.contains(lower) {
                        continue
                    }
                    if policy.skipDirNamesLower.contains(lower) {
                        continue
                    }

                    let childPath = (frame.path as NSString).appendingPathComponent(name)
                    let nextDepth = frame.depth + 1

                    // 模式 B：当前子目录本身命中目标谓词
                    if let predicate = matchDirPredicate, predicate(childPath, name, nextDepth) {
                        matches.append(BulkMatchedDirectory(
                            path: childPath,
                            name: name,
                            depth: nextDepth,
                            matchedChildName: nil
                        ))
                        if policy.stopDescendingAfterMatch {
                            continue
                        }
                    }

                    if nextDepth < policy.maxDepth {
                        if visited.insert(DirIdentity(dev: devId, ino: fileId)).inserted {
                            childDirsToPush.append(WalkFrame(path: childPath, depth: nextDepth))
                        }
                    }
                }
            }

            close(fd)

            if !matchedAsMarkerParent {
                stack.append(contentsOf: childDirsToPush)
            }
        }

        return matches
    }

    /// 统一缓存计量入口（直通 CleanScanCache + FastAPFSScanner）
    func measureDirectory(
        at path: String,
        token: ScanCancellationToken?,
        collectTopLevelChildren: Bool = true,
        useCache: Bool = true
    ) -> FastScanResult {
        if useCache, let cached = CleanScanCache.shared.lookup(path: path) {
            return cached
        }
        let fresh = FastAPFSScanner.shared.scanDirectory(
            at: path,
            token: token,
            collectTopLevelChildren: collectTopLevelChildren
        )
        if useCache && !fresh.wasCancelled && !fresh.hitScanLimit {
            CleanScanCache.shared.store(path: path, result: fresh)
        }
        return fresh
    }

    /// 轻量单层子项结构（仅含名称、路径与是否目录，由 getattrlistbulk 一次批量返回）
    struct ImmediateDirEntry {
        let name: String
        let path: String
        let isDir: Bool
    }

    /// 仅返回指定目录下的直接子目录（排除隐藏项、软链、云占位符与跨卷挂载）
    func listImmediateSubdirectories(
        at rawRoot: String,
        skipHidden: Bool = true,
        token: ScanCancellationToken? = nil
    ) -> [ImmediateDirEntry] {
        return listImmediateEntries(at: rawRoot, skipHidden: skipHidden, token: token).filter { $0.isDir }
    }

    /// 单层批量枚举（getattrlistbulk(2) 驱动，零 Foundation URL / 逐项 stat 开销，自动拦截云占位符与软链）
    func listImmediateEntries(
        at rawRoot: String,
        skipHidden: Bool = true,
        token: ScanCancellationToken? = nil
    ) -> [ImmediateDirEntry] {
        if token?.isCancelled == true { return [] }
        let root = URL(fileURLWithPath: rawRoot).standardizedFileURL.path
        var rootSt = stat()
        guard lstat(root, &rootSt) == 0,
              (rootSt.st_mode & S_IFMT) == S_IFDIR,
              (rootSt.st_flags & Self.kDatalessFlag) == 0 else {
            return []
        }

        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)

        let buf = UnsafeMutableRawPointer.allocate(byteCount: Self.kBulkBufSize, alignment: 8)
        defer { buf.deallocate() }

        var result: [ImmediateDirEntry] = []
        let rootDev = rootSt.st_dev

        while token?.isCancelled != true {
            let count = Int(getattrlistbulk(fd, &attrList, buf, Self.kBulkBufSize, 0))
            if count <= 0 { break }

            var entryPtr = buf
            for _ in 0..<count {
                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                let nextEntryPtr = entryPtr.advanced(by: entryLen)
                defer { entryPtr = nextEntryPtr }
                guard entryLen >= MemoryLayout<UInt32>.size else { continue }

                var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                    let err = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                    if err != 0 { continue }
                }

                var name = ""
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let nameBase = cursor
                    let attrRef = cursor.loadUnaligned(as: attrreference_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                    let strPtr = nameBase.advanced(by: Int(attrRef.attr_dataoffset))
                    name = String(cString: strPtr.assumingMemoryBound(to: CChar.self))
                }
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                if skipHidden && name.hasPrefix(".") { continue }

                var devId: dev_t = rootDev
                if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                    devId = cursor.loadUnaligned(as: dev_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objType: fsobj_type_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var flags: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    flags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                guard devId == rootDev,
                      (flags & Self.kDatalessFlag) == 0,
                      objType == fsobj_type_t(VDIR.rawValue) || objType == fsobj_type_t(VREG.rawValue) else {
                    continue
                }

                let fullPath = (root as NSString).appendingPathComponent(name)
                result.append(ImmediateDirEntry(
                    name: name,
                    path: fullPath,
                    isDir: objType == fsobj_type_t(VDIR.rawValue)
                ))
            }
        }
        return result
    }
}
