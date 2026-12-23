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

    /// 生成按需图标协议 URL（brew-icon://app?path=<encoded>&px=<px>），彻底取代高内存 Base64 PNG 跨桥传输
    static func iconDataURL(forAppPath path: String, size: Int = 64) -> String? {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        let px = min(128, max(32, size))
        var comps = URLComponents()
        comps.scheme = "brew-icon"
        comps.host = "app"
        comps.queryItems = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "px", value: String(px))
        ]
        return comps.url?.absoluteString
    }

    /// 批量生成按需图标协议 URL（零主线程切换、零 PNG 编码开销）
    static func iconDataURLs(forAppPaths paths: [String], size: Int = 64) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(paths.count)
        for path in Set(paths) {
            if let urlStr = iconDataURL(forAppPath: path, size: size) {
                out[path] = urlStr
            }
        }
        return out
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

    /// 统计目录实际占用（直接委托 FastAPFSScanner + CleanScanCache，跳过软链与云占位符）
    static func directorySize(_ path: String) -> Int64 {
        directorySizeFast(path)
    }
}

// MARK: - 6.13 高性能按依赖簇构图与微秒级体积刷新引擎

/// 缓存的依赖簇拓扑（与体积完全解耦，体积流式到达时零构图成本刷新 ClusterInfo）
struct ClusterTopology {
    struct ClusterDef {
        let rootIndex: Int
        let root: String
        let kind: String
        let memberIndices: [Int]    // [rootIndex] + 所有独占依赖下标（按包名稳定排序）
        let members: [String]
        let exclusiveCount: Int
        let sharedCount: Int
        let uninstallable: Bool
    }

    let indexByName: [String: Int]
    let definitions: [ClusterDef]
}

enum DependencyClusterEngine {

    /// 基于整型邻接表 + 时间戳 BFS（零热循环 Set/String 分配）构建精确依赖簇拓扑
    static func buildTopology(from snapshot: ScanSnapshot) -> ClusterTopology {
        let pkgs = snapshot.packages
        let n = pkgs.count
        var indexByName: [String: Int] = [:]
        indexByName.reserveCapacity(n)
        for i in 0..<n {
            indexByName[pkgs[i].name] = i
        }

        // 1. 构造整型正向依赖邻接表
        var adj = [[Int]](repeating: [], count: n)
        var rootIndices: [Int] = []
        rootIndices.reserveCapacity(n / 2)

        for i in 0..<n {
            if pkgs[i].requested {
                rootIndices.append(i)
            }
            if !pkgs[i].dependencies.isEmpty {
                var deps: [Int] = []
                deps.reserveCapacity(pkgs[i].dependencies.count)
                for depName in pkgs[i].dependencies {
                    if let j = indexByName[depName], j != i {
                        deps.append(j)
                    }
                }
                adj[i] = deps
            }
        }

        // 2. 第一遍 BFS：统计每个包被多少个主动安装根节点可达（reachCount）
        var reachCount = [Int](repeating: 0, count: n)
        var visitedStamp = [Int](repeating: 0, count: n)
        var perRootReachable: [[Int]] = []
        perRootReachable.reserveCapacity(rootIndices.count)

        var queue = [Int]()
        queue.reserveCapacity(min(n, 256))
        var stamp = 0

        for rootIdx in rootIndices {
            stamp += 1
            queue.removeAll(keepingCapacity: true)
            var head = 0
            visitedStamp[rootIdx] = stamp
            reachCount[rootIdx] += 1
            queue.append(rootIdx)

            var depsReached: [Int] = []
            while head < queue.count {
                let u = queue[head]
                head += 1
                for v in adj[u] where visitedStamp[v] != stamp {
                    visitedStamp[v] = stamp
                    reachCount[v] += 1
                    queue.append(v)
                    depsReached.append(v)
                }
            }
            perRootReachable.append(depsReached)
        }

        // 3. 第二遍划分：仅被单一根节点可达且自身非主动安装（!requested）的依赖才属于该簇独占成员
        var defs: [ClusterTopology.ClusterDef] = []
        defs.reserveCapacity(rootIndices.count)

        for (rPos, rootIdx) in rootIndices.enumerated() {
            let rootPkg = pkgs[rootIdx]
            var exclusiveIndices: [Int] = []
            var sharedCount = 0

            for depIdx in perRootReachable[rPos] {
                if !pkgs[depIdx].requested && reachCount[depIdx] == 1 {
                    exclusiveIndices.append(depIdx)
                } else {
                    sharedCount += 1
                }
            }
            exclusiveIndices.sort { pkgs[$0].name < pkgs[$1].name }

            let memberIndices = [rootIdx] + exclusiveIndices
            let members = memberIndices.map { pkgs[$0].name }

            defs.append(ClusterTopology.ClusterDef(
                rootIndex: rootIdx,
                root: rootPkg.name,
                kind: rootPkg.kind,
                memberIndices: memberIndices,
                members: members,
                exclusiveCount: exclusiveIndices.count,
                sharedCount: sharedCount,
                uninstallable: rootPkg.uninstallable
            ))
        }

        return ClusterTopology(indexByName: indexByName, definitions: defs)
    }

    /// O(M) 微秒级刷新全部依赖簇体积（体积流式到达时调用，完全无需重新遍历依赖图）
    static func materializeClusters(
        topology: ClusterTopology,
        sizesByIndex: [Int64]
    ) -> [ClusterInfo] {
        var clusters: [ClusterInfo] = []
        clusters.reserveCapacity(topology.definitions.count)

        for def in topology.definitions {
            var sum: Int64 = 0
            var anyKnown = false
            for idx in def.memberIndices where idx < sizesByIndex.count {
                let s = sizesByIndex[idx]
                if s >= 0 {
                    sum += s
                    anyKnown = true
                }
            }
            clusters.append(ClusterInfo(
                root: def.root,
                kind: def.kind,
                size: anyKnown ? sum : -1,
                members: def.members,
                exclusiveCount: def.exclusiveCount,
                sharedCount: def.sharedCount,
                uninstallable: def.uninstallable
            ))
        }

        clusters.sort {
            if $0.size != $1.size { return $0.size > $1.size }
            return $0.root < $1.root
        }
        return clusters
    }

    /// 便捷入口：按包名体积字典刷新依赖簇
    static func materializeClusters(
        topology: ClusterTopology,
        sizesByName: [String: Int64]
    ) -> [ClusterInfo] {
        var arr = [Int64](repeating: -1, count: topology.indexByName.count)
        for (name, idx) in topology.indexByName {
            arr[idx] = sizesByName[name] ?? -1
        }
        return materializeClusters(topology: topology, sizesByIndex: arr)
    }
}

// MARK: - 流式按包体积与依赖簇更新载荷

struct PackageSizeStreamUpdate: Codable {
    var generation: UInt64
    var done: Int
    var total: Int
    var partialSizes: [String: Int64]
    var partialMethods: [String: String]
    var clusters: [ClusterInfo]
}

struct ProgressiveSizeBatchResult {
    var sizes: [String: (Int64, String)]
    var cellarSize: Int64?
    var caskroomSize: Int64?
    var clusters: [ClusterInfo]
    var wasCancelled: Bool
}

// MARK: - Scanner 高速底座升级扩展

private final class ScannerTopologyCacheStore {
    static let shared = ScannerTopologyCacheStore()
    let lock = NSLock()
    var lastTopology: ClusterTopology?
}

extension Scanner {

    /// 1) 替换原 Scanner.directorySize(_:)：直接切入 FastAPFSScanner + CleanScanCache
    static func directorySizeFast(_ path: String, token: ScanCancellationToken? = nil, useCache: Bool = true) -> Int64 {
        UnifiedScanCache.shared.directorySize(at: path, token: token, useCache: useCache)
    }

    struct BrewInfoV2Response: Decodable {
        struct FormulaDTO: Decodable {
            struct InstalledDTO: Decodable {
                let version: String
                let installedOnRequest: Bool?
                enum CodingKeys: String, CodingKey {
                    case version
                    case installedOnRequest = "installed_on_request"
                }
            }
            struct VersionsDTO: Decodable { let stable: String? }
            let name: String
            let desc: String?
            let homepage: String?
            let outdated: Bool?
            let pinned: Bool?
            let dependencies: [String]?
            let installed: [InstalledDTO]?
            let versions: VersionsDTO?
        }
        struct CaskDTO: Decodable {
            let token: String
            let desc: String?
            let homepage: String?
            let version: String?
            let installed: String?
            let outdated: Bool?
        }
        let formulae: [FormulaDTO]?
        let casks: [CaskDTO]?
    }

    /// 零中间 JSONSerialization 字典直解 `brew info --json=v2 --installed`（60 MB -> 15 MB）
    func fetchBrewInfoV2Direct(timeout: TimeInterval = 60) throws -> BrewInfoV2Response {
        let raw = try core.runData(["info", "--json=v2", "--installed"], timeout: timeout)
        guard raw.succeeded else {
            let errText = String(data: raw.stderr, encoding: .utf8) ?? "brew info 失败"
            throw BrewError.failed(errText)
        }
        return try JSONDecoder().decode(BrewInfoV2Response.self, from: raw.stdout)
    }

    /// 2) 阶段 1 本地零 Ruby 冷启动极速首屏扫描（<150ms）：
    /// 5 并发直读 Cellar/<name>/<ver>/INSTALL_RECEIPT.json 与 Caskroom，立即可展示按包列表与初始依赖簇。
    func scanFastLocalSkeleton(token: ScanCancellationToken? = nil) -> ScanSnapshot {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let fm = FileManager.default
        let core = BrewCore.shared
        let cellarRoot = core.cellar
        let caskroomRoot = core.caskroom

        let protectedNames: Set<String> = [
            "ca-certificates", "openssl@3", "openssl@1.1", "pkgconf", "pkg-config"
        ]

        let lock = NSLock()
        var formulas: [PackageInfo] = []
        var casks: [PackageInfo] = []

        let pool = OperationQueue()
        pool.name = "com.brewmanager.brew.skeleton"
        pool.maxConcurrentOperationCount = 5
        pool.qualityOfService = .userInitiated

        // 并发解析 Cellar 内所有 Formula 的 INSTALL_RECEIPT.json
        if let formulaNames = try? fm.contentsOfDirectory(atPath: cellarRoot) {
            for name in formulaNames where !name.hasPrefix(".") {
                pool.addOperation {
                    guard token?.isCancelled != true else { return }
                    FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                    let pkgDir = (cellarRoot as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkgDir, isDirectory: &isDir), isDir.boolValue else { return }

                    let versions = ((try? fm.contentsOfDirectory(atPath: pkgDir)) ?? [])
                        .filter { !$0.hasPrefix(".") }
                        .sorted { DesktopAppCore.compareVersions($0, $1) == .orderedDescending }
                    let latestVer = versions.first ?? ""
                    let receiptPath = ((pkgDir as NSString).appendingPathComponent(latestVer) as NSString)
                        .appendingPathComponent("INSTALL_RECEIPT.json")

                    var requested = false
                    var installedAt: Double? = nil
                    var deps: [String] = []

                    if let data = fm.contents(atPath: receiptPath),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        if let onReq = obj["installed_on_request"] as? Bool {
                            requested = onReq
                        } else if let asDep = obj["installed_as_dependency"] as? Bool {
                            // 兼容历史 installed_on_request: null 的边界情况
                            requested = !asDep
                        }
                        if let t = obj["time"] as? Double {
                            installedAt = t
                        } else if let tInt = obj["time"] as? Int64 {
                            installedAt = Double(tInt)
                        }
                        if let rDeps = obj["runtime_dependencies"] as? [[String: Any]] {
                            var seenDeps = Set<String>()
                            for rd in rDeps {
                                if let fullName = rd["full_name"] as? String, !fullName.isEmpty {
                                    let short = fullName.split(separator: "/").last.map(String.init) ?? fullName
                                    if short != name && seenDeps.insert(short).inserted {
                                        deps.append(short)
                                    }
                                }
                            }
                        }
                    }

                    // 若已命中 FSEvents 体积缓存，首屏直接带出精确体积（零额外扫盘）
                    let cachedSize = CleanScanCache.shared.lookup(path: pkgDir)?.totalAllocatedSize ?? -1
                    let isProtected = protectedNames.contains(name) || name.hasPrefix("python@")

                    let info = PackageInfo(
                        id: "formula:\(name)",
                        name: name,
                        kind: "formula",
                        version: latestVer,
                        desc: "",
                        homepage: "",
                        size: cachedSize,
                        path: pkgDir,
                        extraPaths: [],
                        pkgutilIDs: [],
                        sizeMethod: cachedSize >= 0 ? "cellar" : "",
                        installedAt: installedAt,
                        requested: requested,
                        outdated: false,
                        pinned: fm.fileExists(atPath: "\(core.prefix)/var/homebrew/pinned/\(name)"),
                        dependencies: deps,
                        dependents: [],
                        isLeaf: false,
                        caveats: "",
                        uninstallable: !isProtected,
                        protectionReason: isProtected ? "基础运行库受保护" : "",
                        icon: nil,
                        latestVersion: ""
                    )
                    lock.lock()
                    formulas.append(info)
                    lock.unlock()
                }
            }
        }

        // 并发解析 Caskroom 内所有 Cask 骨架
        if let caskTokens = try? fm.contentsOfDirectory(atPath: caskroomRoot) {
            for caskToken in caskTokens where !caskToken.hasPrefix(".") {
                pool.addOperation {
                    guard token?.isCancelled != true else { return }
                    let caskDir = (caskroomRoot as NSString).appendingPathComponent(caskToken)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: caskDir, isDirectory: &isDir), isDir.boolValue else { return }
                    let versions = ((try? fm.contentsOfDirectory(atPath: caskDir)) ?? [])
                        .filter { !$0.hasPrefix(".") }
                        .sorted { DesktopAppCore.compareVersions($0, $1) == .orderedDescending }
                    let ver = versions.first ?? ""
                    let attrs = try? fm.attributesOfItem(atPath: caskDir)
                    let installedAt = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970

                    let info = PackageInfo(
                        id: "cask:\(caskToken)",
                        name: caskToken,
                        kind: "cask",
                        version: ver,
                        desc: "",
                        homepage: "",
                        size: -1,
                        path: caskDir,
                        extraPaths: [],
                        pkgutilIDs: [],
                        sizeMethod: "",
                        installedAt: installedAt,
                        requested: true,
                        outdated: false,
                        pinned: false,
                        dependencies: [],
                        dependents: [],
                        isLeaf: true,
                        caveats: "",
                        uninstallable: true,
                        protectionReason: "",
                        icon: nil,
                        latestVersion: ""
                    )
                    lock.lock()
                    casks.append(info)
                    lock.unlock()
                }
            }
        }

        pool.waitUntilAllOperationsAreFinished()

        // 内存计算反向依赖 dependents 与 isLeaf（O(V + E)）
        let installedNames = Set(formulas.map { $0.name })
        var revMap: [String: [String]] = [:]
        for i in formulas.indices {
            formulas[i].dependencies = formulas[i].dependencies.filter { installedNames.contains($0) }.sorted()
            for dep in formulas[i].dependencies {
                revMap[dep, default: []].append(formulas[i].name)
            }
        }
        for i in formulas.indices {
            let rev = (revMap[formulas[i].name] ?? []).sorted()
            formulas[i].dependents = rev
            formulas[i].isLeaf = rev.isEmpty
            if !rev.isEmpty && formulas[i].uninstallable {
                formulas[i].uninstallable = false
                formulas[i].protectionReason = "被 \(rev.prefix(3).joined(separator: "、")) 等依赖"
            }
        }

        let all = (formulas + casks).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return ScanSnapshot(packages: all, scannedAt: Date())
    }

    /// 3) 高速依赖簇构建（自动缓存拓扑供流式体积更新微秒级复用）
    func buildClustersFast(from snapshot: ScanSnapshot) -> [ClusterInfo] {
        let topology = DependencyClusterEngine.buildTopology(from: snapshot)
        ScannerTopologyCacheStore.shared.lock.lock()
        ScannerTopologyCacheStore.shared.lastTopology = topology
        ScannerTopologyCacheStore.shared.lock.unlock()

        var sizesByIndex = [Int64](repeating: -1, count: snapshot.packages.count)
        for (i, pkg) in snapshot.packages.enumerated() {
            sizesByIndex[i] = pkg.size
        }
        return DependencyClusterEngine.materializeClusters(topology: topology, sizesByIndex: sizesByIndex)
    }

    /// 4) 阶段 2 流式并发按包体积 + 单遍 Cellar 聚合 + 实时依赖簇体积更新
    func computeSizesProgressive(
        for targets: [PackageInfo],
        fullSnapshot: ScanSnapshot,
        token: ScanCancellationToken,
        force: Bool = false,
        onProgress: @escaping (PackageSizeStreamUpdate) -> Void
    ) -> ProgressiveSizeBatchResult {
        // 复用或构建依赖簇拓扑（后续每次节流推送均零构图开销）
        let topology: ClusterTopology = {
            ScannerTopologyCacheStore.shared.lock.lock()
            let cached = ScannerTopologyCacheStore.shared.lastTopology
            ScannerTopologyCacheStore.shared.lock.unlock()
            if let cached, cached.indexByName.count == fullSnapshot.packages.count {
                return cached
            }
            let built = DependencyClusterEngine.buildTopology(from: fullSnapshot)
            ScannerTopologyCacheStore.shared.lock.lock()
            ScannerTopologyCacheStore.shared.lastTopology = built
            ScannerTopologyCacheStore.shared.lock.unlock()
            return built
        }()

        let total = targets.count
        var liveSizesByName: [String: Int64] = [:]
        liveSizesByName.reserveCapacity(fullSnapshot.packages.count)
        for pkg in fullSnapshot.packages where pkg.size >= 0 {
            liveSizesByName[pkg.name] = pkg.size
        }

        guard total > 0 else {
            let clusters = DependencyClusterEngine.materializeClusters(topology: topology, sizesByName: liveSizesByName)
            return ProgressiveSizeBatchResult(sizes: [:], cellarSize: nil, caskroomSize: nil, clusters: clusters, wasCancelled: false)
        }

        let pool = OperationQueue()
        pool.name = "com.brewmanager.brew.sizepool"
        pool.maxConcurrentOperationCount = 5
        pool.qualityOfService = .userInitiated

        let lock = NSLock()
        var results: [String: (Int64, String)] = [:]
        var pendingSizes: [String: Int64] = [:]
        var pendingMethods: [String: String] = [:]
        var done = 0
        var lastEmit = Date().timeIntervalSince1970
        var formulaCellarSum: Int64 = 0
        var caskroomSum: Int64 = 0

        let allFormulasTargeted: Bool = {
            let targetNames = Set(targets.filter { $0.kind == "formula" }.map { $0.name })
            let allFormulas = fullSnapshot.packages.filter { $0.kind == "formula" }
            return !allFormulas.isEmpty && allFormulas.allSatisfy { targetNames.contains($0.name) }
        }()
        let allCasksTargeted: Bool = {
            let targetNames = Set(targets.filter { $0.kind == "cask" }.map { $0.name })
            let allCasks = fullSnapshot.packages.filter { $0.kind == "cask" }
            return !allCasks.isEmpty && allCasks.allSatisfy { targetNames.contains($0.name) }
        }()

        for pkg in targets {
            pool.addOperation {
                guard !token.isCancelled else { return }
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

                let (size, method, caskroomPart) = self.measureSinglePackageFast(
                    pkg,
                    token: token,
                    useCache: !force
                )
                guard !token.isCancelled else { return }

                var shouldEmit = false
                var emitPayload: PackageSizeStreamUpdate?

                lock.lock()
                done += 1
                results[pkg.name] = (size, method)
                liveSizesByName[pkg.name] = size
                pendingSizes[pkg.name] = size
                pendingMethods[pkg.name] = method
                if pkg.kind == "formula" {
                    formulaCellarSum += max(0, size)
                } else {
                    caskroomSum += max(0, caskroomPart)
                }

                let now = Date().timeIntervalSince1970
                if done == total || pendingSizes.count >= 8 || (now - lastEmit) >= 0.10 {
                    shouldEmit = true
                    lastEmit = now
                    let clustersNow = DependencyClusterEngine.materializeClusters(
                        topology: topology,
                        sizesByName: liveSizesByName
                    )
                    emitPayload = PackageSizeStreamUpdate(
                        generation: token.generation,
                        done: done,
                        total: total,
                        partialSizes: pendingSizes,
                        partialMethods: pendingMethods,
                        clusters: clustersNow
                    )
                    pendingSizes.removeAll(keepingCapacity: true)
                    pendingMethods.removeAll(keepingCapacity: true)
                }
                lock.unlock()

                if shouldEmit, let payload = emitPayload {
                    onProgress(payload)
                }
            }
        }

        pool.waitUntilAllOperationsAreFinished()

        if token.isCancelled {
            return ProgressiveSizeBatchResult(sizes: [:], cellarSize: nil, caskroomSize: nil, clusters: [], wasCancelled: true)
        }

        let finalClusters = DependencyClusterEngine.materializeClusters(topology: topology, sizesByName: liveSizesByName)
        return ProgressiveSizeBatchResult(
            sizes: results,
            cellarSize: allFormulasTargeted ? formulaCellarSum : nil,
            caskroomSize: allCasksTargeted ? caskroomSum : nil,
            clusters: finalClusters,
            wasCancelled: false
        )
    }

    /// 单包精确分路体积统计：Formula 直扫 Cellar；Cask 分流 pkgutil / artifacts(.app) / Caskroom
    private func measureSinglePackageFast(
        _ pkg: PackageInfo,
        token: ScanCancellationToken,
        useCache: Bool
    ) -> (size: Int64, method: String, caskroomContribution: Int64) {
        let fm = FileManager.default
        if pkg.kind == "formula" {
            let dir = pkg.path.isEmpty ? "\(BrewCore.shared.cellar)/\(pkg.name)" : pkg.path
            let sz = FastAPFSScanner.shared.fastDirectorySize(at: dir, token: token, useCache: useCache)
            return (sz, "cellar", 0)
        }

        // Cask 分路
        let caskroomPath = pkg.path.isEmpty ? "\(BrewCore.shared.caskroom)/\(pkg.name)" : pkg.path
        let caskroomSz = fm.fileExists(atPath: caskroomPath)
            ? FastAPFSScanner.shared.fastDirectorySize(at: caskroomPath, token: token, useCache: useCache)
            : 0

        // 1. pkg 安装型 Cask：高速 pkgutil 文件清单 + 批量 POSIX lstat 去重
        if !pkg.pkgutilIDs.isEmpty {
            let pkgBytes = measurePkgutilReceiptsFast(pkg.pkgutilIDs, token: token)
            if pkgBytes > 0 {
                return (pkgBytes + caskroomSz, "pkgutil", caskroomSz)
            }
        }

        // 2. .app / artifact 安装型 Cask：优先统计不指向 Caskroom 的真实产物路径，防双算
        if !pkg.extraPaths.isEmpty {
            var artifactSum: Int64 = 0
            var countedAny = false
            for ep in pkg.extraPaths {
                guard !token.isCancelled, fm.fileExists(atPath: ep) else { continue }
                if let dest = try? fm.destinationOfSymbolicLink(atPath: ep), dest.contains("/Caskroom/") {
                    continue // 软链指向 Caskroom 本体，不重复计数
                }
                artifactSum += FastAPFSScanner.shared.fastDirectorySize(at: ep, token: token, useCache: useCache)
                countedAny = true
            }
            if countedAny {
                return (artifactSum + caskroomSz, "artifacts", caskroomSz)
            }
        }

        return (caskroomSz, "caskroom", caskroomSz)
    }

    /// 容错高效统计多个 pkgutil 收据实际占用的物理磁盘字节（兼容缺失或 (null) install-location）
    private func measurePkgutilReceiptsFast(_ receiptIDs: [String], token: ScanCancellationToken) -> Int64 {
        var allFilePaths: [String] = []
        let core = BrewCore.shared

        for pkgId in receiptIDs {
            guard !token.isCancelled else { return 0 }

            // 1. 解析 volume 与 install-location（部分老旧或第三方 pkg 缺失 install-location 字段，需容错回退 "/"）
            var basePrefix = "/"
            if let infoRes = try? core.runTool("/usr/sbin/pkgutil", ["--pkg-info-plist", pkgId], timeout: 6),
               infoRes.succeeded,
               let data = infoRes.stdout.data(using: .utf8),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                let vol = (plist["volume"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "/"
                let loc = (plist["install-location"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cleanVol = vol.isEmpty ? "/" : vol
                if loc.isEmpty || loc == "(null)" || loc == "/" {
                    basePrefix = cleanVol
                } else {
                    basePrefix = (cleanVol as NSString).appendingPathComponent(loc)
                }
            }

            // 2. 仅枚举文件列表（--only-files 过滤目录项），交由批量 POSIX lstat 去重计算
            guard let filesRes = try? core.runTool("/usr/sbin/pkgutil", ["--only-files", "--files", pkgId], timeout: 10),
                  filesRes.succeeded else { continue }
            for line in filesRes.stdout.split(separator: "\n") {
                let rel = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rel.isEmpty else { continue }
                let full = (basePrefix as NSString).appendingPathComponent(rel)
                allFilePaths.append(full)
            }
        }

        guard !allFilePaths.isEmpty else { return 0 }
        return FastAPFSScanner.shared.measureFilesBatch(allFilePaths, token: token)
    }
}