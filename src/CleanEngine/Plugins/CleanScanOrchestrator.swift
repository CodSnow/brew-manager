import Foundation

/// 插件注册中心（Registry Pattern）：集中管理全部特化应用插件与公共深度插件
final class CleanPluginRegistry {

    static let shared = CleanPluginRegistry()

    private let lock = NSLock()
    private var pluginsById: [String: CleanDiscoveryPlugin] = [:]

    private init() {
        registerDefaultPlugins()
    }

    private func registerDefaultPlugins() {
        // 特化应用插件（高优先级 800–950，先于公共扫描抢占专属深层路径）
        register(TelegramMediaCleanPlugin())
        register(WeChatCleanPlugin())
        register(AdobeMediaCacheCleanPlugin())
        register(XcodeDeepSimulatorPlugin())
        register(GitRepositoryCleanPlugin())
        register(JetBrainsDeepCachePlugin())

        // 公共深度与基础扫描插件（中优先级 200–260，自动与高优先级特化插件去重仲裁）
        register(GenericDeepChromiumElectronPlugin())
        register(PublicAppCachesPlugin())
        register(PublicSandboxCachePlugin())
        register(PublicLogsCleanPlugin())
        register(PublicDevAndDownloadsPlugin())
    }

    func register(_ plugin: CleanDiscoveryPlugin) {
        lock.lock()
        pluginsById[plugin.id] = plugin
        lock.unlock()
    }

    func plugin(byId id: String) -> CleanDiscoveryPlugin? {
        lock.lock()
        defer { lock.unlock() }
        return pluginsById[id]
    }

    /// 按优先级降序返回全部已注册插件（特化插件永远排在公共插件之前）
    func orderedPlugins(enabledIds: Set<String>? = nil) -> [CleanDiscoveryPlugin] {
        lock.lock()
        let all = Array(pluginsById.values)
        lock.unlock()
        let filtered = enabledIds.map { ids in all.filter { ids.contains($0.id) } } ?? all
        return filtered.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.id < $1.id
        }
    }
}

/// 统一插件扫描与执行编排器（Facade + Orchestrator）
final class CleanScanOrchestrator {

    static let shared = CleanScanOrchestrator()

    private let stateLock = NSLock()
    private var lastTargetsByItemId: [String: DiscoveredCleanTarget] = [:]

    private init() {}

    /// 5 并发收集全部文件系统插件（继承 BaseFilesystemCleanPlugin）的候选规格，按 priority 降序并做物理实路径去重，
    /// 供 CleanCore.scanProgressive 生成首屏骨架并并发计量
    func collectFilesystemSpecs(
        context: ScanExecutionContext,
        enabledPluginIds: Set<String>? = nil
    ) -> [FilesystemCandidateSpec] {
        let plugins = CleanPluginRegistry.shared.orderedPlugins(enabledIds: enabledPluginIds)
            .compactMap { $0 as? BaseFilesystemCleanPlugin }
        guard !plugins.isEmpty else { return [] }

        var specsByIndex = Array<[FilesystemCandidateSpec]>(repeating: [], count: plugins.count)
        let lock = NSLock()
        let tasks: [() -> Void] = plugins.enumerated().map { idx, plugin in
            return {
                guard !context.token.isCancelled else { return }
                let list = plugin.locateCandidates(context: context)
                guard !list.isEmpty else { return }
                lock.lock()
                specsByIndex[idx] = list
                lock.unlock()
            }
        }
        SharedScanPool.shared.runAll(tasks, token: context.token)

        let deduper = PathDeduplicationGuard()
        var accepted: [FilesystemCandidateSpec] = []
        let fm = FileManager.default
        let guarder = CleanSafetyGuard.shared

        for list in specsByIndex {
            if context.token.isCancelled { break }
            for spec in list {
                let cleanPath = URL(fileURLWithPath: spec.path).standardizedFileURL.path
                guard fm.fileExists(atPath: cleanPath),
                      guarder.isSafeCleanPath(cleanPath),
                      !guarder.isDangerousFileObject(cleanPath) else { continue }
                if deduper.tryClaim(cleanPath) {
                    accepted.append(spec)
                }
            }
        }
        return accepted
    }

    /// 运行全部已注册插件并完成跨插件优先级去重与责任链安全裁决
    func discoverAndEvaluatePlugins(
        context: ScanExecutionContext,
        enabledPluginIds: Set<String>? = nil,
        skipFilesystemPlugins: Bool = false,
        onPluginCompleted: ((_ pluginName: String, _ foundCount: Int) -> Void)? = nil
    ) -> [DiscoveredCleanTarget] {
        let plugins = CleanPluginRegistry.shared.orderedPlugins(enabledIds: enabledPluginIds).filter { p in
            !(skipFilesystemPlugins && (p is BaseFilesystemCleanPlugin))
        }
        guard !plugins.isEmpty else { return [] }

        // 1. 并发执行所有插件的 discover（各插件内部共享全局 5 并发 SharedScanPool）
        let rawLock = NSLock()
        var rawByPlugin: [String: [DiscoveredCleanTarget]] = [:]
        let group = DispatchGroup()

        for plugin in plugins {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                guard !context.token.isCancelled else { return }
                FastAPFSScanner.configureThreadIOPolicy(isBackground: false)
                let hits = plugin.discover(context: context)
                rawLock.lock()
                rawByPlugin[plugin.id] = hits
                rawLock.unlock()
                onPluginCompleted?(plugin.displayName, hits.count)
            }
        }
        group.wait()

        guard !context.token.isCancelled else { return [] }

        // 2. 严格按插件优先级降序执行 PathDeduplicationGuard 仲裁
        let deduper = PathDeduplicationGuard()
        var accepted: [DiscoveredCleanTarget] = []
        for plugin in plugins {
            let hits = rawByPlugin[plugin.id] ?? []
            for hit in hits {
                if deduper.tryClaim(hit.canonicalPath) {
                    accepted.append(hit)
                }
            }
        }

        // 3. 统一经过 SafetyGatePipeline 责任链裁决（Fail-Closed）
        var items = accepted.map { $0.item }
        SafetyGatePipeline.standard.apply(to: &items)
        for i in accepted.indices {
            accepted[i].item = items[i]
        }

        // 4. 缓存目标映射，供执行阶段精准分派至对应插件的自定义执行器
        let map = Dictionary(uniqueKeysWithValues: accepted.map { ($0.item.id, $0) })
        stateLock.lock()
        lastTargetsByItemId = map
        stateLock.unlock()

        return accepted
    }

    /// 执行自定义插件目标（如 Git 仓库维护 / Git LFS 校验清理），在 CleanCore.cleanSelected 持全局锁期间调用
    func executePluginTargetIfOwned(
        itemId: String,
        batch: inout CleanTransactionBatch,
        liveRuntime: FastRuntimeActivitySnapshot,
        onLine: @escaping (String) -> Void
    ) -> Bool? {
        stateLock.lock()
        let target = lastTargetsByItemId[itemId]
        stateLock.unlock()

        guard let target, target.item.cleanKind == "plugin-custom-exec",
              let plugin = CleanPluginRegistry.shared.plugin(byId: target.pluginId) else {
            return nil
        }
        return plugin.executeCustomTarget(target, batch: &batch, liveRuntime: liveRuntime, onLine: onLine)
    }
}
