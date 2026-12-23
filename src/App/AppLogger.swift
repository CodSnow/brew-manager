import Foundation

/// 轻量级本地运行日志（写入 ~/Library/Logs/BrewManager/app.log，单文件上限 5 MB 自动轮转，零内存驻留）
final class AppLogger {
    static let shared = AppLogger()

    private let queue = DispatchQueue(label: "com.brewmanager.applogger", qos: .utility)
    private let maxFileBytes: UInt64 = 5 * 1024 * 1024
    private let logURL: URL
    private let backupURL: URL
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var logFilePath: String { logURL.path }

    private init() {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/BrewManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logURL = dir.appendingPathComponent("app.log")
        self.backupURL = dir.appendingPathComponent("app.log.1")
    }

    func info(_ category: String, _ message: String) {
        write(level: "INFO", category: category, message: message)
    }

    func warn(_ category: String, _ message: String) {
        write(level: "WARN", category: category, message: message)
    }

    func error(_ category: String, _ message: String) {
        write(level: "ERROR", category: category, message: message)
    }

    private func write(level: String, category: String, message: String) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] [\(level)] [\(category)] \(message)\n"
        queue.async { [weak self] in
            guard let self, let data = line.data(using: .utf8) else { return }
            self.rotateIfNeeded()
            if !FileManager.default.fileExists(atPath: self.logURL.path) {
                try? data.write(to: self.logURL, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: self.logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64,
              size >= maxFileBytes else {
            return
        }
        try? FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.moveItem(at: logURL, to: backupURL)
    }
}
