import Foundation
import AppKit

/// 扫描器：一次 `brew info --json=v2 --installed` 拿到全部数据，自行构建依赖图，
/// 避免逐个调用 `brew uses`（136 个包逐个调用约需 2 分钟，不可接受）。
final class Scanner {

    private let core = BrewCore.shared
    private let fm = FileManager.default

    /// 基础组件保护名单：即使没有反向依赖也不允许从界面卸载
    private let baselineProtected: Set<String> = [
        "ca-certificates", "openssl@3", "openssl@1.1", "pkgconf", "pkg-config"
    ]

    // MARK: - 主扫描

    func scan() throws -> ScanSnapshot {
        guard core.isInstalled else { throw BrewError.notInstalled }

        let infoResult = try core.run(["info", "--json=v2", "--installed"], timeout: 180)
        guard infoResult.succeeded else {
            throw BrewError.failed(infoResult.stderr.isEmpty ? "读取 Homebrew 数据失败" : infoResult.stderr)
        }
        guard let jsonData = infoResult.stdout.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw BrewError.failed("Homebrew 返回数据格式异常")
        }

        let formulaeJSON = root["formulae"] as? [[String: Any]] ?? []
        let casksJSON = root["casks"] as? [[String: Any]] ?? []

        // brew leaves：主动安装且未被其他包依赖的包
        var leafNames = Set<String>()
        if let leaves = try? core.run(["leaves"], timeout: 60), leaves.succeeded {
            leafNames = Set(leaves.stdout.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) })
        }

        var packages: [PackageInfo] = []
        var depsMap: [String: Set<String>] = [:]

        for raw in formulaeJSON {
            guard let name = raw["name"] as? String else { continue }
            let installed = (raw["installed"] as? [[String: Any]])?.first

            let version = installed?["version"] as? String
                ?? (raw["versions"] as? [String: Any])?["stable"] as? String
                ?? ""

            // 直接依赖：全部依赖中剔除编译期依赖，避免把 cmake/ninja 误判为运行时依赖
            let allDeps = Set(raw["dependencies"] as? [String] ?? [])
            let buildDeps = Set(raw["build_dependencies"] as? [String] ?? [])
            let directDeps = allDeps.subtracting(buildDeps).filter { dep in
                // 只保留确实已安装的依赖
                formulaeJSON.contains { ($0["name"] as? String) == dep }
            }
            depsMap[name] = Set(directDeps)

            var pkg = PackageInfo.empty(id: "formula:\(name)", name: name, kind: "formula")
            pkg.version = version
            pkg.desc = raw["desc"] as? String ?? ""
            pkg.homepage = raw["homepage"] as? String ?? ""
            pkg.path = cellarPath(for: name)
            pkg.installedAt = (installed?["time"] as? NSNumber)?.doubleValue
            pkg.requested = (installed?["installed_on_request"] as? Bool) ?? false
            pkg.outdated = raw["outdated"] as? Bool ?? false
            pkg.pinned = raw["pinned"] as? Bool ?? false
            pkg.dependencies = directDeps.sorted()
            pkg.isLeaf = leafNames.contains(name)
            pkg.caveats = raw["caveats"] as? String ?? ""
            pkg.icon = formulaIconPath(name: name).flatMap { Self.iconDataURL(forAppPath: $0) }
            pkg.latestVersion = (raw["versions"] as? [String: Any])?["stable"] as? String ?? ""
            packages.append(pkg)
        }

        for raw in casksJSON {
            guard let token = raw["token"] as? String else { continue }
            var pkg = PackageInfo.empty(id: "cask:\(token)", name: token, kind: "cask")
            pkg.version = caskVersion(raw)
            pkg.desc = raw["desc"] as? String ?? ""
            pkg.homepage = raw["homepage"] as? String ?? ""
            pkg.path = caskPath(raw, token: token)

            // pkg 类型 cask：从安装收据获取真实安装位置，一并列入展示路径
            let receipts = caskPkgutilIDs(raw)
            pkg.pkgutilIDs = receipts
            var extra = caskArtifactsAppTargets(raw) ?? []
            if let base = pkgutilInstallBase(receipts.first), !extra.contains(base) {
                extra.append(base)
            }
            pkg.extraPaths = extra

            var iconPath = extra.first(where: { $0.hasSuffix(".app") })
            if iconPath == nil, let firstReceipt = receipts.first {
                iconPath = pkgReceiptAppPath(firstReceipt)
            }
            pkg.icon = iconPath.flatMap { Self.iconDataURL(forAppPath: $0) }
            pkg.latestVersion = raw["version"] as? String ?? ""

            pkg.installedAt = (raw["installed_time"] as? NSNumber)?.doubleValue
                ?? (raw["installed"] as? NSNumber)?.doubleValue
            pkg.requested = true
            pkg.outdated = raw["outdated"] as? Bool ?? false
            pkg.pinned = raw["pinned"] as? Bool ?? false
            pkg.isLeaf = true
            pkg.caveats = raw["caveats"] as? String ?? ""
            packages.append(pkg)
        }

        // 反向依赖图
        var revMap: [String: Set<String>] = [:]
        for (name, deps) in depsMap {
            for dep in deps {
                revMap[dep, default: []].insert(name)
            }
        }

        // 可卸载性判定
        for i in packages.indices {
            let pkg = packages[i]
            if pkg.kind == "formula" {
                let dependents = revMap[pkg.name] ?? []
                packages[i].dependents = dependents.sorted()
                if !dependents.isEmpty {
                    packages[i].uninstallable = false
                    packages[i].protectionReason = "被 \(dependents.count) 个已安装包依赖"
                } else if baselineProtected.contains(pkg.name) {
                    packages[i].uninstallable = false
                    packages[i].protectionReason = "Homebrew 基础组件"
                } else {
                    packages[i].uninstallable = true
                }
            } else {
                packages[i].dependents = []
                packages[i].uninstallable = true
            }
        }

        return ScanSnapshot(packages: packages, scannedAt: Date())
    }

    // MARK: - 依赖簇

    func buildClusters(from snapshot: ScanSnapshot) -> [ClusterInfo] {
        let packages = snapshot.packages
        var depsMap: [String: Set<String>] = [:]
        for pkg in packages where pkg.kind == "formula" {
            depsMap[pkg.name] = Set(pkg.dependencies)
        }

        var revMap: [String: Set<String>] = [:]
        for (name, deps) in depsMap {
            for dep in deps {
                revMap[dep, default: []].insert(name)
            }
        }

        var clusters: [ClusterInfo] = []

        for root in packages where root.requested {
            if root.kind == "cask" {
                clusters.append(ClusterInfo(
                    root: root.name, kind: root.kind, size: root.size,
                    members: [root.name], exclusiveCount: 0, sharedCount: 0,
                    uninstallable: root.uninstallable
                ))
                continue
            }

            // 收集依赖闭包（不含自身）
            var closure = Set<String>()
            var queue = Array(depsMap[root.name] ?? [])
            while let current = queue.popLast() {
                if closure.contains(current) || current == root.name { continue }
                closure.insert(current)
                queue.append(contentsOf: depsMap[current] ?? [])
            }

            // 独占依赖：其反向依赖全部落在「簇内」
            let scope = closure.union([root.name])
            var exclusive = Set<String>()
            for dep in closure {
                let parents = revMap[dep] ?? []
                if parents.isSubset(of: scope) {
                    exclusive.insert(dep)
                }
            }

            let members = [root.name] + exclusive.sorted()
            let size = members.reduce(Int64(0)) { sum, name in
                sum + max(0, snapshot.byName[name]?.size ?? 0)
            }
            clusters.append(ClusterInfo(
                root: root.name, kind: root.kind, size: size, members: members,
                exclusiveCount: exclusive.count, sharedCount: closure.count - exclusive.count,
                uninstallable: root.uninstallable
            ))
        }

        return clusters.sorted { $0.size > $1.size }
    }

    // MARK: - 体积统计

    /// 并发统计所有包占用，同时返回每包的统计口径。
    /// 返回：包名 → (体积, 口径)
    func computeSizes(
        for packages: [PackageInfo],
        onProgress: @escaping (Int, Int) -> Void
    ) -> [String: (Int64, String)] {
        let lock = NSLock()
        var results: [String: (Int64, String)] = [:]
        let total = packages.count
        var finished = 0

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated

        for pkg in packages {
            queue.addOperation {
                let result = self.sizeOf(pkg)
                lock.lock()
                results[pkg.name] = result
                finished += 1
                let current = finished
                lock.unlock()
                onProgress(current, total)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return results
    }

    func sizeOf(_ pkg: PackageInfo) -> (Int64, String) {
        if pkg.kind == "formula" {
            return (Self.directorySize(cellarPath(for: pkg.name)), "cellar")
        }

        // cask 基础部分：Caskroom 内的安装源（pkg 安装包 / 二进制）
        var total = Self.directorySize(core.caskroom + "/" + pkg.name)

        // pkg 类型：优先使用 pkgutil 安装收据做精确统计
        if !pkg.pkgutilIDs.isEmpty {
            var receiptSize: Int64 = 0
            var countedFiles = 0
            for id in pkg.pkgutilIDs {
                let (size, count) = pkgReceiptSize(id)
                receiptSize += size
                countedFiles += count
            }
            if countedFiles > 0 {
                return (total + receiptSize, "pkgutil")
            }
            // 收据存在但读不到文件（被清理/移动），回退到目录统计
        }

        // 非 pkg 类型：统计 artifacts 指向的应用本体
        if !pkg.extraPaths.isEmpty {
            for target in pkg.extraPaths {
                total += Self.directorySize(target)
            }
            return (total, "artifacts")
        }

        return (total, "caskroom")
    }

    /// 缓存目录体积（旧版本下载包）
    func cacheSize() -> Int64 {
        Self.directorySize(core.cacheDir)
    }

    // MARK: - 路径解析

    private func cellarPath(for name: String) -> String {
        let direct = core.cellar + "/" + name
        if fm.fileExists(atPath: direct) { return direct }
        // Cellar 目录大小写可能与 formula 名不一致
        if let entries = try? fm.contentsOfDirectory(atPath: core.cellar),
           let matched = entries.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return core.cellar + "/" + matched
        }
        return direct
    }

    private func caskPath(_ raw: [String: Any], token: String) -> String {
        core.caskroom + "/" + token
    }

    private func caskArtifactsAppTargets(_ raw: [String: Any]) -> [String]? {
        guard let artifacts = raw["artifacts"] as? [[String: Any]] else { return nil }
        var targets: [String] = []
        for artifact in artifacts {
            guard let apps = artifact["app"] as? [String] else { continue }
            for app in apps {
                if let target = artifact["target"] as? String {
                    targets.append((target as NSString).expandingTildeInPath)
                } else {
                    targets.append("/Applications/" + app)
                }
            }
        }
        return targets.isEmpty ? nil : targets
    }

    private func caskVersion(_ raw: [String: Any]) -> String {
        if let v = raw["installed"] as? String, !v.isEmpty { return v }
        if let arr = raw["installed"] as? [String], let first = arr.first { return first }
        if let v = raw["version"] as? String { return v }
        return ""
    }

    // MARK: - pkg 安装收据

    /// 从 cask 的 uninstall 声明中提取 pkg 收据 ID
    private func caskPkgutilIDs(_ raw: [String: Any]) -> [String] {
        guard let artifacts = raw["artifacts"] as? [[String: Any]] else { return [] }
        var ids: [String] = []
        for artifact in artifacts {
            guard let uninstall = artifact["uninstall"] as? [[String: Any]] else { continue }
            for entry in uninstall {
                if let id = entry["pkgutil"] as? String {
                    ids.append(id)
                } else if let list = entry["pkgutil"] as? [String] {
                    ids.append(contentsOf: list)
                }
            }
        }
        return ids
    }

    /// formula 的 Cellar 内附带 .app（如 python 的 IDLE）时返回其路径
    private func formulaIconPath(name: String) -> String? {
        let root = cellarPath(for: name)
        guard let versions = try? fm.contentsOfDirectory(atPath: root) else { return nil }
        for version in versions {
            let versionDir = root + "/" + version
            guard let entries = try? fm.contentsOfDirectory(atPath: versionDir) else { continue }
            if let app = entries.first(where: { $0.hasSuffix(".app") }) {
                return versionDir + "/" + app
            }
        }
        return nil
    }

    /// 从 pkg 收据文件清单定位应用本体（取最短路径的 .app）
    private func pkgReceiptAppPath(_ receiptId: String) -> String? {
        guard let base = pkgutilInstallBase(receiptId),
              let files = try? core.runTool("/usr/sbin/pkgutil", ["--files", receiptId], timeout: 30),
              files.succeeded else { return nil }
        var best: String?
        for line in files.stdout.split(separator: "\n") {
            let rel = String(line)
            if rel.hasSuffix(".app"), best == nil || rel.count < best!.count {
                best = rel
            }
        }
        guard let rel = best else { return nil }
        return (base as NSString).appendingPathComponent(rel)
    }

    /// 渲染应用图标为 128px PNG 的 base64 data URL；128px 保证 44px 展示在 Retina 下依旧清晰
    static func iconDataURL(forAppPath path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let renderIcon: () -> String? = {
            let sourceIcon = NSWorkspace.shared.icon(forFile: path)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 128,
                pixelsHigh: 128,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { return nil }
            rep.size = NSSize(width: 128, height: 128)
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                sourceIcon.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
                ctx.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
            return "data:image/png;base64," + png.base64EncodedString()
        }
        return Thread.isMainThread ? renderIcon() : DispatchQueue.main.sync(execute: renderIcon)
    }

    /// 从收据读取实际安装位置（volume + location）
    private func pkgutilInstallBase(_ receiptId: String?) -> String? {
        guard let id = receiptId,
              let info = try? core.runTool("/usr/sbin/pkgutil", ["--pkg-info", id], timeout: 20),
              info.succeeded else { return nil }

        var volume = "/"
        var location = ""
        for line in info.stdout.split(separator: "\n") {
            if line.hasPrefix("volume: ") {
                volume = String(line.dropFirst("volume: ".count)).trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("location: ") {
                location = String(line.dropFirst("location: ".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        if location.isEmpty || location == "." { return volume }
        return (volume as NSString).appendingPathComponent(location)
    }

    /// 按收据文件清单精确统计 pkg 安装体积。
    /// 目录与符号链接不计入，避免与其他统计重复；文件缺失则跳过。
    private func pkgReceiptSize(_ receiptId: String) -> (Int64, Int) {
        guard let base = pkgutilInstallBase(receiptId),
              let files = try? core.runTool("/usr/sbin/pkgutil", ["--files", receiptId], timeout: 60),
              files.succeeded else { return (0, 0) }

        let keys: [URLResourceKey] = [
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
            .isRegularFileKey, .isSymbolicLinkKey
        ]

        var total: Int64 = 0
        var counted = 0
        for line in files.stdout.split(separator: "\n") {
            let relative = String(line)
            if relative.isEmpty { continue }
            let path = (base as NSString).appendingPathComponent(relative)
            guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true { continue }
            if values.isRegularFile == true {
                total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                counted += 1
            }
        }
        return (total, counted)
    }

    // MARK: - 工具

    /// 统计目录实际占用（分配大小），跳过符号链接避免重复计算
    static func directorySize(_ path: String) -> Int64 {
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        let url = URL(fileURLWithPath: path)
        let keys: [URLResourceKey] = [
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
            .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys,
            options: [], errorHandler: nil
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if fileURL.lastPathComponent.hasSuffix(".icloud")
                || values.ubiquitousItemDownloadingStatus == .notDownloaded {
                continue
            }
            if values.isRegularFile == true {
                total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            }
        }
        return total
    }
}