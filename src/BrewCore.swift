import Foundation

/// 命令执行结果
struct CommandOutput {
    let status: Int32
    let stdout: String
    let stderr: String

    var combined: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var succeeded: Bool { status == 0 }
}

enum BrewError: LocalizedError {
    case notInstalled
    case timeout(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "未找到 Homebrew，请先安装 Homebrew 后重试"
        case .timeout(let cmd):
            return "命令执行超时：\(cmd)"
        case .failed(let msg):
            return msg
        }
    }
}

/// Homebrew 调用层：只做「绝对路径 + 参数数组」调用，不经过 shell，避免注入。
final class BrewCore {
    static let shared = BrewCore()

    let brewPath: String

    private var cachedPrefix: String?

    private init() {
        let candidates = [
            "/opt/homebrew/bin/brew",
            "/usr/local/bin/brew",
            "/home/linuxbrew/.linuxbrew/bin/brew"
        ]
        brewPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
    }

    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: brewPath)
    }

    /// 由 brew 可执行文件路径直接推导的 prefix，避免初始化时递归调用
    private var derivedPrefix: String {
        URL(fileURLWithPath: brewPath).deletingLastPathComponent().deletingLastPathComponent().path
    }

    /// HOMEBREW_PREFIX，首次调用时解析并缓存
    var prefix: String {
        if let cachedPrefix { return cachedPrefix }
        let resolved = (try? run(["--prefix"], timeout: 20))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (resolved?.isEmpty == false) ? resolved! : "/opt/homebrew"
        cachedPrefix = value
        return value
    }

    var cellar: String { prefix + "/Cellar" }
    var caskroom: String { prefix + "/Caskroom" }
    var cacheDir: String {
        if let custom = ProcessInfo.processInfo.environment["HOMEBREW_CACHE"], !custom.isEmpty {
            return URL(fileURLWithPath: custom).standardizedFileURL.path
        }
        return NSHomeDirectory() + "/Library/Caches/Homebrew"
    }

    var downloadsCacheDir: String {
        cacheDir + "/downloads"
    }

    /// GUI 应用启动时 PATH 极简，必须显式补全，否则 brew 内部的 git/curl 找不到。
    private func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let binDir = (brewPath as NSString).deletingLastPathComponent
        let base = derivedPrefix
        env["PATH"] = [
            binDir,
            base + "/sbin",
            base + "/bin",
            "/usr/local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
        env["HOMEBREW_NO_AUTOREMOVE"] = "1"
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    func run(_ args: [String], timeout: TimeInterval = 120) throws -> CommandOutput {
        guard isInstalled else { throw BrewError.notInstalled }
        return try execute(brewPath, args, environment: baseEnvironment(), timeout: timeout)
    }

    /// 供其他模块（NpmCore 等）调用 streamTool 用的基础环境
    func baseEnvironmentForTools() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    /// 执行系统工具（如 /usr/sbin/pkgutil）。
    /// 同样只接受绝对路径 + 参数数组，不经过 shell。
    func runTool(_ executable: String, _ args: [String], timeout: TimeInterval = 120) throws -> CommandOutput {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw BrewError.failed("找不到系统工具：\(executable)")
        }
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return try execute(executable, args, environment: env, timeout: timeout)
    }

    private func execute(
        _ executable: String,
        _ args: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> CommandOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = environment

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

        let waitResult = group.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            proc.terminate()
            _ = group.wait(timeout: .now() + 3)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()
            throw BrewError.timeout("\(executable) " + args.joined(separator: " "))
        }

        proc.waitUntilExit()

        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        return CommandOutput(status: proc.terminationStatus, stdout: out, stderr: err)
    }

    /// 流式执行 brew：按行回调，用于卸载/清理/升级时实时展示 brew 原始输出。
    /// extraEnvironment 用于注入 SUDO_ASKPASS 等非交互提权变量。
    func stream(
        _ args: [String],
        timeout: TimeInterval = 900,
        extraEnvironment: [String: String] = [:],
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard isInstalled else {
            onLine("错误：未找到 Homebrew")
            completion(127)
            return
        }

        var environment = baseEnvironment()
        for (key, value) in extraEnvironment {
            environment[key] = value
        }

        streamTool(brewPath, args, timeout: timeout, environment: environment,
                   onLine: onLine, completion: completion)
    }

    /// 通用流式执行（任意绝对路径工具，如 python -m pip），不走 shell
    func streamTool(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval,
        environment: [String: String],
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            onLine("错误：找不到可执行文件 \(executable)")
            completion(127)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = environment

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

        // 兜底超时保护
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if proc.isRunning {
                onLine("执行超过 \(Int(timeout)) 秒，已终止")
                proc.terminate()
            }
        }
    }

    // MARK: - 活动进程登记（供取消）

    private var streamLock = NSLock()
    private var activeStreams: [Int32: Process] = [:]

    var hasActiveStream: Bool {
        streamLock.lock()
        defer { streamLock.unlock() }
        return !activeStreams.isEmpty
    }

    /// 终止所有登记中的流式进程。
    /// 先杀子进程（curl 等下载器）再杀父进程，避免父进程死后子进程被重挂到 launchd 成为孤儿；
    /// 3 秒未退升级为 KILL。未完成的下载（*.incomplete）保留，brew 下次升级断点续传。
    func cancelActiveStreams() {
        streamLock.lock()
        let procs = Array(activeStreams.values)
        streamLock.unlock()
        guard !procs.isEmpty else { return }

        for proc in procs {
            let pid = proc.processIdentifier
            _ = try? runTool("/usr/bin/pkill", ["-TERM", "-P", String(pid)], timeout: 10)
            kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && !procs.allSatisfy({ !$0.isRunning }) {
            Thread.sleep(forTimeInterval: 0.1)
        }

        for proc in procs where proc.isRunning {
            let pid = proc.processIdentifier
            _ = try? runTool("/usr/bin/pkill", ["-KILL", "-P", String(pid)], timeout: 10)
            kill(pid, SIGKILL)
        }
    }
}