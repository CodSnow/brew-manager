import Foundation

struct UninstallPreview: Codable {
    var name: String
    var kind: String
    var size: Int64
    var dependents: [String]
    var blocked: Bool
    var reason: String
    var command: String
    var requiresAdmin: Bool
    var orphansAfter: [String]
    var skippedOrphans: [String]
    var orphansSize: Int64
}

struct UpgradePreview: Codable {
    var name: String
    var kind: String
    var currentVersion: String
    var targetVersion: String
    var pinned: Bool
    var blocked: Bool
    var reason: String
    var requiresAdmin: Bool
    var command: String
    var dependents: [String]
    var outdatedDependents: [String]
}

struct CleanupPreviewResult: Codable {
    var cleanupOutput: String
    var autoremoveOutput: String
    var autoremoveFormulae: [String]
    var skippedFormulae: [String]
    var autoremoveSize: Int64
    var cacheSize: Int64
}

/// 负责所有「会改变系统状态」的操作，带全局互斥锁防止 brew 并发冲突。
final class ActionRunner {
    static let shared = ActionRunner()

    private let busyLock = NSLock()
    private var busy = false

    /// 是否有修改类任务（升级/卸载/清理）正在执行，供退出保护使用
    var isBusy: Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        return busy
    }

    private let core = BrewCore.shared
    private let scanner = Scanner()

    /// 与 Scanner 保持一致：autoremove 时主动跳过这些基础组件与常见共享运行时
    private let protectedBaseline: Set<String> = [
        "ca-certificates", "openssl@3", "openssl@1.1", "pkgconf", "pkg-config",
        "icu4c", "node", "llvm", "gcc", "gmp", "mpfr", "libmpc",
        "libpq", "readline", "sqlite", "zstd", "xz", "zlib", "libffi", "gettext", "libiconv"
    ]

    private let protectedPrefixes: [String] = [
        "python@", "openssl@", "icu4c@", "node@", "llvm@", "gcc@",
        "postgresql@", "php@", "ruby@", "openjdk@", "go@"
    ]

    /// 自动清理比手动卸载更保守：基础共享库与运行时一并跳过
    private func isProtectedFromAutoremove(_ name: String) -> Bool {
        protectedBaseline.contains(name) || protectedPrefixes.contains { name.hasPrefix($0) }
    }

    // MARK: - 互斥

    /// 供 PipCore 等模块共用的互斥入口
    func acquireLock() -> Bool { acquire() }

    /// 供 PipCore 等模块共用的互斥释放
    func releaseLock() { release() }

    private func acquire() -> Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    private func release() {
        busyLock.lock()
        busy = false
        busyLock.unlock()
    }

    // MARK: - 卸载预览

    func previewUninstall(name: String, snapshot: ScanSnapshot) -> UninstallPreview? {
        guard let pkg = snapshot.byName[name] else { return nil }

        let command = pkg.kind == "cask"
            ? "brew uninstall --cask \(name)"
            : "brew uninstall \(name)"

        let blocked = !pkg.uninstallable
        var reason = pkg.protectionReason
        if blocked && reason.isEmpty {
            reason = "该包受保护，无法从界面卸载"
        }

        let allOrphans = simulateOrphans(removing: name, snapshot: snapshot)
        let orphans = allOrphans.filter { !isProtectedFromAutoremove($0) }
        let skipped = allOrphans.filter { isProtectedFromAutoremove($0) }
        let orphansSize = orphans.reduce(Int64(0)) { $0 + max(0, snapshot.byName[$1]?.size ?? 0) }

        let requiresAdmin = pkg.kind == "cask" && caskNeedsAdmin(name)

        return UninstallPreview(
            name: name,
            kind: pkg.kind,
            size: pkg.size,
            dependents: pkg.dependents,
            blocked: blocked,
            reason: reason,
            command: command,
            requiresAdmin: requiresAdmin,
            orphansAfter: orphans,
            skippedOrphans: skipped,
            orphansSize: orphansSize
        )
    }

    /// 模拟移除某个包后，哪些依赖会变成孤立（可被 autoremove 清理）
    private func simulateOrphans(removing name: String, snapshot: ScanSnapshot) -> [String] {
        var revMap: [String: Set<String>] = [:]
        for pkg in snapshot.packages where pkg.kind == "formula" {
            for dep in pkg.dependencies {
                revMap[dep, default: []].insert(pkg.name)
            }
        }

        // 移除目标包的所有出边
        guard let target = snapshot.byName[name] else { return [] }
        for dep in target.dependencies {
            revMap[dep]?.remove(name)
        }
        revMap[name] = nil

        // 只有「本身就是依赖」的包才考虑
        var orphans: [String] = []
        for pkg in snapshot.packages where pkg.kind == "formula" {
            guard pkg.name != name, !pkg.requested, !pkg.isLeaf else { continue }
            if let parents = revMap[pkg.name], parents.isEmpty {
                orphans.append(pkg.name)
            } else if revMap[pkg.name] == nil {
                orphans.append(pkg.name)
            }
        }
        return orphans.sorted()
    }

    private func caskNeedsAdmin(_ token: String) -> Bool {
        guard let pkg = try? core.run(["info", "--json=v2", "--cask", token], timeout: 30),
              pkg.succeeded,
              let data = pkg.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = root["casks"] as? [[String: Any]],
              let first = casks.first,
              let artifacts = first["artifacts"] as? [[String: Any]] else { return false }
        return artifacts.contains { $0["pkg"] != nil || $0["installer"] != nil }
    }

    // MARK: - 卸载执行

    func uninstall(
        name: String,
        kind: String,
        snapshot: ScanSnapshot,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard acquire() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }

        // 二次校验：包必须存在且可卸载
        guard let pkg = snapshot.byName[name] else {
            onLine("未找到该软件包：\(name)")
            release()
            completion(1)
            return
        }
        guard pkg.uninstallable else {
            onLine("已阻止：\(pkg.protectionReason)")
            release()
            completion(1)
            return
        }

        var args: [String] = ["uninstall"]
        if kind == "cask" { args.append("--cask") }
        args.append(name)

        onLine("$ brew " + args.joined(separator: " "))

        let needsAdmin = kind == "cask" && caskNeedsAdmin(name)

        if needsAdmin {
            onLine("该应用通过 pkg 安装，brew 将在需要时申请管理员权限，请在弹出的密码框输入登录密码…")
            runWithAskpass(action: "卸载 \(name)", args: args, onLine: onLine) { code in
                self.release()
                completion(code)
            }
            return
        }

        core.stream(args, onLine: onLine) { code in
            self.release()
            completion(code)
        }
    }

    /// 非交互提权：Homebrew 拒绝以 root 运行，必须以普通用户身份执行 brew，
    /// 通过 SUDO_ASKPASS 让 brew 内部 sudo 调用助手脚本弹出系统密码框。
    /// 用户取消时 sudo 认证失败，brew 以非零退出码结束，不做任何修改。
    private func runWithAskpass(
        action: String,
        args: [String],
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard let askpass = makeAskpassHelper(action: action) else {
            onLine("无法创建权限助手脚本，操作中止")
            completion(1)
            return
        }

        core.stream(
            args,
            timeout: 1800,
            extraEnvironment: ["SUDO_ASKPASS": askpass],
            onLine: onLine
        ) { code in
            try? FileManager.default.removeItem(atPath: askpass)
            completion(code)
        }
    }

    /// 生成临时的 SUDO_ASKPASS 助手脚本：调用 osascript 弹出密码框并返回输入
    private func makeAskpassHelper(action: String) -> String? {
        let safeAction = action
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let script = """
        #!/bin/bash
        /usr/bin/osascript -e 'display dialog "Brew Manager 正在\(safeAction)，需要管理员权限，请输入登录密码：" with title "Brew Manager" default answer "" with hidden answer' -e 'return text returned of result' 2>/dev/null
        """
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("brew-manager-askpass-\(UUID().uuidString).sh")
        do {
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            return path
        } catch {
            return nil
        }
    }

    // MARK: - 清理

    private func parseAutoremove(_ output: String, snapshot: ScanSnapshot? = nil) -> [String] {
        var candidates: [String] = []
        var collecting = false
        let validTokenRegex = try? NSRegularExpression(pattern: #"^[a-zA-Z0-9][a-zA-Z0-9@_./+-]*$"#)
        let knownFormulaNames: Set<String>? = snapshot.map { snap in
            Set(snap.packages.filter { $0.kind == "formula" }.map { $0.name })
        }

        for line in output.split(separator: "\n").map(String.init) {
            if line.contains("Would autoremove") || line.contains("would be removed") || line.contains("Autoremoving") {
                collecting = true
                continue
            }
            guard collecting else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("==>") { continue }
            if trimmed.hasPrefix("Would") || trimmed.hasPrefix("This operation") || trimmed.hasPrefix("Warning:") { break }
            // 兼容单行单个与多列空格分隔的包名
            for token in trimmed.split(whereSeparator: { $0.isWhitespace }) {
                let s = String(token)
                let range = NSRange(location: 0, length: (s as NSString).length)
                guard validTokenRegex?.firstMatch(in: s, range: range) != nil else { continue }
                if let known = knownFormulaNames, !known.contains(s) { continue }
                if !candidates.contains(s) {
                    candidates.append(s)
                }
            }
        }
        return candidates
    }

    /// 传递保护：若某个基础组件（如 python@3.12）被保留，它的直接/间接依赖也必须一并跳过，避免卸载报错
    private func expandProtectedFormulae(in allCandidates: [String], snapshot: ScanSnapshot?) -> Set<String> {
        var protectedSet = Set(allCandidates.filter { isProtectedFromAutoremove($0) })
        guard let snapshot else { return protectedSet }
        var queue = Array(protectedSet)
        while let current = queue.popLast() {
            guard let pkg = snapshot.byName[current] else { continue }
            for dep in pkg.dependencies where !protectedSet.contains(dep) {
                protectedSet.insert(dep)
                queue.append(dep)
            }
        }
        return protectedSet
    }

    /// 拓扑排序（叶节点优先）：确保先卸载上层依赖方，再卸载底层被依赖库
    private func topoSortLeafFirst(_ targets: [String], snapshot: ScanSnapshot?) -> [String] {
        guard let snapshot, targets.count > 1 else { return targets }
        let targetSet = Set(targets)
        var remaining = Set(targets)
        var ordered: [String] = []

        while !remaining.isEmpty {
            // 找出在 remaining 中没有被其他 remaining 包依赖的叶节点
            let leaves = remaining.filter { name in
                let dependents = snapshot.byName[name]?.dependents ?? []
                return !dependents.contains { targetSet.contains($0) && remaining.contains($0) && $0 != name }
            }.sorted()

            if leaves.isEmpty {
                ordered.append(contentsOf: remaining.sorted())
                break
            }
            ordered.append(contentsOf: leaves)
            remaining.subtract(leaves)
        }
        return ordered
    }

    private func autoremoveCandidates() -> [String] {
        guard let result = try? core.run(["autoremove", "-n"], timeout: 180), result.succeeded else { return [] }
        return parseAutoremove(result.combined)
    }

    /// 从 `brew cleanup -n` 输出中估算实际可释放大小（解析行尾 `(123.4MB)` 等体积）
    static func parseCleanupReclaimableBytes(_ output: String) -> Int64 {
        var total: Int64 = 0
        let pattern = #"\(([0-9]+(?:\.[0-9]+)?)(B|KB|MB|GB)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        for line in output.split(separator: "\n").map(String.init) {
            guard line.hasPrefix("Would remove:") else { continue }
            let ns = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let m = matches.last, m.numberOfRanges >= 3 else { continue }
            let numStr = ns.substring(with: m.range(at: 1))
            let unit = ns.substring(with: m.range(at: 2))
            guard let val = Double(numStr) else { continue }
            let mult: Double
            switch unit {
            case "GB": mult = 1024 * 1024 * 1024
            case "MB": mult = 1024 * 1024
            case "KB": mult = 1024
            default: mult = 1
            }
            total += Int64(val * mult)
        }
        return total
    }

    private func ensureValidSnapshot(_ snapshot: ScanSnapshot?) -> ScanSnapshot? {
        if let s = snapshot, !s.packages.isEmpty { return s }
        return try? scanner.scan()
    }

    func previewCleanup(snapshot: ScanSnapshot?) -> CleanupPreviewResult {
        let cleanup = (try? core.run(["cleanup", "-n"], timeout: 180))?.combined ?? ""
        let autoremove = (try? core.run(["autoremove", "-n"], timeout: 180))?.combined ?? ""

        guard let effectiveSnap = ensureValidSnapshot(snapshot), !effectiveSnap.packages.isEmpty else {
            let reclaimable = Self.parseCleanupReclaimableBytes(cleanup)
            return CleanupPreviewResult(
                cleanupOutput: cleanup.trimmingCharacters(in: .whitespacesAndNewlines),
                autoremoveOutput: autoremove.trimmingCharacters(in: .whitespacesAndNewlines),
                autoremoveFormulae: [],
                skippedFormulae: [],
                autoremoveSize: 0,
                cacheSize: reclaimable > 0 ? reclaimable : scanner.cacheSize()
            )
        }

        let all = parseAutoremove(autoremove, snapshot: effectiveSnap)
        let protectedSet = expandProtectedFormulae(in: all, snapshot: effectiveSnap)
        let candidates = topoSortLeafFirst(all.filter { !protectedSet.contains($0) }, snapshot: effectiveSnap)
        let skipped = all.filter { protectedSet.contains($0) }

        let autoremoveSize = candidates.reduce(Int64(0)) { $0 + max(0, effectiveSnap.byName[$1]?.size ?? 0) }
        let reclaimable = Self.parseCleanupReclaimableBytes(cleanup)

        return CleanupPreviewResult(
            cleanupOutput: cleanup.trimmingCharacters(in: .whitespacesAndNewlines),
            autoremoveOutput: autoremove.trimmingCharacters(in: .whitespacesAndNewlines),
            autoremoveFormulae: candidates,
            skippedFormulae: skipped,
            autoremoveSize: autoremoveSize,
            cacheSize: reclaimable > 0 ? reclaimable : scanner.cacheSize()
        )
    }

    func runCleanup(pruneAll: Bool = false, onLine: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) {
        guard acquire() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        runCleanupHoldingLock(pruneAll: pruneAll, onLine: onLine) { code in
            self.release()
            completion(code)
        }
    }

    func runCleanupHoldingLock(pruneAll: Bool = false, onLine: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) {
        let args = pruneAll ? ["cleanup", "--prune=all"] : ["cleanup"]
        onLine("$ HOMEBREW_NO_AUTOREMOVE=1 brew " + args.joined(separator: " "))
        core.stream(args, extraEnvironment: ["HOMEBREW_NO_AUTOREMOVE": "1"], onLine: onLine, completion: completion)
    }

    func runAutoremove(snapshot: ScanSnapshot? = nil, onLine: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) {
        guard acquire() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        runAutoremoveHoldingLock(snapshot: snapshot, onLine: onLine) { code, _ in
            self.release()
            completion(code)
        }
    }

    func runAutoremoveHoldingLock(
        snapshot: ScanSnapshot? = nil,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32, [BrewRemovedRecord]) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let effectiveSnap = self.ensureValidSnapshot(snapshot), !effectiveSnap.packages.isEmpty else {
                onLine("✗ 无法获取 Homebrew 依赖图快照，出于安全考虑已中止 autoremove")
                completion(1, [])
                return
            }

            let rawOutput = (try? self.core.run(["autoremove", "-n"], timeout: 180))?.combined ?? ""
            let all = self.parseAutoremove(rawOutput, snapshot: effectiveSnap)
            let protectedSet = self.expandProtectedFormulae(in: all, snapshot: effectiveSnap)
            let targets = self.topoSortLeafFirst(all.filter { !protectedSet.contains($0) }, snapshot: effectiveSnap)
            let skipped = all.count - targets.count

            if targets.isEmpty {
                onLine(all.isEmpty ? "没有需要清理的孤立依赖" : "候选均为基础组件及其依赖，已跳过")
                completion(0, [])
                return
            }

            onLine("将清理 \(targets.count) 个孤立依赖" + (skipped > 0 ? "，跳过 \(skipped) 个基础组件/关联依赖" : ""))

            var failed = 0
            var removed: [BrewRemovedRecord] = []
            for name in targets {
                let ver = effectiveSnap.byName[name]?.version ?? ""
                onLine("$ HOMEBREW_NO_AUTOREMOVE=1 brew uninstall \(name)")
                guard let result = try? self.core.run(["uninstall", name], timeout: 300) else {
                    onLine("✗ \(name) 执行失败")
                    failed += 1
                    continue
                }
                let text = result.combined.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { onLine(text) }
                if result.succeeded {
                    removed.append(BrewRemovedRecord(name: name, version: ver))
                } else {
                    failed += 1
                }
            }

            if !removed.isEmpty {
                onLine("ℹ 如需恢复本次卸载的依赖，可执行：brew install " + removed.map { $0.name }.joined(separator: " "))
            }
            onLine(failed == 0 ? "✓ 孤立依赖清理完成" : "部分包未能清理，共 \(failed) 个失败")
            completion(failed == 0 ? 0 : 1, removed)
        }
    }

    // MARK: - 升级

    func previewUpgrade(name: String, snapshot: ScanSnapshot) -> UpgradePreview? {
        guard let pkg = snapshot.byName[name] else { return nil }

        let command = pkg.kind == "cask"
            ? "brew upgrade --cask \(name)"
            : "brew upgrade \(name)"

        var blocked = false
        var reason = ""
        if pkg.pinned {
            blocked = true
            reason = "该包已被 pin 固定版本，Homebrew 不会升级它"
        } else if !pkg.outdated {
            blocked = true
            reason = "当前已是最新版本"
        }

        // Homebrew 7 升级单包时会连带处理依赖它的包（dependants may also be upgraded），
        // 必须在确认前把范围如实呈现给用户
        let dependents = pkg.dependents
        let outdatedDependents = dependents.filter { snapshot.byName[$0]?.outdated == true }

        return UpgradePreview(
            name: name,
            kind: pkg.kind,
            currentVersion: pkg.version,
            targetVersion: pkg.latestVersion,
            pinned: pkg.pinned,
            blocked: blocked,
            reason: reason,
            requiresAdmin: pkg.kind == "cask" && caskNeedsAdmin(name),
            command: command,
            dependents: dependents,
            outdatedDependents: outdatedDependents
        )
    }

    func upgrade(
        name: String,
        kind: String,
        snapshot: ScanSnapshot,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard acquire() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }

        guard let pkg = snapshot.byName[name] else {
            onLine("未找到该软件包：\(name)")
            release()
            completion(1)
            return
        }
        guard pkg.outdated, !pkg.pinned else {
            onLine("已阻止：\(pkg.pinned ? "该包已被固定版本" : "当前已是最新版本")")
            release()
            completion(1)
            return
        }

        var args = ["upgrade"]
        if kind == "cask" { args.append("--cask") }
        args.append(name)

        onLine("$ brew " + args.joined(separator: " "))

        if kind == "cask" && caskNeedsAdmin(name) {
            onLine("该应用通过 pkg 安装，brew 将在需要时申请管理员权限，请在弹出的密码框输入登录密码…")
            runWithAskpass(action: "升级 \(name)", args: args, onLine: onLine) { code in
                self.release()
                completion(code)
            }
            return
        }

        core.stream(args, timeout: 1800, onLine: onLine) { code in
            self.release()
            completion(code)
        }
    }
}