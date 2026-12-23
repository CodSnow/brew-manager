import Foundation

/// 统一提权与安全 Shell 转义服务：收紧 askpass 临时脚本权限至 0o700，统一走 ProcessRunner
enum PrivilegeElevationService {

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func runAdminShell(_ script: String, timeout: TimeInterval = 120) -> CommandOutput? {
        let escaped = escapeAppleScriptString(script)
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return try? ProcessRunner.shared.runTool("/usr/bin/osascript", ["-e", appleScript], timeout: timeout)
    }

    static func makeAdminTrashCommand(path: String, trashDir: String, uid: uid_t, gid: gid_t) -> String {
        let clean = PathSafetyFirewall.lexicalCleanPath(path)
        let base = (clean as NSString).lastPathComponent
        let dest = (trashDir as NSString).appendingPathComponent(base)
        return "if [ -e \(shellQuote(clean)) ] || [ -L \(shellQuote(clean)) ]; then mv \(shellQuote(clean)) \(shellQuote(dest)) && chown -RP \(uid):\(gid) \(shellQuote(dest)) 2>/dev/null || true; fi"
    }

    static func runBrewWithAskpass(
        args: [String],
        promptTitle: String,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        let tmpDir = FileManager.default.temporaryDirectory
        let askpassURL = tmpDir.appendingPathComponent("bm-askpass-\(UUID().uuidString).sh")
        let escapedTitle = escapeAppleScriptString(promptTitle)
        let script = """
        #!/bin/sh
        /usr/bin/osascript -e 'Tell application "System Events" to display dialog "\(escapedTitle)" default answer "" with hidden answer' -e 'text returned of result' 2>/dev/null
        """
        do {
            try script.write(to: askpassURL, atomically: true, encoding: .utf8)
            // 严格收紧临时脚本权限为 0o700（仅当前用户可读可执行）
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpassURL.path)
        } catch {
            onLine("创建提权脚本失败：\(error.localizedDescription)")
            completion(1)
            return
        }

        BrewCore.shared.stream(
            args,
            extraEnvironment: ["SUDO_ASKPASS": askpassURL.path],
            onLine: onLine,
            completion: { code in
                try? FileManager.default.removeItem(at: askpassURL)
                completion(code)
            }
        )
    }
}
