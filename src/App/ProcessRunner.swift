import Foundation
import Darwin

/// 原始二进制命令执行结果（避免 JSON 大输出先转 String 再转 Data 的双份内存拷贝）
struct ProcessRawOutput {
    let status: Int32
    let stdout: Data
    let stderr: Data
    var succeeded: Bool { status == 0 }
}

/// 外部命令执行结果
struct CommandOutput {
    let status: Int32
    let stdout: String
    let stderr: String

    var combined: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var succeeded: Bool { status == 0 }
}

enum ProcessRunnerError: LocalizedError {
    case executableNotFound(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .executableNotFound(let path):
            return "找不到系统工具：\(path)"
        case .timeout(let cmd):
            return "命令执行超时：\(cmd)"
        }
    }
}

/// 底层公共进程执行器：统一封装「绝对路径 + 参数数组」的同步与流式子进程调用（不经过 shell，防注入）
final class ProcessRunner {

    static let shared = ProcessRunner()

    private let streamLock = NSLock()
    private var activeStreams: [Int32: Process] = [:]

    private init() {}

    var hasActiveStream: Bool {
        streamLock.lock()
        defer { streamLock.unlock() }
        return !activeStreams.isEmpty
    }

    func baseEnvironmentForTools() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    func runTool(_ executable: String, _ args: [String], timeout: TimeInterval = 120) throws -> CommandOutput {
        return try run(executable, args, timeout: timeout)
    }

    func streamTool(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval = 900,
        environment: [String: String]? = nil,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        stream(executable, args, timeout: timeout, environment: environment, onLine: onLine, completion: completion)
    }

    /// 同步执行任意绝对路径工具并返回原始 Data（带输出上限防 OOM：stdout 64MB / stderr 8MB）
    func runData(
        _ executable: String,
        _ args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 30,
        maxOutputBytes: Int = 64 * 1024 * 1024
    ) throws -> ProcessRawOutput {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ProcessRunnerError.executableNotFound(executable)
        }
        var env = environment ?? ProcessInfo.processInfo.environment
        if env["LC_ALL"] == nil { env["LC_ALL"] = "en_US.UTF-8" }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()

        func readBounded(_ handle: FileHandle, limit: Int) -> Data {
            var acc = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                let remain = limit - acc.count
                if remain > 0 {
                    acc.append(chunk.prefix(remain))
                }
            }
            try? handle.close()
            return acc
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = readBounded(outPipe.fileHandleForReading, limit: maxOutputBytes)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = readBounded(errPipe.fileHandleForReading, limit: 8 * 1024 * 1024)
            group.leave()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            terminateProcessTree(pid: proc.processIdentifier)
            _ = group.wait(timeout: .now() + 3)
            proc.waitUntilExit()
            throw ProcessRunnerError.timeout("\(executable) " + args.joined(separator: " "))
        }

        proc.waitUntilExit()
        return ProcessRawOutput(status: proc.terminationStatus, stdout: outData, stderr: errData)
    }

    /// 同步执行任意绝对路径工具（默认注入 UTF-8 本地化环境）
    func run(
        _ executable: String,
        _ args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 30
    ) throws -> CommandOutput {
        let raw = try runData(executable, args, environment: environment, timeout: timeout)
        let out = String(data: raw.stdout, encoding: .utf8) ?? ""
        let err = String(data: raw.stderr, encoding: .utf8) ?? ""
        return CommandOutput(status: raw.status, stdout: out, stderr: err)
    }

    /// 通用流式执行（任意绝对路径工具），按行实时回调输出
    func stream(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval = 900,
        environment: [String: String]? = nil,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            onLine("错误：找不到可执行文件 \(executable)")
            completion(127)
            return
        }

        var env = environment ?? ProcessInfo.processInfo.environment
        if env["LC_ALL"] == nil { env["LC_ALL"] = "en_US.UTF-8" }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        var buffer = Data()
        let bufferLock = NSLock()
        let maxBufferBytes = 8 * 1024 * 1024

        var timeoutWork: DispatchWorkItem?

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
                return
            }
            bufferLock.lock()
            if buffer.count < maxBufferBytes {
                buffer.append(chunk.prefix(maxBufferBytes - buffer.count))
            }
            var lines: [String] = []
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newlineIndex]
                buffer.removeSubrange(buffer.startIndex...newlineIndex)
                if let line = String(data: lineData, encoding: .utf8) {
                    lines.append(line)
                }
            }
            bufferLock.unlock()
            for line in lines where !line.isEmpty {
                onLine(line)
            }
        }

        proc.terminationHandler = { process in
            timeoutWork?.cancel()
            self.streamLock.lock()
            self.activeStreams.removeValue(forKey: process.processIdentifier)
            self.streamLock.unlock()
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            bufferLock.lock()
            let remainder = buffer
            buffer.removeAll()
            bufferLock.unlock()
            if !remainder.isEmpty, let tail = String(data: remainder, encoding: .utf8) {
                for line in tail.split(separator: "\n") where !line.isEmpty {
                    onLine(String(line))
                }
            }
            completion(process.terminationStatus)
        }

        do {
            try proc.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            onLine("启动失败：\(error.localizedDescription)")
            completion(1)
            return
        }

        streamLock.lock()
        activeStreams[proc.processIdentifier] = proc
        streamLock.unlock()

        let work = DispatchWorkItem { [weak self] in
            if proc.isRunning {
                onLine("执行超过 \(Int(timeout)) 秒，已终止")
                self?.terminateProcessTree(pid: proc.processIdentifier)
            }
        }
        timeoutWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func listDirectChildPIDs(of pid: Int32) -> [Int32] {
        let est = proc_listchildpids(pid, nil, 0)
        let cap = max(Int(est) + 16, 32)
        var buf = [pid_t](repeating: 0, count: cap)
        let count = proc_listchildpids(pid, &buf, Int32(cap * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return Array(buf.prefix(Int(count))).filter { $0 > 1 }
    }

    private func collectDescendantPIDs(rootPid: Int32, maxDepth: Int = 4) -> [Int32] {
        var result: [Int32] = []
        var visited = Set<Int32>([rootPid])
        var frontier: [(pid: Int32, depth: Int)] = [(rootPid, 0)]
        while let cur = frontier.popLast() {
            guard cur.depth < maxDepth else { continue }
            for child in listDirectChildPIDs(of: cur.pid) {
                if visited.insert(child).inserted {
                    result.append(child)
                    frontier.append((child, cur.depth + 1))
                }
            }
        }
        return result
    }

    func terminateProcessTree(pid: Int32) {
        guard pid > 1 else { return }
        let descendants = collectDescendantPIDs(rootPid: pid, maxDepth: 4)
        for d in descendants.reversed() { kill(d, SIGTERM) }
        kill(pid, SIGTERM)

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { break }
            Thread.sleep(forTimeInterval: 0.1)
        }

        for d in descendants.reversed() { kill(d, SIGKILL) }
        kill(pid, SIGKILL)
    }

    func cancelAllStreams() {
        cancelActiveStreams()
    }

    /// 终止所有登记中的流式进程（基于 proc_listchildpids 递归杀子进程树，2.5 秒未退升级 SIGKILL）
    func cancelActiveStreams() {
        streamLock.lock()
        let procs = Array(activeStreams.values)
        streamLock.unlock()
        guard !procs.isEmpty else { return }

        for proc in procs where proc.isRunning {
            terminateProcessTree(pid: proc.processIdentifier)
        }
    }
}
