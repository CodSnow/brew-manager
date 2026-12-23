import Foundation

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

    private let prefixLock = NSLock()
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

    /// HOMEBREW_PREFIX，首次调用时解析并缓存（线程安全）
    var prefix: String {
        prefixLock.lock()
        if let cachedPrefix {
            prefixLock.unlock()
            return cachedPrefix
        }
        prefixLock.unlock()
        let resolved = (try? run(["--prefix"], timeout: 20))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (resolved?.isEmpty == false) ? resolved! : "/opt/homebrew"
        prefixLock.lock()
        cachedPrefix = value
        prefixLock.unlock()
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
    func baseEnvironment() -> [String: String] {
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
        return try ProcessRunner.shared.run(brewPath, args, environment: baseEnvironment(), timeout: timeout)
    }

    func runData(_ args: [String], timeout: TimeInterval = 120) throws -> ProcessRawOutput {
        guard isInstalled else { throw BrewError.notInstalled }
        return try ProcessRunner.shared.runData(brewPath, args, environment: baseEnvironment(), timeout: timeout)
    }

    /// 供其他模块调用的基础环境（委托 ProcessRunner.shared）
    func baseEnvironmentForTools() -> [String: String] {
        return ProcessRunner.shared.baseEnvironmentForTools()
    }

    /// 执行系统工具（委托 ProcessRunner.shared）
    func runTool(_ executable: String, _ args: [String], timeout: TimeInterval = 120) throws -> CommandOutput {
        return try ProcessRunner.shared.runTool(executable, args, timeout: timeout)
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

        ProcessRunner.shared.streamTool(brewPath, args, timeout: timeout, environment: environment,
                                        onLine: onLine, completion: completion)
    }

    /// 通用流式执行（委托 ProcessRunner.shared）
    func streamTool(
        _ executable: String,
        _ args: [String],
        timeout: TimeInterval,
        environment: [String: String],
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        ProcessRunner.shared.streamTool(executable, args, timeout: timeout, environment: environment,
                                        onLine: onLine, completion: completion)
    }

    var hasActiveStream: Bool { ProcessRunner.shared.hasActiveStream }

    func cancelActiveStreams() {
        ProcessRunner.shared.cancelActiveStreams()
    }
}