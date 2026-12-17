import Foundation

/// npm / npx 生态与工具数据目录管理。
///
/// 对象全部是「可再生的缓存」：
/// - ~/.npm/_npx/<hash>/   npx 按需运行工具的副本（删了下次 npx 重新下载）
/// - ~/.npm/_cacache       npm 下载缓存（官方 npm cache clean 清理）
/// - <project>/.gitnexus   gitnexus 索引数据（删了重新 analyze 重建）
/// 不触碰任何真实安装；TeleAgent 的 npm 全局目录标记为受保护。
final class NpmCore {

    static let shared = NpmCore()

    private let runner = ProcessRunner.shared
    private let fm = FileManager.default
    private let stateQueue = DispatchQueue(label: "com.brewmanager.npmcore.state")
    private var scannedGitnexusDirs = Set<String>()

    private init() {}

    // MARK: - 扫描

    /// npx 运行缓存 + npm 下载缓存概览
    func overview() -> NpmCacheOverview {
        let npxRoot = NSHomeDirectory() + "/.npm/_npx"
        var entries: [NpxCacheEntry] = []
        var total: Int64 = 0

        if let hashes = try? fm.contentsOfDirectory(atPath: npxRoot) {
            for hash in hashes.sorted() {
                let dir = (npxRoot as NSString).appendingPathComponent(hash)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }

                let size = Scanner.directorySize(dir)
                let (packages, description) = describeNpxEntry(dir)
                let modified = modifiedDate(dir)
                total += size
                entries.append(NpxCacheEntry(
                    hash: hash,
                    packages: packages,
                    size: size,
                    modifiedAt: modified,
                    description: description
                ))
            }
        }
        entries.sort { $0.size > $1.size }

        let cacache = NSHomeDirectory() + "/.npm/_cacache"
        let globalPrefix = detectGlobalPrefix()

        let protected = globalPrefix.contains("/TeleAgent/")
        return NpmCacheOverview(
            npxEntries: entries,
            npxTotal: total,
            cacacheSize: Scanner.directorySize(cacache),
            cacacheModifiedAt: modifiedDate(cacache),
            globalPrefix: globalPrefix,
            globalProtected: protected,
            globalNote: protected
                ? "TeleAgent 运行时目录，受保护不可清理"
                : "npm 全局安装目录"
        )
    }

    /// gitnexus 注册表 + 各项目数据目录。
    /// 注册表之外的孤立 .gitnexus 目录（如手动改 HOME 跑过、注册表被清）一并返回，标记 valid=false。
    /// 6.14 提速改造：使用 UnifiedFastSearchEngine 剪枝查找 + 5 并发 FastAPFSScanner + ScanCancellationToken。
    func gitnexusData(token: ScanCancellationToken? = nil) -> [ToolDataEntry] {
        if token?.isCancelled == true { return [] }
        let registryPath = NSHomeDirectory() + "/.gitnexus/registry.json"

        struct RawGitnexusCandidate {
            let projectName: String
            let projectPath: String
            let dataDir: String
            let indexedAt: String
            let valid: Bool
            let files: Int
            let nodes: Int
            let skipEmpty: Bool
        }

        var candidates: [RawGitnexusCandidate] = []
        if let data = fm.contents(atPath: registryPath),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for item in raw {
                if token?.isCancelled == true { return [] }
                guard let name = item["name"] as? String,
                      let projectPath = item["path"] as? String else { continue }
                let storagePath = (item["storagePath"] as? String)
                    ?? (projectPath as NSString).appendingPathComponent(".gitnexus")
                let stats = item["stats"] as? [String: Any] ?? [:]
                candidates.append(RawGitnexusCandidate(
                    projectName: name,
                    projectPath: projectPath,
                    dataDir: storagePath,
                    indexedAt: (item["indexedAt"] as? String ?? "").prefix(10).description,
                    valid: fm.fileExists(atPath: projectPath),
                    files: (stats["files"] as? Int) ?? 0,
                    nodes: (stats["nodes"] as? Int) ?? 0,
                    skipEmpty: false
                ))
            }
        }

        // 未注册的孤立目录：使用 UnifiedFastSearchEngine 剪枝并发查找（跳过 node_modules / .venv 等）
        let registered = Set(candidates.map { standardize($0.dataDir) })
        let projectRoots = [
            NSHomeDirectory() + "/Documents/GitHub",
            NSHomeDirectory() + "/Documents/gitlab"
        ].filter { fm.fileExists(atPath: $0) }

        if !projectRoots.isEmpty && token?.isCancelled != true {
            var policy = DirectoryPrunePolicy.gitWorkspaceDefault
            policy.maxDepth = 3
            policy.stopDescendingAfterMatch = false
            for root in projectRoots {
                if token?.isCancelled == true { return [] }
                let matched = UnifiedFastSearchEngine.shared.findDirectories(
                    under: root,
                    policy: policy,
                    token: token,
                    matchDirPredicate: { _, dirName, _ in dirName == ".gitnexus" }
                )
                for hit in matched {
                    if token?.isCancelled == true { return [] }
                    let dataDir = hit.path
                    guard !registered.contains(standardize(dataDir)) else { continue }
                    let dir = (dataDir as NSString).deletingLastPathComponent
                    let comps = dir.split(separator: "/").map(String.init)
                    let projectName = comps.count >= 2 ? comps[comps.count - 2] + "/" + comps[comps.count - 1] : (comps.last ?? dir)
                    candidates.append(RawGitnexusCandidate(
                        projectName: "（未注册）" + projectName,
                        projectPath: dir,
                        dataDir: dataDir,
                        indexedAt: "",
                        valid: false,
                        files: 0,
                        nodes: 0,
                        skipEmpty: true
                    ))
                }
            }
        }

        guard !candidates.isEmpty, token?.isCancelled != true else { return [] }

        var results: [ToolDataEntry?] = Array(repeating: nil, count: candidates.count)
        let lock = NSLock()
        let pool = OperationQueue()
        pool.name = "com.brewmanager.npm.gitnexus"
        pool.maxConcurrentOperationCount = 5
        pool.qualityOfService = .userInitiated

        for (idx, c) in candidates.enumerated() {
            pool.addOperation {
                if token?.isCancelled == true { return }
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                let size = FastAPFSScanner.shared.fastDirectorySize(
                    at: c.dataDir,
                    token: token,
                    useCache: true,
                    maxEntries: 300_000,
                    maxDepth: 16
                )
                if token?.isCancelled == true { return }
                if c.skipEmpty && size <= 0 { return }
                let entry = ToolDataEntry(
                    tool: "gitnexus",
                    projectName: c.projectName,
                    projectPath: c.projectPath,
                    dataDir: c.dataDir,
                    size: size,
                    indexedAt: c.indexedAt,
                    valid: c.valid,
                    files: c.files,
                    nodes: c.nodes
                )
                lock.lock()
                results[idx] = entry
                lock.unlock()
            }
        }
        pool.waitUntilAllOperationsAreFinished()
        if token?.isCancelled == true { return [] }

        let sorted = results.compactMap { $0 }.sorted { $0.size > $1.size }
        stateQueue.sync {
            scannedGitnexusDirs = Set(sorted.map { standardize($0.dataDir) })
        }
        return sorted
    }

    private func standardize(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// 枚举目录树（含起点）
    private func enumerateDirs(_ root: String, maxDepth: Int) -> [String] {
        var result: [String] = [root]
        var frontier = [root]
        for _ in 0..<maxDepth {
            var next: [String] = []
            for dir in frontier {
                guard let subs = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for sub in subs where !sub.hasPrefix(".") {
                    let path = (dir as NSString).appendingPathComponent(sub)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                        result.append(path)
                        next.append(path)
                    }
                }
            }
            frontier = next
        }
        return result
    }

    // MARK: - 删除操作（全部带确认 + 备份）

    /// 删除一个 npx 缓存条目（可再生缓存，下次 npx 重新下载）
    func deleteNpxEntry(hash: String, onLine: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        // hash 只允许十六进制字符，防止路径拼接被注入
        guard hash.allSatisfy({ $0.isHexDigit }), hash.count == 16 else {
            onLine("非法的缓存条目标识")
            ActionRunner.shared.releaseLock()
            completion(1)
            return
        }
        let dir = (NSHomeDirectory() + "/.npm/_npx" as NSString).appendingPathComponent(hash)
        guard fm.fileExists(atPath: dir) else {
            onLine("条目不存在，可能已被删除")
            ActionRunner.shared.releaseLock()
            completion(1)
            return
        }
        onLine("$ rm -rf ~/.npm/_npx/\(hash)")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.fm.removeItem(atPath: dir)
                onLine("✓ 已删除，npx 下次运行该工具时会重新下载")
                ActionRunner.shared.releaseLock()
                completion(0)
            } catch {
                onLine("✗ 删除失败：\(error.localizedDescription)")
                ActionRunner.shared.releaseLock()
                completion(1)
            }
        }
    }

    /// 清理 npm 下载缓存（官方命令）
    func cleanCacache(onLine: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        guard let npm = findNpm() else {
            onLine("未找到 npm 可执行文件")
            ActionRunner.shared.releaseLock()
            completion(1)
            return
        }
        onLine("$ npm cache clean --force")
        runner.streamTool(
            npm,
            ["cache", "clean", "--force"],
            timeout: 600,
            environment: runner.baseEnvironmentForTools()
        ) { line in
            onLine(line)
        } completion: { code in
            ActionRunner.shared.releaseLock()
            completion(code)
        }
    }

    /// 删除一个项目的 gitnexus 数据目录，并同步反注册（先备份 registry.json）
    func deleteGitnexusData(
        entry: ToolDataEntry,
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        let registryPath = NSHomeDirectory() + "/.gitnexus/registry.json"

        let stdDir = standardize(entry.dataDir)
        let allowed = stateQueue.sync { scannedGitnexusDirs.contains(stdDir) }
        let homeReal = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        let parentReal = URL(fileURLWithPath: (stdDir as NSString).deletingLastPathComponent).resolvingSymlinksInPath().path
        let leafName = (stdDir as NSString).lastPathComponent

        guard allowed,
              leafName == ".gitnexus",
              parentReal.hasPrefix(homeReal + "/"),
              !CleanSafetyGuard.shared.isDangerousFileObject(stdDir) else {
            onLine("⚠ 安全拦截：拒绝清理非受控或未经扫描的索引路径 \(entry.dataDir)")
            ActionRunner.shared.releaseLock()
            completion(1)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ActionRunner.shared.releaseLock() }
            do {
                if self.fm.fileExists(atPath: registryPath) {
                    let backup = registryPath + ".backup-" + String(Int(Date().timeIntervalSince1970))
                    try self.fm.copyItem(atPath: registryPath, toPath: backup)
                    onLine("✓ 注册表已备份：\(backup)")
                }

                if self.fm.fileExists(atPath: stdDir) {
                    var batch = CleanQuarantineManager.shared.beginBatch(storageMode: .quarantine)
                    let tx = try CleanQuarantineManager.shared.stageEntry(
                        batchId: batch.batchId,
                        originalPath: stdDir,
                        itemId: "gitnexus:\(entry.projectName)",
                        appId: "tool:gitnexus",
                        appName: "Gitnexus (\(entry.projectName))",
                        category: "system",
                        size: Scanner.directorySize(stdDir),
                        storageMode: .quarantine
                    )
                    batch.items.append(tx)
                    batch.summary = "Gitnexus 索引清理：\(entry.projectName)"
                    CleanQuarantineManager.shared.commitBatch(batch)
                    onLine("✓ 已将索引目录安全移入隔离区（可一键撤销）：\(stdDir)")
                } else {
                    onLine("· 索引目录不存在（可能已被手动删除）")
                }

                if let data = self.fm.contents(atPath: registryPath),
                   var items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    let before = items.count
                    items.removeAll { ($0["path"] as? String) == entry.projectPath }
                    if items.count != before,
                       let updated = try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys]) {
                        try updated.write(to: URL(fileURLWithPath: registryPath), options: .atomic)
                        onLine("✓ 已从注册表移除（\(before) → \(items.count) 条）")
                    }
                }

                onLine("完成：该项目如需再用 gitnexus，可在恢复中心一键还原或重新 analyze")
                completion(0)
            } catch {
                onLine("✗ 失败：\(error.localizedDescription)（注册表备份可恢复）")
                completion(1)
            }
        }
    }

    // MARK: - 工具

    /// 读 npx 条目的 package.json：依赖的工具包名
    private func describeNpxEntry(_ dir: String) -> ([String], String) {
        let manifest = (dir as NSString).appendingPathComponent("package.json")
        guard let data = fm.contents(atPath: manifest),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], "无法识别（无 package.json）")
        }
        let deps = (raw["dependencies"] as? [String: Any]) ?? [:]
        let names = Array(deps.keys).sorted()
        return (names, names.isEmpty ? "（空条目）" : names.joined(separator: ", "))
    }

    private func modifiedDate(_ path: String) -> Double? {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return date.timeIntervalSince1970
    }

    /// npm 全局前缀：优先 npm config，找不到则退回常见路径
    private func detectGlobalPrefix() -> String {
        if let npm = findNpm(),
           let result = try? runner.runTool(npm, ["prefix", "-g"], timeout: 30),
           result.succeeded {
            let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        let cachePrefix = NSHomeDirectory() + "/.cache/TeleAgent/npm-global"
        if fm.fileExists(atPath: cachePrefix) { return cachePrefix }
        return NSHomeDirectory() + "/.npm-global"
    }

    /// 找 npm：绝对路径探测，避免 PATH 干扰
    private func findNpm() -> String? {
        let candidates = [
            NSHomeDirectory() + "/.cache/TeleAgent/npm-global/bin/npm",
            "/opt/homebrew/bin/npm",
            "/usr/local/bin/npm"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }
}

// MARK: - 6.14 NpmCore 5 并发 FastAPFSScanner 提速扩展

extension NpmCore {

    /// 5 并发高速扫描 ~/.npm/_npx/<hash> 与 ~/.npm/_cacache（替换原单线程串行 overview()）
    func overviewFast(token: ScanCancellationToken? = nil) -> NpmCacheOverview {
        FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
        let fm = FileManager.default
        let npxRoot = NSHomeDirectory() + "/.npm/_npx"
        let cacache = NSHomeDirectory() + "/.npm/_cacache"

        let pool = OperationQueue()
        pool.name = "com.brewmanager.npm.sizepool"
        pool.maxConcurrentOperationCount = 5
        pool.qualityOfService = .userInitiated

        let lock = NSLock()
        var entries: [NpxCacheEntry] = []
        var npxTotal: Int64 = 0
        var cacacheSize: Int64 = 0
        var globalPrefix = NSHomeDirectory() + "/.npm-global"

        // 并发任务 A：扫描 _cacache
        pool.addOperation {
            guard token?.isCancelled != true else { return }
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
            let sz = FastAPFSScanner.shared.fastDirectorySize(at: cacache, token: token, useCache: true)
            lock.lock()
            cacacheSize = sz
            lock.unlock()
        }

        // 并发任务 B：并行扫描全部 _npx/<hash> 条目
        if let hashes = try? fm.contentsOfDirectory(atPath: npxRoot) {
            for hash in hashes.sorted() {
                let dir = (npxRoot as NSString).appendingPathComponent(hash)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }

                pool.addOperation {
                    guard token?.isCancelled != true else { return }
                    FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                    let res = FastAPFSScanner.shared.scanDirectory(
                        at: dir,
                        token: token,
                        maxEntries: 400_000,
                        maxDepth: 24,
                        collectTopLevelChildren: false
                    )
                    guard !res.wasCancelled else { return }
                    let (packages, desc) = Self.readNpxManifest(in: dir)
                    let modified = (try? fm.attributesOfItem(atPath: dir))?[.modificationDate] as? Date
                    let entry = NpxCacheEntry(
                        hash: hash,
                        packages: packages,
                        size: res.totalAllocatedSize,
                        modifiedAt: modified?.timeIntervalSince1970,
                        description: desc
                    )
                    lock.lock()
                    entries.append(entry)
                    npxTotal += res.totalAllocatedSize
                    lock.unlock()
                }
            }
        }

        // 并发任务 C：异步解析 npm prefix -g，不阻塞磁盘体积统计
        pool.addOperation {
            guard token?.isCancelled != true else { return }
            let cachePrefix = NSHomeDirectory() + "/.cache/TeleAgent/npm-global"
            if fm.fileExists(atPath: cachePrefix) {
                lock.lock(); globalPrefix = cachePrefix; lock.unlock()
            } else if let npm = ["/opt/homebrew/bin/npm", "/usr/local/bin/npm"].first(where: { fm.isExecutableFile(atPath: $0) }),
                      let res = try? ProcessRunner.shared.runTool(npm, ["prefix", "-g"], timeout: 10),
                      res.succeeded {
                let val = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    lock.lock(); globalPrefix = val; lock.unlock()
                }
            }
        }

        pool.waitUntilAllOperationsAreFinished()
        entries.sort { $0.size > $1.size }

        let cacacheMod = ((try? fm.attributesOfItem(atPath: cacache))?[.modificationDate] as? Date)?.timeIntervalSince1970
        let protected = globalPrefix.contains("/TeleAgent/")
        return NpmCacheOverview(
            npxEntries: entries,
            npxTotal: npxTotal,
            cacacheSize: cacacheSize,
            cacacheModifiedAt: cacacheMod,
            globalPrefix: globalPrefix,
            globalProtected: protected,
            globalNote: protected ? "TeleAgent 运行时目录，受保护不可清理" : "npm 全局安装目录"
        )
    }

    private static func readNpxManifest(in dir: String) -> ([String], String) {
        let manifest = (dir as NSString).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: manifest),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], "无法识别（无 package.json）")
        }
        let deps = (raw["dependencies"] as? [String: Any]) ?? [:]
        let names = Array(deps.keys).sorted()
        return (names, names.isEmpty ? "（空条目）" : names.joined(separator: ", "))
    }
}