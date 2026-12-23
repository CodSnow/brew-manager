import Foundation
import AppKit
import Darwin

/// 强类型进程身份令牌（防 PID 复用误杀）
struct ProcessIdentityToken: Codable, Equatable {
    let pid: Int32
    let startTimeSec: Int64
    let startTimeUsec: Int32
    let uid: UInt32
    let executablePath: String
}

struct SystemMemorySummary: Codable {
    let totalBytes: UInt64
    let appBytes: UInt64
    let wiredBytes: UInt64
    let compressedBytes: UInt64
    let usedBytes: UInt64
    let cachedBytes: UInt64
    let freeBytes: UInt64
    let swapUsedBytes: UInt64
    let swapTotalBytes: UInt64
    let pressureLevel: Int
    let pressureIndex: Int
    let processCount: Int
    let appCount: Int
    let unreadableSystemProcessCount: Int
    let reclaimableBytes: UInt64
}

struct ProcessMemoryItem: Codable {
    let pid: Int32
    let ppid: Int32
    let name: String
    let appName: String
    let bundleId: String
    let bundlePath: String
    let iconPath: String
    let execPath: String
    let memBytes: UInt64
    let cpu: Double
    let level: String
    let identity: ProcessIdentityToken
}

struct AppMemoryGroup: Codable {
    let key: String
    let pid: Int32
    let name: String
    let procName: String
    let bundleId: String
    let bundlePath: String
    let iconPath: String
    let execPath: String
    let memBytes: UInt64
    let cpu: Double
    let level: String
    let processCount: Int
    let leaderIdentity: ProcessIdentityToken
    let children: [ProcessMemoryItem]
}

struct MemorySnapshotPayload: Codable {
    let totalBytes: UInt64
    let appBytes: UInt64
    let wiredBytes: UInt64
    let compressedBytes: UInt64
    let usedBytes: UInt64
    let cachedBytes: UInt64
    let freeBytes: UInt64
    let swapUsedBytes: UInt64
    let swapTotalBytes: UInt64
    let pressureLevel: Int
    let pressureIndex: Int
    let processCount: Int
    let appCount: Int
    let unreadableSystemProcessCount: Int
    let reclaimableBytes: UInt64
    let apps: [AppMemoryGroup]
    let processes: [ProcessMemoryItem]
}

struct ProcessTerminateResult: Codable {
    let ok: Bool
    let freedBytes: UInt64
    let reason: String?
    let error: String?
}

struct BatchCleanMemoryResult: Codable {
    let ok: Bool
    let terminatedCount: Int
    let freedBytes: UInt64
    let skippedProtected: [String]
}

/// 原生 macOS 内存监控与进程安全清理引擎（MC-01~MC-09 全量加固：无 Base64、强类型 DTO、PID 复用防线）
final class MemoryCore {
    static let shared = MemoryCore()

    private let lock = NSLock()
    private let opLock = NSLock()
    private var prevCPU: [pid_t: (ns: UInt64, at: UInt64)] = [:]
    private let timebase: mach_timebase_info_data_t

    private static let l3SystemNames: Set<String> = [
        "kernel_task", "launchd", "WindowServer", "loginwindow", "mds", "mds_stores",
        "mds_sync", "securityd", "trustd", "syslogd", "diskarbitrationd", "UserEventAgent",
        "cfprefsd", "launchservicesd", "distnoted", "notifyd", "coreaudiod", "bluetoothd",
        "airportd", "configd", "opendirectoryd", "PowerUIAgent", "thermald", "logd",
        "fseventsd", "hidd", "dasd", "runningboardd", "amfid", "syspolicyd", "endpointsecurityd",
        "com.apple.WebKit.WebContent", "com.apple.WebKit.Networking", "com.apple.WebKit.GPU"
    ]

    private static let l2DesktopBundles: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.SystemUIServer",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight"
    ]

    private static let sysProtectedPrefixes: [String] = [
        "/System/", "/usr/libexec/", "/sbin/", "/usr/sbin/"
    ]

    private init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        if tb.denom == 0 { tb.denom = 1 }
        self.timebase = tb
    }

    // MARK: - 系统级内存采样

    func readSystemSummary() -> SystemMemorySummary {
        let totalBytes = ProcessInfo.processInfo.physicalMemory

        var pageSize: vm_size_t = 0
        if host_page_size(mach_host_self(), &pageSize) != KERN_SUCCESS || pageSize == 0 {
            pageSize = 16384 // MC-08: Apple Silicon 16KB 兜底
        }
        let ps = UInt64(pageSize)

        var vmStat = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStat) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        var appBytes: UInt64 = 0
        var wiredBytes: UInt64 = 0
        var compressedBytes: UInt64 = 0
        var cachedBytes: UInt64 = 0
        var freeBytes: UInt64 = 0

        if kr == KERN_SUCCESS {
            let internalPages = UInt64(vmStat.internal_page_count)
            let purgeablePages = UInt64(vmStat.purgeable_count)
            let appPages = internalPages > purgeablePages ? (internalPages - purgeablePages) : 0
            appBytes = appPages * ps
            wiredBytes = UInt64(vmStat.wire_count) * ps
            compressedBytes = UInt64(vmStat.compressor_page_count) * ps
            cachedBytes = (UInt64(vmStat.external_page_count) + purgeablePages) * ps
            freeBytes = (UInt64(vmStat.free_count) + UInt64(vmStat.inactive_count)) * ps
        }

        let usedBytes = appBytes + wiredBytes + compressedBytes

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        var swapUsed: UInt64 = 0
        var swapTotal: UInt64 = 0
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            swapUsed = swap.xsu_used
            swapTotal = swap.xsu_total
        }

        var pressureLevel: Int32 = 1
        var pSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pSize, nil, 0) != 0 {
            pressureLevel = 1
        }

        let memRatio = totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0
        let swapRatio = swapTotal > 0 ? Double(swapUsed) / Double(swapTotal) : 0
        var pressureIndex = Int((memRatio * 75.0 + swapRatio * 20.0).rounded())
        if pressureLevel >= 4 {
            pressureIndex = max(pressureIndex, 82)
        } else if pressureLevel == 2 {
            pressureIndex = max(pressureIndex, 58)
        }
        pressureIndex = min(99, max(5, pressureIndex))

        return SystemMemorySummary(
            totalBytes: totalBytes,
            appBytes: appBytes,
            wiredBytes: wiredBytes,
            compressedBytes: compressedBytes,
            usedBytes: usedBytes,
            cachedBytes: cachedBytes,
            freeBytes: freeBytes,
            swapUsedBytes: swapUsed,
            swapTotalBytes: swapTotal,
            pressureLevel: Int(pressureLevel),
            pressureIndex: pressureIndex,
            processCount: 0,
            appCount: 0,
            unreadableSystemProcessCount: 0,
            reclaimableBytes: 0
        )
    }

    // MARK: - 进程采样与安全分级

    private struct RawProc {
        let pid: pid_t
        let ppid: pid_t
        let uid: uid_t
        let startTimeSec: Int64
        let startTimeUsec: Int32
        let name: String
        let execPath: String
        let memBytes: UInt64
        let cpuPercent: Double
        let bundleId: String
        let bundlePath: String
        let appName: String
        let isRegularApp: Bool
        let isRunningApp: Bool
        let safetyLevel: String

        var identity: ProcessIdentityToken {
            ProcessIdentityToken(
                pid: pid,
                startTimeSec: startTimeSec,
                startTimeUsec: startTimeUsec,
                uid: uid,
                executablePath: execPath
            )
        }
    }

    private func machTimeToNs(_ t: UInt64) -> UInt64 {
        (t &* UInt64(timebase.numer)) / UInt64(timebase.denom)
    }

    private func bundleRootFromExecPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        var built = ""
        for part in parts {
            if part.isEmpty {
                built += "/"
                continue
            }
            built = built == "/" ? "/\(part)" : "\(built)/\(part)"
            if part.hasSuffix(".app") {
                return built
            }
        }
        return ""
    }

    /// MC-03: 收集当前进程及所有祖先链 PID（保护自身与启动父链不被误杀）
    func collectSelfAndAncestorPIDs() -> Set<pid_t> {
        var protected = Set<pid_t>()
        var cur = getpid()
        for _ in 0..<16 {
            if cur <= 1 { break }
            if !protected.insert(cur).inserted { break }
            var bsd = proc_bsdinfo()
            let got = proc_pidinfo(cur, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
            if got == Int32(MemoryLayout<proc_bsdinfo>.size) {
                cur = pid_t(bsd.pbi_ppid)
            } else {
                break
            }
        }
        return protected
    }

    private func isSystemProtectedExecPath(_ execPath: String) -> Bool {
        guard !execPath.isEmpty else { return false }
        if execPath.hasPrefix("/System/Applications/") {
            return false
        }
        return Self.sysProtectedPrefixes.contains { execPath.hasPrefix($0) }
    }

    private func classifySafetyLevel(
        pid: pid_t,
        uid: uid_t,
        currentUID: uid_t,
        protectedSelfPIDs: Set<pid_t>,
        fullExeName: String,
        execPath: String,
        bundleId: String,
        isRegularApp: Bool
    ) -> String {
        if pid <= 1 || protectedSelfPIDs.contains(pid) {
            return "L3"
        }
        // MC-04: 使用完整 executablePath 文件名判定，杜绝 pbi_comm 16 字节截断绕过
        if Self.l3SystemNames.contains(fullExeName) || Self.l3SystemNames.contains(bundleId) {
            return "L3"
        }
        // MC-03: /System/（排除 /System/Applications/）、/usr/libexec/、/sbin/、/usr/sbin/ 下的系统服务（含 WebKit XPC）硬保护
        if isSystemProtectedExecPath(execPath) {
            return "L3"
        }
        if uid != currentUID {
            return "L3"
        }
        if Self.l2DesktopBundles.contains(bundleId) || execPath.hasPrefix("/System/Library/Input Methods/") {
            return "L2"
        }
        if isRegularApp {
            return "L0"
        }
        return "L1"
    }

    private func collectProcesses() -> (procs: [RawProc], unreadableCount: Int) {
        let nowNs = machTimeToNs(mach_absolute_time())
        let currentUID = getuid()
        let protectedSelfPIDs = collectSelfAndAncestorPIDs()

        var runningByPID: [pid_t: NSRunningApplication] = [:]
        let fetchApps = {
            for app in NSWorkspace.shared.runningApplications {
                runningByPID[app.processIdentifier] = app
            }
        }
        if Thread.isMainThread { fetchApps() } else { DispatchQueue.main.sync { fetchApps() } }

        // MC-01: proc_listallpids 返回值是 PID 个数（不是字节数！），修复误除以 stride 丢弃 75% 进程的缺陷
        let estimated = proc_listallpids(nil, 0)
        let capacity = max(Int(estimated) + 128, 1024)
        var pids = [pid_t](repeating: 0, count: capacity)
        let pidsCount = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        let count = pidsCount > 0 ? min(Int(pidsCount), capacity) : 0

        var bsdMap: [pid_t: proc_bsdinfo] = [:]
        bsdMap.reserveCapacity(count)
        var unreadableCount = 0

        for i in 0..<count {
            let pid = pids[i]
            if pid < 0 { continue }
            var bsd = proc_bsdinfo()
            let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
            if got == Int32(MemoryLayout<proc_bsdinfo>.size) {
                bsdMap[pid] = bsd
            } else {
                var shortInfo = proc_bsdshortinfo()
                let sGot = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &shortInfo, Int32(MemoryLayout<proc_bsdshortinfo>.size))
                if sGot == Int32(MemoryLayout<proc_bsdshortinfo>.size) {
                    var synth = proc_bsdinfo()
                    synth.pbi_pid = shortInfo.pbsi_pid
                    synth.pbi_ppid = shortInfo.pbsi_ppid
                    synth.pbi_uid = shortInfo.pbsi_uid
                    synth.pbi_comm = shortInfo.pbsi_comm
                    bsdMap[pid] = synth
                } else {
                    unreadableCount += 1
                }
            }
        }

        // MC-08: 路径缓冲区扩至 4096 B（MAXPATHLEN * 4）
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var rawProcs: [RawProc] = []
        rawProcs.reserveCapacity(count)
        var seenPIDs = Set<pid_t>()
        seenPIDs.reserveCapacity(count)
        var nextCPU: [pid_t: (ns: UInt64, at: UInt64)] = [:]
        nextCPU.reserveCapacity(count)

        var appByBundlePath: [String: NSRunningApplication] = [:]
        for (_, ra) in runningByPID {
            if let bp = ra.bundleURL?.path, !bp.isEmpty {
                appByBundlePath[bp] = ra
            }
        }

        lock.lock()
        let prevCPUCopy = prevCPU
        lock.unlock()

        for i in 0..<count {
            let pid = pids[i]
            if pid < 0 { continue }
            guard let bsd = bsdMap[pid] else { continue }
            seenPIDs.insert(pid)

            autoreleasepool {
                var rusage = rusage_info_v4()
                let rOk = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                        proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr)
                    }
                }
                var memBytes: UInt64 = (rOk == 0) ? rusage.ri_phys_footprint : 0
                var cpuNs: UInt64 = (rOk == 0) ? machTimeToNs(rusage.ri_user_time + rusage.ri_system_time) : 0
                if rOk != 0 || memBytes == 0 {
                    var taskInfo = proc_taskinfo()
                    let tGot = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, Int32(MemoryLayout<proc_taskinfo>.size))
                    if tGot == Int32(MemoryLayout<proc_taskinfo>.size) {
                        if memBytes == 0 {
                            memBytes = UInt64(taskInfo.pti_resident_size)
                        }
                        if rOk != 0 {
                            cpuNs = machTimeToNs(taskInfo.pti_total_user + taskInfo.pti_total_system)
                        }
                    }
                }
                nextCPU[pid] = (cpuNs, nowNs)

                var cpuPercent = 0.0
                if let prev = prevCPUCopy[pid], nowNs > prev.at, cpuNs >= prev.ns {
                    let dCpu = Double(cpuNs - prev.ns)
                    let dWall = Double(nowNs - prev.at)
                    cpuPercent = min(999.0, (dCpu / dWall) * 100.0)
                }

                let commName = withUnsafePointer(to: bsd.pbi_comm) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
                        String(cString: $0)
                    }
                }
                var execPath = ""
                let pLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                if pLen > 0 {
                    execPath = String(cString: pathBuf)
                }
                let exeBase = execPath.isEmpty ? commName : URL(fileURLWithPath: execPath).lastPathComponent
                let procName = exeBase.isEmpty ? (commName.isEmpty ? "pid-\(pid)" : commName) : exeBase

                var app = runningByPID[pid]
                if app == nil {
                    var cur = pid_t(bsd.pbi_ppid)
                    for _ in 0..<4 {
                        if cur <= 1 { break }
                        if let parentApp = runningByPID[cur] {
                            app = parentApp
                            break
                        }
                        if let pBsd = bsdMap[cur] {
                            cur = pid_t(pBsd.pbi_ppid)
                        } else {
                            break
                        }
                    }
                }
                let fallbackBundlePath = bundleRootFromExecPath(execPath)
                if app == nil && !fallbackBundlePath.isEmpty {
                    app = appByBundlePath[fallbackBundlePath]
                }

                let bundleId = app?.bundleIdentifier ?? ""
                let bundlePath = app?.bundleURL?.path ?? fallbackBundlePath
                let fallbackAppName = fallbackBundlePath.isEmpty ? procName : URL(fileURLWithPath: fallbackBundlePath).deletingPathExtension().lastPathComponent
                let appName = app?.localizedName ?? fallbackAppName
                let isDirectRegular = (runningByPID[pid]?.activationPolicy == .regular)
                let isRunning = (runningByPID[pid] != nil)

                let level = classifySafetyLevel(
                    pid: pid,
                    uid: bsd.pbi_uid,
                    currentUID: currentUID,
                    protectedSelfPIDs: protectedSelfPIDs,
                    fullExeName: procName,
                    execPath: execPath,
                    bundleId: bundleId,
                    isRegularApp: isDirectRegular && !protectedSelfPIDs.contains(pid)
                )

                rawProcs.append(RawProc(
                    pid: pid,
                    ppid: pid_t(bsd.pbi_ppid),
                    uid: bsd.pbi_uid,
                    startTimeSec: Int64(bsd.pbi_start_tvsec),
                    startTimeUsec: Int32(bsd.pbi_start_tvusec),
                    name: procName,
                    execPath: execPath,
                    memBytes: memBytes,
                    cpuPercent: cpuPercent,
                    bundleId: bundleId,
                    bundlePath: bundlePath,
                    appName: appName,
                    isRegularApp: isDirectRegular,
                    isRunningApp: isRunning,
                    safetyLevel: level
                ))
            }
        }

        // 兜底补齐：确保 NSWorkspace.runningApplications 中的活跃应用全部覆盖
        for (pid, app) in runningByPID where !app.isTerminated && !seenPIDs.contains(pid) {
            let bundlePath = app.bundleURL?.path ?? ""
            let bundleId = app.bundleIdentifier ?? ""
            let appName = app.localizedName ?? (bundlePath.isEmpty ? "pid-\(pid)" : URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent)
            let execPath = app.executableURL?.path ?? bundlePath
            let level = classifySafetyLevel(
                pid: pid,
                uid: currentUID,
                currentUID: currentUID,
                protectedSelfPIDs: protectedSelfPIDs,
                fullExeName: appName,
                execPath: execPath,
                bundleId: bundleId,
                isRegularApp: app.activationPolicy == .regular && !protectedSelfPIDs.contains(pid)
            )
            rawProcs.append(RawProc(
                pid: pid,
                ppid: 1,
                uid: currentUID,
                startTimeSec: 0,
                startTimeUsec: 0,
                name: appName,
                execPath: execPath,
                memBytes: readFootprint(pid: pid),
                cpuPercent: 0,
                bundleId: bundleId,
                bundlePath: bundlePath,
                appName: appName,
                isRegularApp: app.activationPolicy == .regular,
                isRunningApp: true,
                safetyLevel: level
            ))
        }

        lock.lock()
        prevCPU = nextCPU
        lock.unlock()

        return (rawProcs, unreadableCount)
    }

    // MARK: - 对外快照与操作接口

    func systemSkeleton() -> [String: Any] {
        let sys = readSystemSummary()
        return [
            "phase": "skeleton",
            "totalBytes": sys.totalBytes,
            "appBytes": sys.appBytes,
            "wiredBytes": sys.wiredBytes,
            "compressedBytes": sys.compressedBytes,
            "usedBytes": sys.usedBytes,
            "cachedBytes": sys.cachedBytes,
            "freeBytes": sys.freeBytes,
            "swapUsedBytes": sys.swapUsedBytes,
            "swapTotalBytes": sys.swapTotalBytes,
            "pressureLevel": sys.pressureLevel,
            "pressureIndex": sys.pressureIndex
        ]
    }

    func captureSnapshot(mode: String = "all", topLimit: Int = 120) -> MemorySnapshotPayload {
        let sys = readSystemSummary()
        let (procs, unreadableCount) = collectProcesses()
        let activeProcs = procs.filter { $0.memBytes > 0 || $0.isRunningApp || $0.safetyLevel == "L3" }

        let processList: [ProcessMemoryItem]
        if mode == "apps" {
            processList = []
        } else {
            processList = activeProcs
                .sorted { $0.memBytes > $1.memBytes }
                .prefix(max(120, topLimit))
                .map { p in
                    ProcessMemoryItem(
                        pid: p.pid,
                        ppid: p.ppid,
                        name: p.name,
                        appName: p.appName,
                        bundleId: p.bundleId,
                        bundlePath: p.bundlePath,
                        iconPath: p.bundlePath,
                        execPath: p.execPath,
                        memBytes: p.memBytes,
                        cpu: (p.cpuPercent * 10).rounded() / 10,
                        level: p.safetyLevel,
                        identity: p.identity
                    )
                }
        }

        var groupMap: [String: [RawProc]] = [:]
        for p in activeProcs {
            let key: String
            if !p.bundlePath.isEmpty {
                key = "bundle:" + p.bundlePath
            } else if !p.bundleId.isEmpty {
                key = "bid:" + p.bundleId
            } else {
                key = "pid:\(p.pid)"
            }
            groupMap[key, default: []].append(p)
        }

        var appGroups: [AppMemoryGroup] = []
        if mode != "procs" {
            appGroups.reserveCapacity(groupMap.count)
            for (key, members) in groupMap {
                let sortedMembers = members.sorted { lhs, rhs in
                    if lhs.isRegularApp != rhs.isRegularApp { return lhs.isRegularApp }
                    return lhs.memBytes > rhs.memBytes
                }
                guard let leader = sortedMembers.first else { continue }
                let totalMem = members.reduce(UInt64(0)) { $0 + $1.memBytes }
                let totalCPU = members.reduce(0.0) { $0 + $1.cpuPercent }

                let levels = Set(members.map { $0.safetyLevel })
                let groupLevel: String
                if levels.contains("L3") { groupLevel = "L3" }
                else if levels.contains("L2") { groupLevel = "L2" }
                else if levels.contains("L0") { groupLevel = "L0" }
                else { groupLevel = "L1" }

                let children: [ProcessMemoryItem] = sortedMembers.dropFirst().map { c in
                    ProcessMemoryItem(
                        pid: c.pid,
                        ppid: c.ppid,
                        name: c.name,
                        appName: c.appName,
                        bundleId: c.bundleId,
                        bundlePath: c.bundlePath,
                        iconPath: c.bundlePath,
                        execPath: c.execPath,
                        memBytes: c.memBytes,
                        cpu: (c.cpuPercent * 10).rounded() / 10,
                        level: c.safetyLevel,
                        identity: c.identity
                    )
                }

                appGroups.append(AppMemoryGroup(
                    key: key,
                    pid: leader.pid,
                    name: leader.appName.isEmpty ? leader.name : leader.appName,
                    procName: leader.name,
                    bundleId: leader.bundleId,
                    bundlePath: leader.bundlePath,
                    iconPath: leader.bundlePath,
                    execPath: leader.execPath,
                    memBytes: totalMem,
                    cpu: (totalCPU * 10).rounded() / 10,
                    level: groupLevel,
                    processCount: members.count,
                    leaderIdentity: leader.identity,
                    children: children
                ))
            }
            appGroups.sort { $0.memBytes > $1.memBytes }
        }

        let reclaimableBytes = procs
            .filter { $0.safetyLevel == "L1" && $0.memBytes >= 350 * 1024 * 1024 }
            .reduce(UInt64(0)) { $0 + $1.memBytes }

        return MemorySnapshotPayload(
            totalBytes: sys.totalBytes,
            appBytes: sys.appBytes,
            wiredBytes: sys.wiredBytes,
            compressedBytes: sys.compressedBytes,
            usedBytes: sys.usedBytes,
            cachedBytes: sys.cachedBytes,
            freeBytes: sys.freeBytes,
            swapUsedBytes: sys.swapUsedBytes,
            swapTotalBytes: sys.swapTotalBytes,
            pressureLevel: sys.pressureLevel,
            pressureIndex: sys.pressureIndex,
            processCount: procs.count,
            appCount: groupMap.count,
            unreadableSystemProcessCount: unreadableCount,
            reclaimableBytes: reclaimableBytes,
            apps: appGroups,
            processes: processList
        )
    }

    // MARK: - 安全校验与终止（MC-05 / MC-06 / MC-07）

    func evaluateSafetyAndEligibility(
        pid: pid_t,
        expectedIdentity: ProcessIdentityToken? = nil
    ) -> (allowed: Bool, level: String, name: String, isGUIApp: Bool, reason: String?) {
        let protectedSelf = collectSelfAndAncestorPIDs()
        if pid <= 1 || protectedSelf.contains(pid) {
            return (false, "L3", "受保护核心进程", false, "self_or_kernel_protected")
        }

        var bsd = proc_bsdinfo()
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard got == Int32(MemoryLayout<proc_bsdinfo>.size) else {
            return (false, "L3", "进程已不存在", false, "not_found")
        }

        let comm = withUnsafePointer(to: bsd.pbi_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var execPath = ""
        if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            execPath = String(cString: pathBuf)
        }
        let fullExeName = execPath.isEmpty ? comm : URL(fileURLWithPath: execPath).lastPathComponent

        // MC-05: 验证 ProcessIdentityToken 防 PID 复用误杀
        if let exp = expectedIdentity {
            if exp.pid != pid || exp.uid != bsd.pbi_uid {
                return (false, "L3", fullExeName, false, "pid_reused")
            }
            if exp.startTimeSec > 0 && (Int64(bsd.pbi_start_tvsec) != exp.startTimeSec || Int32(bsd.pbi_start_tvusec) != exp.startTimeUsec) {
                return (false, "L3", fullExeName, false, "pid_reused")
            }
            if !exp.executablePath.isEmpty && !execPath.isEmpty && exp.executablePath != execPath {
                return (false, "L3", fullExeName, false, "pid_reused")
            }
        }

        var bundleId = ""
        var isRegular = false
        var hasRunningApp = false
        let fetchApp = {
            if let app = NSRunningApplication(processIdentifier: pid) {
                hasRunningApp = true
                bundleId = app.bundleIdentifier ?? ""
                isRegular = app.activationPolicy == .regular
            }
        }
        if Thread.isMainThread { fetchApp() } else { DispatchQueue.main.sync { fetchApp() } }

        let level = classifySafetyLevel(
            pid: pid,
            uid: bsd.pbi_uid,
            currentUID: getuid(),
            protectedSelfPIDs: protectedSelf,
            fullExeName: fullExeName,
            execPath: execPath,
            bundleId: bundleId,
            isRegularApp: isRegular
        )
        return (level != "L3", level, fullExeName, hasRunningApp && isRegular, nil)
    }

    private func readFootprint(pid: pid_t) -> UInt64 {
        var rusage = rusage_info_v4()
        let rOk = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr)
            }
        }
        return rOk == 0 ? rusage.ri_phys_footprint : 0
    }

    func terminateTarget(
        pid: Int32,
        mode: String,
        expectedIdentity: ProcessIdentityToken? = nil
    ) -> ProcessTerminateResult {
        opLock.lock()
        defer { opLock.unlock() }

        let p = pid_t(pid)
        let check = evaluateSafetyAndEligibility(pid: p, expectedIdentity: expectedIdentity)
        if check.reason == "pid_reused" {
            return ProcessTerminateResult(ok: false, freedBytes: 0, reason: "pid_reused", error: "目标进程已变更（PID 复用保护），已中止操作")
        }
        guard check.allowed else {
            return ProcessTerminateResult(ok: false, freedBytes: 0, reason: check.reason ?? "protected", error: "安全防火墙已拦截：\(check.name) 属于 \(check.level) 系统红线进程，禁止终止")
        }
        if check.level == "L2" && mode == "force" {
            return ProcessTerminateResult(ok: false, freedBytes: 0, reason: "l2_force_forbidden", error: "L2 桌面关键组件禁止强制结束（SIGKILL）")
        }

        let footprint = readFootprint(pid: p)
        var terminated = false

        if check.isGUIApp {
            // MC-06: GUI 应用仅走 NSRunningApplication.terminate() / forceTerminate()，失败绝不静默回退 kill(SIGTERM)
            let runAppAction = {
                if let app = NSRunningApplication(processIdentifier: p) {
                    terminated = (mode == "force") ? app.forceTerminate() : app.terminate()
                }
            }
            if Thread.isMainThread { runAppAction() } else { DispatchQueue.main.sync { runAppAction() } }
            if !terminated {
                return ProcessTerminateResult(ok: false, freedBytes: 0, reason: "gui_terminate_declined", error: "应用取消了退出请求（可能存在未保存文档）")
            }
        } else {
            let sig: Int32 = (mode == "force") ? SIGKILL : SIGTERM
            terminated = (kill(p, sig) == 0)
            if !terminated {
                let errStr = String(cString: strerror(errno))
                return ProcessTerminateResult(ok: false, freedBytes: 0, reason: "kill_failed", error: "终止失败（\(errStr)）")
            }
        }

        return ProcessTerminateResult(ok: true, freedBytes: footprint, reason: nil, error: nil)
    }

    func batchGracefulQuit(
        targets: [(pid: Int32, identity: ProcessIdentityToken?)],
        mode: String = "graceful"
    ) -> BatchCleanMemoryResult {
        var terminatedCount = 0
        var freedBytes: UInt64 = 0
        var skipped: [String] = []

        for t in targets {
            let check = evaluateSafetyAndEligibility(pid: pid_t(t.pid), expectedIdentity: t.identity)
            if !check.allowed || check.level == "L2" {
                skipped.append("\(check.name)(\(check.level))")
                continue
            }
            let res = terminateTarget(pid: t.pid, mode: mode, expectedIdentity: t.identity)
            if res.ok {
                terminatedCount += 1
                freedBytes += res.freedBytes
            } else if let r = res.reason {
                skipped.append("\(check.name)(\(r))")
            }
        }

        return BatchCleanMemoryResult(
            ok: true,
            terminatedCount: terminatedCount,
            freedBytes: freedBytes,
            skippedProtected: skipped
        )
    }
}
