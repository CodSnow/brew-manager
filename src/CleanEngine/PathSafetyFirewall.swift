import Foundation
import Darwin

/// 统一路径安全防火墙：防路径穿越、云盘目录屏蔽、危险文件系统对象拦截（lstat + O_NOFOLLOW + SF_DATALESS）
enum PathSafetyFirewall {

    enum FirewallScope {
        case appBundle
        case cleanCache
        case gitnexusData
    }

    private static let kDatalessFlag: UInt32 = 0x4000_0000
    private static let kForbiddenFlags: UInt32 = UInt32(SF_RESTRICTED) | UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)

    static func lexicalCleanPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return (expanded as NSString).standardizingPath
    }

    /// 屏蔽云盘同步目录（~/Library/CloudStorage、~/Library/Mobile Documents），防止误删或触发云端拉取
    static func isCloudSyncedPath(_ rawPath: String) -> Bool {
        let clean = lexicalCleanPath(rawPath).lowercased()
        let home = lexicalCleanPath(NSHomeDirectory()).lowercased()
        let cloudRoots = [
            home + "/library/cloudstorage",
            home + "/library/mobile documents"
        ]
        return cloudRoots.contains { clean == $0 || clean.hasPrefix($0 + "/") }
    }

    /// 使用 lstat 检测危险文件对象：软链 / Socket / FIFO / SF_RESTRICTED / SF_DATALESS / IMMUTABLE / .icloud / Finder 替身
    static func isDangerousFileObject(_ rawPath: String) -> Bool {
        let clean = lexicalCleanPath(rawPath)
        guard !clean.isEmpty else { return true }
        if clean.lowercased().hasSuffix(".icloud") { return true }

        var st = stat()
        guard lstat(clean, &st) == 0 else { return false }

        let ftype = st.st_mode & S_IFMT
        if ftype == S_IFLNK || ftype == S_IFSOCK || ftype == S_IFIFO {
            return true
        }
        if (st.st_flags & kDatalessFlag) != 0 || (st.st_flags & kForbiddenFlags) != 0 {
            return true
        }
        let url = URL(fileURLWithPath: clean)
        if let vals = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey]),
           vals.isAliasFile == true || vals.isSymbolicLink == true {
            return true
        }
        return false
    }

    static func validate(_ rawPath: String, scope: FirewallScope, allowedRoots: [String] = []) -> Bool {
        let clean = lexicalCleanPath(rawPath)
        guard clean.hasPrefix("/"), !clean.contains(".."), clean != "/" else { return false }
        if isCloudSyncedPath(clean) || isDangerousFileObject(clean) {
            return false
        }

        // 父链软链逃逸检测
        let parent = (clean as NSString).deletingLastPathComponent
        let realParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().path
        let realHome = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path

        switch scope {
        case .appBundle:
            guard clean.hasSuffix(".app") else { return false }
            let appRoots = [
                "/Applications",
                "/Applications/Utilities",
                realHome + "/Applications"
            ]
            return appRoots.contains { realParent == $0 || realParent.hasPrefix($0 + "/") }

        case .cleanCache:
            let roots = allowedRoots.isEmpty ? [realHome + "/Library/Caches", realHome + "/Library/Logs"] : allowedRoots
            return roots.contains { r in
                let realR = URL(fileURLWithPath: lexicalCleanPath(r)).resolvingSymlinksInPath().path
                return realParent == realR || realParent.hasPrefix(realR + "/")
            }

        case .gitnexusData:
            guard (clean as NSString).lastPathComponent == ".gitnexus" else { return false }
            let forbiddenPrefixes = ["/System", "/Library", "/usr", "/bin", "/sbin", realHome + "/Library"]
            if forbiddenPrefixes.contains(where: { clean == $0 || clean.hasPrefix($0 + "/") }) {
                return false
            }
            if !allowedRoots.isEmpty {
                return allowedRoots.contains { r in
                    let realR = URL(fileURLWithPath: lexicalCleanPath(r)).resolvingSymlinksInPath().path
                    return realParent == realR || realParent.hasPrefix(realR + "/")
                }
            }
            return realParent.hasPrefix(realHome + "/")
        }
    }
}
