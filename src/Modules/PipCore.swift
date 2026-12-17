import Foundation

/// Python 环境与 pip 包管理层。
///
/// 安全边界：
/// - 只通过「绝对路径的 python 可执行文件」调用，绝不使用 PATH 里的 pip3
///   （PATH 首位可能是宿主助手自带的运行时，动它会破坏助手本身）；
/// - conda / brew 安装的包一律阻断卸载，只在 pip 层面操作用户自装包；
/// - pip / setuptools / wheel 在任何环境都禁止从界面卸载。
final class PipCore {

    static let shared = PipCore()

    private let runner = ProcessRunner.shared
    private let fm = FileManager.default

    /// 核心三件套：任何环境下都不可从界面卸载
    private let alwaysProtected: Set<String> = ["pip", "setuptools", "wheel"]

    private init() {}

    // MARK: - 环境发现（快速，不启动 python）

    func discoverEnvironments() -> [PipEnvironment] {
        var environments: [PipEnvironment] = []

        // brew Python：来自 Homebrew prefix 下真实的 python3.x 可执行文件
        let brewBin = (BrewCore.shared.prefix as NSString).appendingPathComponent("bin")
        if let entries = try? fm.contentsOfDirectory(atPath: brewBin) {
            let pythons = entries
                .filter { $0.hasPrefix("python3.") && !$0.hasSuffix("-config") }
                .sorted(by: >)
            for entry in pythons {
                let path = (brewBin as NSString).appendingPathComponent(entry)
                guard fm.isExecutableFile(atPath: path) else { continue }
                environments.append(PipEnvironment(
                    id: path,
                    name: "brew \(entry)",
                    pythonPath: path,
                    kind: "brew",
                    knownPythonVersion: ""
                ))
            }
        }

        // 系统 Python（Xcode CLT 附带）
        if fm.isExecutableFile(atPath: "/usr/bin/python3") {
            environments.append(PipEnvironment(
                id: "/usr/bin/python3",
                name: "系统 Python /usr/bin",
                pythonPath: "/usr/bin/python3",
                kind: "system",
                knownPythonVersion: ""
            ))
        }

        // conda：常见安装位置，存在才探测
        let home = NSHomeDirectory()
        var seenConda = Set<String>()
        for condaBin in [home + "/miniconda3/bin/conda", home + "/anaconda3/bin/conda",
                         home + "/miniforge3/bin/conda", "/opt/miniconda3/bin/conda",
                         "/opt/anaconda3/bin/conda"] {
            guard fm.isExecutableFile(atPath: condaBin) else { continue }
            let base = ((condaBin as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            guard !seenConda.contains(base) else { continue }
            seenConda.insert(base)

            guard let result = try? runner.runTool(condaBin, ["env", "list"], timeout: 60),
                  result.succeeded else { continue }

            for line in result.stdout.split(separator: "\n") {
                let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

                var name: String
                var envPath: String
                let tokens = trimmed.split(whereSeparator: { $0 == " " })
                if tokens.first?.hasPrefix("/") == true {
                    // 无名环境（项目内嵌 .conda），用路径末段命名
                    envPath = String(tokens[0])
                    let comps = envPath.split(separator: "/")
                    let folder = comps.count >= 2 ? "\(comps[comps.count - 2])/\(comps[comps.count - 1])" : String(comps.last ?? "env")
                    name = folder
                } else if tokens.count >= 2 {
                    name = String(tokens[0])
                    envPath = String(tokens[1])
                } else {
                    continue
                }

                let pythonPath = (envPath as NSString).appendingPathComponent("bin/python")
                guard fm.isExecutableFile(atPath: pythonPath) else { continue }

                let kind = name == "base" ? "conda-base" : "conda-env"
                let displayName = kind == "conda-base" ? "conda base" : "conda · \(name)"
                environments.append(PipEnvironment(
                    id: envPath,
                    name: displayName,
                    pythonPath: pythonPath,
                    kind: kind,
                    knownPythonVersion: ""
                ))
            }
        }

        return environments
    }

    // MARK: - 包列表（点进环境后加载）

    func listPackages(environment: PipEnvironment) throws -> (version: String, packages: [PipPackageInfo]) {
        let python = environment.pythonPath

        // python 版本
        let versionOutput = (try? runner.runTool(python, ["--version"], timeout: 30))?.combined ?? ""
        let pythonVersion = versionOutput
            .replacingOccurrences(of: "Python ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // site-packages 路径
        guard let siteResult = try? runner.runTool(
            python,
            ["-c", "import site; print(site.getsitepackages()[0])"],
            timeout: 30
        ), siteResult.succeeded else {
            return (pythonVersion, [])
        }
        let sitePackages = siteResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // pip 包清单
        guard let pipList = try? runner.runTool(
            python, ["-m", "pip", "list", "--format=json"], timeout: 120
        ), pipList.succeeded,
              let data = pipList.stdout.data(using: .utf8),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return (pythonVersion, [])
        }

        // INSTALLER 标记映射：dist-info 目录去掉版本号后的包名（小写归一）→ installer
        var installerMap: [String: String] = [:]
        if let entries = try? fm.contentsOfDirectory(atPath: sitePackages) {
            for entry in entries where entry.hasSuffix(".dist-info") {
                let key = packageKey(fromDistInfo: entry)
                installerMap[key] = readInstaller(atPath: sitePackages + "/" + entry + "/INSTALLER")
            }
        }

        let sizeMap = buildSitePackagesSizeMap(at: sitePackages)
        var packages: [PipPackageInfo] = []
        for item in raw {
            guard let name = item["name"] as? String else { continue }
            let version = item["version"] as? String ?? ""
            let installer = installerMap[normalize(name)] ?? "unknown"
            let size = sizeMap[normalize(name)] ?? 0

            var uninstallable = true
            var reason = ""
            if alwaysProtected.contains(name.lowercased()) {
                uninstallable = false
                reason = "Python 基础组件"
            } else if installer == "conda" || installer == "condapip" {
                uninstallable = false
                reason = "由 conda 管理，卸载会破坏环境"
            } else if installer == "brew" {
                uninstallable = false
                reason = "是 brew 包的依赖"
            } else if installer == "unknown" {
                uninstallable = false
                reason = "安装来源未知，已保护"
            }

            packages.append(PipPackageInfo(
                id: "\(environment.id)#\(name)",
                name: name,
                version: version,
                size: size,
                installer: installer,
                uninstallable: uninstallable,
                protectionReason: reason,
                outdated: false,
                latestVersion: ""
            ))
        }

        packages.sort {
            if $0.uninstallable != $1.uninstallable { return $0.uninstallable }
            return $0.name.lowercased() < $1.name.lowercased()
        }
        return (pythonVersion, packages)
    }

    /// 检查可更新包（访问 PyPI，较慢，手动触发）
    func checkOutdated(environment: PipEnvironment) -> [PipOutdatedInfo] {
        guard let result = try? runner.runTool(
            environment.pythonPath,
            ["-m", "pip", "list", "--outdated", "--format=json"],
            timeout: 600
        ), result.succeeded,
              let data = result.stdout.data(using: .utf8),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return raw.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            return PipOutdatedInfo(
                name: name,
                version: item["version"] as? String ?? "",
                latestVersion: item["latest_version"] as? String ?? item["latest_file_version"] as? String ?? ""
            )
        }
    }

    // MARK: - 修改操作（卸载 / 更新）

    func uninstall(
        environment: PipEnvironment,
        name: String,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        let command = "\(environment.pythonPath) -m pip uninstall -y \(name)"
        onLine("$ " + command)
        runner.streamTool(
            environment.pythonPath,
            ["-m", "pip", "uninstall", "-y", name],
            timeout: 600,
            environment: pipEnvironmentVars()
        ) { line in
            onLine(line)
        } completion: { code in
            ActionRunner.shared.releaseLock()
            completion(code)
        }
    }

    func upgrade(
        environment: PipEnvironment,
        name: String,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        let command = "\(environment.pythonPath) -m pip install -U \(name)"
        onLine("$ " + command)
        runner.streamTool(
            environment.pythonPath,
            ["-m", "pip", "install", "-U", name],
            timeout: 1800,
            environment: pipEnvironmentVars()
        ) { line in
            onLine(line)
        } completion: { code in
            ActionRunner.shared.releaseLock()
            completion(code)
        }
    }

    // MARK: - 工具

    private func pipEnvironmentVars() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        return env
    }

    private func readInstaller(atPath path: String) -> String {
        guard let data = fm.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return "unknown" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 包名归一化：小写、下划线与连字符等价
    private func normalize(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    /// 从 dist-info 目录名剥离版本：`charset-normalizer-3.3.2` → `charset-normalizer`。
    /// 版本段一定以数字开头，找到第一个数字开头的段即版本起点（包名本身不会以数字段开头）。
    private func packageKey(fromDistInfo entry: String) -> String {
        let base = entry.replacingOccurrences(of: ".dist-info", with: "")
        let comps = base.split(separator: "-").map(String.init)
        var cut = comps.count
        for (index, comp) in comps.enumerated() where comp.first?.isNumber == true {
            cut = index
            break
        }
        let name = cut > 0 ? comps[0..<cut].joined(separator: "-") : base
        return normalize(name)
    }

    /// 统计包在 site-packages 里的体积（目录或单文件模块）
    private func packageSize(sitePackages: String, name: String) -> Int64 {
        let target = normalize(name)
        guard let entries = try? fm.contentsOfDirectory(atPath: sitePackages) else { return 0 }

        for entry in entries {
            if entry.hasSuffix(".dist-info") || entry.hasSuffix(".egg-info")
                || entry.hasSuffix(".egg-link") { continue }
            if normalize(entry) == target {
                let path = sitePackages + "/" + entry
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    return Scanner.directorySize(path)
                }
                if let attrs = try? fm.attributesOfItem(atPath: path),
                   let size = attrs[.size] as? NSNumber {
                    return size.int64Value
                }
            }
        }

        // 旧式包目录带版本号（如 six-1.15.0）
        for entry in entries where entry.hasSuffix(".dist-info") {
            let base = entry.replacingOccurrences(of: ".dist-info", with: "")
            let comps = base.split(separator: "-")
            guard comps.count >= 3 else { continue }
            let pkgPart = comps[0..<comps.count - 2].joined(separator: "-")
            if normalize(String(pkgPart)) == target {
                let path = sitePackages + "/" + pkgPart
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                    return Scanner.directorySize(path)
                }
            }
        }
        return 0
    }
}

// MARK: - 6.14 单遍 site-packages 体积聚合引擎（消除 O(P × E) 重复列目录）

extension PipCore {

    /// 单遍扫描整个 site-packages 目录，构建 O(1) 包名 → 精确物理体积查找表，
    /// 并读取 .dist-info/top_level.txt 精准还原异名模块（如 Pillow -> PIL、PyYAML -> yaml）。
    func buildSitePackagesSizeMap(at sitePackages: String, token: ScanCancellationToken? = nil) -> [String: Int64] {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let fm = FileManager.default

        // 1. 单遍 getattrlistbulk 扫描 site-packages，顺带拿到全部一级目录与 .py/.so 模块体积
        let scanRes = FastAPFSScanner.shared.scanDirectory(
            at: sitePackages,
            token: token,
            maxEntries: 800_000,
            maxDepth: 24,
            collectTopLevelChildren: true
        )
        guard !scanRes.wasCancelled else { return [:] }

        var sizeByNormEntry: [String: Int64] = [:]
        sizeByNormEntry.reserveCapacity(scanRes.topLevelChildren.count)
        var distInfoEntries: [TopLevelChildMetric] = []

        for child in scanRes.topLevelChildren {
            let name = child.name
            if name.hasSuffix(".dist-info") {
                distInfoEntries.append(child)
                continue
            }
            if name.hasSuffix(".egg-info") || name.hasSuffix(".egg-link") || name == "__pycache__" {
                continue
            }
            let stem = stripPythonModuleSuffix(name)
            let norm = normalizePipKey(stem)
            sizeByNormEntry[norm, default: 0] += child.allocatedSize
        }

        // 2. 结合每个 .dist-info 的 top_level.txt 汇总精准包体积（包含 dist-info 自身元数据体积）
        var packageSizes: [String: Int64] = sizeByNormEntry
        for dist in distInfoEntries {
            guard token?.isCancelled != true else { break }
            let pkgKey = extractDistInfoPackageKey(dist.name)
            let topLevelPath = (dist.path as NSString).appendingPathComponent("top_level.txt")

            if let data = fm.contents(atPath: topLevelPath),
               let text = String(data: data, encoding: .utf8) {
                var sum = dist.allocatedSize
                var matched = Set<String>()
                for line in text.split(separator: "\n") {
                    let mod = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !mod.isEmpty else { continue }
                    let topSeg = mod.split(separator: "/").first.map(String.init) ?? mod
                    let normMod = normalizePipKey(topSeg)
                    if matched.insert(normMod).inserted, let modSize = sizeByNormEntry[normMod] {
                        sum += modSize
                    }
                }
                if sum > dist.allocatedSize {
                    packageSizes[pkgKey] = sum
                } else if let direct = sizeByNormEntry[pkgKey] {
                    packageSizes[pkgKey] = direct + dist.allocatedSize
                }
            } else if let direct = sizeByNormEntry[pkgKey] {
                packageSizes[pkgKey] = direct + dist.allocatedSize
            }
        }

        return packageSizes
    }

    private func normalizePipKey(_ raw: String) -> String {
        raw.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    private func stripPythonModuleSuffix(_ entry: String) -> String {
        if entry.hasSuffix(".py") {
            return String(entry.dropLast(3))
        }
        if let dotRange = entry.range(of: ".cpython-") {
            return String(entry[..<dotRange.lowerBound])
        }
        if entry.hasSuffix(".so") {
            return String(entry.dropLast(3))
        }
        return entry
    }

    private func extractDistInfoPackageKey(_ distInfoName: String) -> String {
        let base = distInfoName.replacingOccurrences(of: ".dist-info", with: "")
        let comps = base.split(separator: "-").map(String.init)
        var cut = comps.count
        for (i, c) in comps.enumerated() where c.first?.isNumber == true {
            cut = i
            break
        }
        let rawName = cut > 0 ? comps[0..<cut].joined(separator: "-") : base
        return normalizePipKey(rawName)
    }
}