import Foundation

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

    /// 同步执行任意绝对路径工具（默认注入 UTF-8 本地化环境）
    func run(
        _ executable: String,
        _ args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 30
    ) throws -> CommandOutput {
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

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = group.wait(timeout: .now() + 3)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()
            throw ProcessRunnerError.timeout("\(executable) " + args.joined(separator: " "))
        }

        proc.waitUntilExit()

        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        return CommandOutput(status: proc.terminationStatus, stdout: out, stderr: err)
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

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { return }
            bufferLock.lock()
            buffer.append(chunk)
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
            self.streamLock.lock()
            self.activeStreams.removeValue(forKey: process.processIdentifier)
            self.streamLock.unlock()
            pipe.fileHandleForReading.readabilityHandler = nil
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
            onLine("启动失败：\(error.localizedDescription)")
            completion(1)
            return
        }

        streamLock.lock()
        activeStreams[proc.processIdentifier] = proc
        streamLock.unlock()

        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if proc.isRunning {
                onLine("执行超过 \(Int(timeout)) 秒，已终止")
                proc.terminate()
            }
        }
    }

    /// 终止所有登记中的流式进程（先杀子进程再杀父进程，3 秒未退升级 SIGKILL）
    func cancelActiveStreams() {
        streamLock.lock()
        let procs = Array(activeStreams.values)
        streamLock.unlock()
        guard !procs.isEmpty else { return }

        for proc in procs {
            let pid = proc.processIdentifier
            _ = try? run("/usr/bin/pkill", ["-TERM", "-P", String(pid)], timeout: 10)
            kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && !procs.allSatisfy({ !$0.isRunning }) {
            Thread.sleep(forTimeInterval: 0.1)
        }

        for proc in procs where proc.isRunning {
            let pid = proc.processIdentifier
            _ = try? run("/usr/bin/pkill", ["-KILL", "-P", String(pid)], timeout: 10)
            kill(pid, SIGKILL)
        }
    }
}
