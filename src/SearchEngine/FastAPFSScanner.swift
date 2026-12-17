import Foundation
import Darwin

/// 线程安全的扫描取消令牌（兼容 macOS 12+，支持扫描中途每 512 项快速中止）
final class ScanCancellationToken {
    let generation: UInt64
    private let lock = NSLock()
    private var cancelled = false

    init(generation: UInt64) {
        self.generation = generation
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// 一级子项单遍聚合结果（直接服务于 listChildren 毫秒级直出，免二次遍历磁盘）
struct TopLevelChildMetric {
    var name: String
    var path: String
    var isDir: Bool
    var allocatedSize: Int64
    var privateSize: Int64
    var topModifiedAt: Double?
    var latestLeafModifiedAt: Double?
    var isDangerousObject: Bool
    var datalessFileCount: Int
    var permissionDeniedCount: Int
}

/// 高性能 APFS 扫描结果（合并体积去重、叶级活跃度、受限目录透明统计与一级子项缓存）
struct FastScanResult {
    var totalAllocatedSize: Int64       // 硬链接与全共享 APFS 克隆去重后的占用字节
    var totalPrivateSize: Int64         // 不与任何外部克隆共享的独占可回收字节（ATTR_CMNEXT_PRIVATESIZE）
    var sharedCloneBytes: Int64         // 与其他 APFS 克隆共享的数据块字节数（供 UI 诚实提示）
    var latestLeafModifiedAt: Double?   // 目录树内最深普通叶文件的最大修改时间
    var leafFileCount: Int
    var datalessFileCount: Int          // 检出的 SF_DATALESS 云端占位文件数（本地按 0B 计）
    var containsSocketOrDataless: Bool
    var permissionDeniedCount: Int      // 遇到 EACCES/EPERM 无法读取的子目录/条目数
    var permissionDeniedPaths: [String] // 最多保留 20 条受限样本路径供 UI 透明展示
    var hitScanLimit: Bool              // 触及扫描上限，上层按 Fail-Closed 禁自动推荐
    var wasCancelled: Bool
    var topLevelChildren: [TopLevelChildMetric]

    func toDirectoryMetrics() -> DirectoryMetrics {
        DirectoryMetrics(
            totalSize: totalAllocatedSize,
            latestLeafModifiedAt: latestLeafModifiedAt,
            leafFileCount: leafFileCount,
            containsSocketOrDataless: containsSocketOrDataless,
            hitScanLimit: hitScanLimit
        )
    }
}

/// 基于 macOS getattrlistbulk(2) 的迭代式、低 I/O、零云下载高性能安全扫描引擎
final class FastAPFSScanner {

    static let shared = FastAPFSScanner()

    private struct FileIdentity: Hashable {
        let devId: dev_t
        let fileId: UInt64
    }

    private struct CloneIdentity: Hashable {
        let devId: dev_t
        let cloneId: UInt64
    }

    private struct PendingDir {
        let path: String
        let depth: Int
        let topChildIndex: Int?
    }

    private static let kDatalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS
    private static let kForbiddenStatFlags: UInt32 = UInt32(SF_RESTRICTED) | UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
    private static let kFinderAliasFlag: UInt16 = 0x8000   // Carbon FileInfo.finderFlags kIsAlias
    private static let kBulkBufferSize: Int = 64 * 1024    // 64 KB 批量缓冲区，每线程复用一次

    private init() {}

    // MARK: - 内核级 I/O 策略配置（应用启动 + 扫描工作线程）

    /// 应用启动时调用一次：在进程级彻底禁止 VFS 自动物化下载 iCloud/FileProvider 无数据云文件（Apple TN3150）
    static func configureProcessDatalessProtection() {
        _ = setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
            IOPOL_SCOPE_PROCESS,
            IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
    }

    /// 扫描工作线程入口调用：磁盘 I/O 降权 + 关闭 atime 写盘 + 禁止无数据云文件拉取
    static func configureThreadIOPolicy(isBackground: Bool = false) {
        let diskPolicy = isBackground ? IOPOL_THROTTLE : IOPOL_UTILITY
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, diskPolicy)
        _ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF)
        _ = setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
            IOPOL_SCOPE_THREAD,
            IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
    }

    // MARK: - 迭代式 getattrlistbulk 核心扫描

    func scanDirectory(
        at rawPath: String,
        token: ScanCancellationToken? = nil,
        maxEntries: Int = 120_000,
        maxDepth: Int = 16,
        collectTopLevelChildren: Bool = true
    ) -> FastScanResult {
        let rootPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        var result = FastScanResult(
            totalAllocatedSize: 0,
            totalPrivateSize: 0,
            sharedCloneBytes: 0,
            latestLeafModifiedAt: nil,
            leafFileCount: 0,
            datalessFileCount: 0,
            containsSocketOrDataless: false,
            permissionDeniedCount: 0,
            permissionDeniedPaths: [],
            hitScanLimit: false,
            wasCancelled: false,
            topLevelChildren: []
        )

        if token?.isCancelled == true {
            result.wasCancelled = true
            return result
        }

        // 1. lstat 校验根路径类型与基础安全属性（不跟随根软链）
        var rootSt = stat()
        guard lstat(rootPath, &rootSt) == 0 else {
            if errno == EACCES || errno == EPERM {
                result.permissionDeniedCount = 1
                result.permissionDeniedPaths = [rootPath]
            }
            return result
        }

        let rootType = rootSt.st_mode & S_IFMT
        let rootIsDataless = (rootSt.st_flags & Self.kDatalessFlag) != 0 || rootPath.hasSuffix(".icloud")
        if rootIsDataless {
            result.datalessFileCount = 1
            result.containsSocketOrDataless = true
            return result
        }
        if rootType == S_IFLNK || rootType == S_IFSOCK || rootType == S_IFIFO || (rootSt.st_flags & Self.kForbiddenStatFlags) != 0 {
            result.containsSocketOrDataless = true
            return result
        }

        // 单文件目标直接返回
        if rootType != S_IFDIR {
            let allocBytes = Int64(rootSt.st_blocks) * 512
            let privBytes = querySingleFilePrivateSize(rootPath) ?? allocBytes
            let mtime = Double(rootSt.st_mtimespec.tv_sec) + Double(rootSt.st_mtimespec.tv_nsec) / 1_000_000_000.0
            result.totalAllocatedSize = allocBytes
            result.totalPrivateSize = min(privBytes, allocBytes)
            result.sharedCloneBytes = max(0, allocBytes - result.totalPrivateSize)
            result.latestLeafModifiedAt = mtime
            result.leafFileCount = 1
            return result
        }

        let rootDevId = rootSt.st_dev
        var visitedDirs = Set<FileIdentity>([FileIdentity(devId: rootDevId, fileId: rootSt.st_ino)])
        var seenHardlinks = Set<FileIdentity>()
        var seenFullClones = Set<CloneIdentity>()

        // 2. 迭代队列（每次仅打开 1 个目录 FD，彻底杜绝深层递归引发的 EMFILE）
        var stack: [PendingDir] = [PendingDir(path: rootPath, depth: 0, topChildIndex: nil)]
        var scannedCount = 0

        // 整个扫描过程复用同一块 64KB 堆缓冲区，消除循环内内存分配
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: Self.kBulkBufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var useExtendedAttrs = true

        while let current = stack.popLast() {
            if token?.isCancelled == true {
                result.wasCancelled = true
                return result
            }
            if scannedCount >= maxEntries {
                result.hitScanLimit = true
                break
            }

            readSingleDirectory(
                current,
                rootDevId: rootDevId,
                maxEntries: maxEntries,
                maxDepth: maxDepth,
                collectTopLevelChildren: collectTopLevelChildren,
                token: token,
                rawBuffer: rawBuffer,
                useExtendedAttrs: &useExtendedAttrs,
                scannedCount: &scannedCount,
                visitedDirs: &visitedDirs,
                seenHardlinks: &seenHardlinks,
                seenFullClones: &seenFullClones,
                stack: &stack,
                result: &result
            )
        }

        return result
    }

    private func readSingleDirectory(
        _ dir: PendingDir,
        rootDevId: dev_t,
        maxEntries: Int,
        maxDepth: Int,
        collectTopLevelChildren: Bool,
        token: ScanCancellationToken?,
        rawBuffer: UnsafeMutableRawPointer,
        useExtendedAttrs: inout Bool,
        scannedCount: inout Int,
        visitedDirs: inout Set<FileIdentity>,
        seenHardlinks: inout Set<FileIdentity>,
        seenFullClones: inout Set<CloneIdentity>,
        stack: inout [PendingDir],
        result: inout FastScanResult
    ) {
        // O_NOFOLLOW + O_DIRECTORY + O_CLOEXEC：内核层硬拒绝目录软链与句柄继承泄漏
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
                result.permissionDeniedCount += 1
                if let topIdx = dir.topChildIndex {
                    result.topLevelChildren[topIdx].permissionDeniedCount += 1
                }
                if result.permissionDeniedPaths.count < 20 {
                    result.permissionDeniedPaths.append(dir.path)
                }
            }
            return
        }
        defer { close(fd) }

        var attrList = makeAttrList(extended: useExtendedAttrs)
        var bulkOptions: UInt64 = useExtendedAttrs ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0

        while true {
            if token?.isCancelled == true {
                result.wasCancelled = true
                return
            }

            let retCount = getattrlistbulk(fd, &attrList, rawBuffer, Self.kBulkBufferSize, bulkOptions)
            if retCount == 0 {
                break // 目录枚举完毕
            }
            if retCount < 0 {
                let err = errno
                if err == EINTR { continue }
                // 非 APFS 卷（如 HFS+/exFAT）不支持 FSOPT_ATTR_CMN_EXTENDED 时自动降级重试
                if useExtendedAttrs && (err == EINVAL || err == ENOTSUP) {
                    useExtendedAttrs = false
                    attrList = makeAttrList(extended: false)
                    bulkOptions = 0
                    _ = lseek(fd, 0, SEEK_SET)
                    continue
                }
                if err == EACCES || err == EPERM {
                    result.permissionDeniedCount += 1
                    if result.permissionDeniedPaths.count < 20 {
                        result.permissionDeniedPaths.append(dir.path)
                    }
                }
                break
            }

            var entryOffset = 0
            for _ in 0..<Int(retCount) {
                scannedCount += 1
                if (scannedCount & 511) == 0 && token?.isCancelled == true {
                    result.wasCancelled = true
                    return
                }
                if scannedCount > maxEntries {
                    result.hitScanLimit = true
                    return
                }
                guard entryOffset + MemoryLayout<UInt32>.size <= Self.kBulkBufferSize else { break }

                let entryPtr = rawBuffer.advanced(by: entryOffset)
                let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLength >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                      entryOffset + entryLength <= Self.kBulkBufferSize else { break }
                let entryEnd = entryPtr.advanced(by: entryLength)
                defer { entryOffset += entryLength }

                var cursor = entryPtr.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                // 1. ATTR_CMN_ERROR：按 getattrlistbulk(2) 规范，紧跟 ATTR_CMN_RETURNED_ATTRS（在 NAME 之前）
                var entryError: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                    entryError = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                // 2. ATTR_CMN_NAME (0x00000001)
                var entryName = ""
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let nameRefPtr = cursor
                    let nameRef = cursor.loadUnaligned(as: attrreference_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                    let dataOffset = Int(nameRef.attr_dataoffset)
                    let dataLen = Int(nameRef.attr_length)
                    if dataOffset > 0 && dataLen > 0 {
                        let nameStart = nameRefPtr.advanced(by: dataOffset)
                        if nameStart >= entryPtr && nameStart.advanced(by: dataLen) <= entryEnd {
                            let buf = UnsafeRawBufferPointer(start: nameStart, count: dataLen)
                            let trimmed = buf.prefix(while: { $0 != 0 })
                            entryName = String(decoding: trimmed, as: UTF8.self)
                        }
                    }
                }

                if entryError != 0 {
                    if entryError == UInt32(EACCES) || entryError == UInt32(EPERM) {
                        result.permissionDeniedCount += 1
                        if result.permissionDeniedPaths.count < 20 && !entryName.isEmpty {
                            result.permissionDeniedPaths.append((dir.path as NSString).appendingPathComponent(entryName))
                        }
                    }
                    continue
                }
                guard !entryName.isEmpty, entryName != ".", entryName != ".." else { continue }

                // 3. ATTR_CMN_DEVID (0x00000002)
                var entryDevId: dev_t = rootDevId
                if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                    entryDevId = cursor.loadUnaligned(as: dev_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                }

                // 4. ATTR_CMN_OBJTYPE (0x00000008)
                var objType: fsobj_type_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                // 5. ATTR_CMN_MODTIME (0x00000400)
                var modTime: Double? = nil
                if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    let ts = cursor.loadUnaligned(as: timespec.self)
                    cursor = cursor.advanced(by: MemoryLayout<timespec>.size)
                    modTime = Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
                }

                // 6. ATTR_CMN_FNDRINFO (0x00004000, 32B)：零额外 syscall 识别 Finder 替身（字节 8..9 大端 kIsAlias）
                var isFinderAlias = false
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FNDRINFO)) != 0 {
                    if objType == fsobj_type_t(VREG.rawValue) {
                        let hi = UInt16(cursor.load(fromByteOffset: 8, as: UInt8.self))
                        let lo = UInt16(cursor.load(fromByteOffset: 9, as: UInt8.self))
                        let finderFlags = (hi << 8) | lo
                        isFinderAlias = (finderFlags & Self.kFinderAliasFlag) != 0
                    }
                    cursor = cursor.advanced(by: 32)
                }

                // 7. ATTR_CMN_FLAGS (0x00040000)
                var stFlags: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    stFlags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                // 8. ATTR_CMN_FILEID (0x02000000)
                var fileId: UInt64 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                    fileId = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                // 9. fileattr（仅非目录对象返回）：ATTR_FILE_LINKCOUNT (0x01) -> ATTR_FILE_ALLOCSIZE (0x04)
                var linkCount: UInt32 = 1
                if (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 {
                    linkCount = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }
                var allocSize: Int64 = 0
                if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                    allocSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }

                // 10. forkattr（FSOPT_ATTR_CMN_EXTENDED 扩展属性）：PRIVATESIZE (0x08) -> CLONEID (0x100) -> EXT_FLAGS (0x200)
                var hasPrivateSize = false
                var privateSize: Int64 = 0
                if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)) != 0 {
                    hasPrivateSize = true
                    privateSize = cursor.loadUnaligned(as: off_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                }
                var cloneId: UInt64 = 0
                if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONEID)) != 0 {
                    cloneId = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }
                var extFlags: UInt64 = 0
                if (returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)) != 0 {
                    extFlags = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                // 跨卷隔离（等同 du -x，严禁穿透至外部 SMB/NAS/挂载映像）
                guard entryDevId == rootDevId else { continue }

                let fullPath = (dir.path as NSString).appendingPathComponent(entryName)

                // 无数据云文件：本地占用准确计 0B，标记危险但不下钻也不触发物化下载
                let isDataless = (stFlags & Self.kDatalessFlag) != 0 || entryName.hasSuffix(".icloud")
                if isDataless {
                    result.datalessFileCount += 1
                    result.containsSocketOrDataless = true
                    if let topIdx = dir.topChildIndex {
                        result.topLevelChildren[topIdx].datalessFileCount += 1
                    } else if dir.depth == 0 && collectTopLevelChildren && entryName != ".DS_Store" {
                        result.topLevelChildren.append(TopLevelChildMetric(
                            name: entryName, path: fullPath, isDir: objType == fsobj_type_t(VDIR.rawValue),
                            allocatedSize: 0, privateSize: 0, topModifiedAt: modTime,
                            latestLeafModifiedAt: modTime, isDangerousObject: true,
                            datalessFileCount: 1, permissionDeniedCount: 0
                        ))
                    }
                    continue
                }

                // 危险文件系统对象拦截：软链 / 活跃 Socket / 命名管道 / Finder 替身 / SIP / 不可变文件
                let isDangerous = objType == fsobj_type_t(VLNK.rawValue)
                    || objType == fsobj_type_t(VSOCK.rawValue)
                    || objType == fsobj_type_t(VFIFO.rawValue)
                    || isFinderAlias
                    || (stFlags & Self.kForbiddenStatFlags) != 0
                if isDangerous {
                    result.containsSocketOrDataless = true
                    if dir.depth == 0 && collectTopLevelChildren && entryName != ".DS_Store" {
                        result.topLevelChildren.append(TopLevelChildMetric(
                            name: entryName, path: fullPath, isDir: objType == fsobj_type_t(VDIR.rawValue),
                            allocatedSize: 0, privateSize: 0, topModifiedAt: modTime,
                            latestLeafModifiedAt: modTime, isDangerousObject: true,
                            datalessFileCount: 0, permissionDeniedCount: 0
                        ))
                    }
                    continue
                }

                if objType == fsobj_type_t(VDIR.rawValue) {
                    var childIndex = dir.topChildIndex
                    if dir.depth == 0 && collectTopLevelChildren && entryName != ".DS_Store" {
                        childIndex = result.topLevelChildren.count
                        result.topLevelChildren.append(TopLevelChildMetric(
                            name: entryName, path: fullPath, isDir: true,
                            allocatedSize: 0, privateSize: 0, topModifiedAt: modTime,
                            latestLeafModifiedAt: nil, isDangerousObject: false,
                            datalessFileCount: 0, permissionDeniedCount: 0
                        ))
                    }
                    if dir.depth + 1 > maxDepth {
                        result.hitScanLimit = true
                        continue
                    }
                    // 防绑定挂载或异常目录结构死循环
                    if visitedDirs.insert(FileIdentity(devId: entryDevId, fileId: fileId)).inserted {
                        stack.append(PendingDir(path: fullPath, depth: dir.depth + 1, topChildIndex: childIndex))
                    }
                    continue
                }

                if objType == fsobj_type_t(VREG.rawValue) {
                    result.leafFileCount += 1
                    if let m = modTime {
                        if result.latestLeafModifiedAt == nil || m > result.latestLeafModifiedAt! {
                            result.latestLeafModifiedAt = m
                        }
                    }

                    // 1) 硬链接去重：同一 (devId, fileId) 仅计量一次物理占用
                    var effectiveAlloc = max(0, allocSize)
                    if linkCount > 1 {
                        let fid = FileIdentity(devId: entryDevId, fileId: fileId)
                        if !seenHardlinks.insert(fid).inserted {
                            effectiveAlloc = 0
                        }
                    }

                    // 2) APFS Clone 去重：完全共享克隆按 (devId, cloneId) 去重，并计算独占可释放 privateSize
                    let mayShare = (extFlags & UInt64(EF_MAY_SHARE_BLOCKS)) != 0
                    let sharesAll = (extFlags & UInt64(EF_SHARES_ALL_BLOCKS)) != 0
                    if effectiveAlloc > 0 && sharesAll && cloneId != 0 {
                        let cid = CloneIdentity(devId: entryDevId, cloneId: cloneId)
                        if !seenFullClones.insert(cid).inserted {
                            effectiveAlloc = 0
                        }
                    }
                    let effectivePrivate: Int64
                    if effectiveAlloc == 0 {
                        effectivePrivate = 0
                    } else if hasPrivateSize && mayShare {
                        effectivePrivate = max(0, min(privateSize, effectiveAlloc))
                    } else {
                        effectivePrivate = effectiveAlloc
                    }

                    result.totalAllocatedSize += effectiveAlloc
                    result.totalPrivateSize += effectivePrivate
                    result.sharedCloneBytes += max(0, effectiveAlloc - effectivePrivate)

                    // 同步汇总到一级子项缓存
                    if let topIdx = dir.topChildIndex {
                        result.topLevelChildren[topIdx].allocatedSize += effectiveAlloc
                        result.topLevelChildren[topIdx].privateSize += effectivePrivate
                        if let m = modTime {
                            let cur = result.topLevelChildren[topIdx].latestLeafModifiedAt
                            if cur == nil || m > cur! {
                                result.topLevelChildren[topIdx].latestLeafModifiedAt = m
                            }
                        }
                    } else if dir.depth == 0 && collectTopLevelChildren && entryName != ".DS_Store" {
                        result.topLevelChildren.append(TopLevelChildMetric(
                            name: entryName, path: fullPath, isDir: false,
                            allocatedSize: effectiveAlloc, privateSize: effectivePrivate,
                            topModifiedAt: modTime, latestLeafModifiedAt: modTime,
                            isDangerousObject: false, datalessFileCount: 0, permissionDeniedCount: 0
                        ))
                    }
                }
            }
        }
    }

    private func makeAttrList(extended: Bool) -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FNDRINFO)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        list.forkattr = extended
            ? (attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID) | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS))
            : 0
        return list
    }

    /// 单文件查询 APFS 独占物理大小（ATTR_CMNEXT_PRIVATESIZE）
    private func querySingleFilePrivateSize(_ path: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)

        let bufSize = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size + MemoryLayout<off_t>.size
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
        defer { buf.deallocate() }

        let opts = UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)
        guard getattrlist(path, &list, buf, bufSize, opts) == 0 else { return nil }
        let returned = buf.advanced(by: MemoryLayout<UInt32>.size).loadUnaligned(as: attribute_set_t.self)
        guard (returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)) != 0 else { return nil }
        let offset = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        return buf.advanced(by: offset).loadUnaligned(as: off_t.self)
    }
}

// MARK: - 6.12 跨模块高速体积与批量文件统计扩展

extension FastAPFSScanner {

    private struct BatchDevIno: Hashable {
        let dev: dev_t
        let ino: UInt64
    }

    /// 供 Scanner / DesktopAppCore / PipCore / NpmCore 统一调用的高速目录体积入口：
    /// 复用 CleanScanCache（FSEvents 定向失效）+ getattrlistbulk + 硬链接/APFS Clone 去重。
    func fastDirectorySize(
        at rawPath: String,
        token: ScanCancellationToken? = nil,
        useCache: Bool = true,
        maxEntries: Int = 1_500_000,
        maxDepth: Int = 32
    ) -> Int64 {
        if token?.isCancelled == true { return 0 }
        let stdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path

        if useCache, let cached = CleanScanCache.shared.lookup(path: stdPath) {
            return cached.totalAllocatedSize
        }

        Self.configureThreadIOPolicy(isBackground: false)
        let res = scanDirectory(
            at: stdPath,
            token: token,
            maxEntries: maxEntries,
            maxDepth: maxDepth,
            collectTopLevelChildren: false
        )
        if useCache && !res.wasCancelled && !res.hitScanLimit {
            CleanScanCache.shared.store(path: stdPath, result: res)
        }
        return res.totalAllocatedSize
    }

    /// 供 pkgutil 收据（.pkg 型 Cask）使用的批量文件体积统计器：
    /// 纯 POSIX lstat + (st_dev, st_ino) 硬链接去重 + 跳过软链与 SF_DATALESS，零 Foundation URL 对象分配。
    func measureFilesBatch(
        _ paths: [String],
        token: ScanCancellationToken? = nil
    ) -> Int64 {
        Self.configureThreadIOPolicy(isBackground: false)
        var total: Int64 = 0
        var seenInodes = Set<BatchDevIno>()
        seenInodes.reserveCapacity(min(paths.count, 4096))
        let datalessFlag: UInt32 = 0x4000_0000

        for (idx, path) in paths.enumerated() {
            if (idx & 255) == 0 && token?.isCancelled == true {
                return total
            }
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
            guard (st.st_flags & datalessFlag) == 0 else { continue }

            if st.st_nlink > 1 {
                let key = BatchDevIno(dev: st.st_dev, ino: st.st_ino)
                guard seenInodes.insert(key).inserted else { continue }
            }
            total += Int64(st.st_blocks) * 512
        }
        return total
    }
}
