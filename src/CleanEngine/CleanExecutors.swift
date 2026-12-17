import Foundation

/// 异构清理执行上下文：统一携带当前事务批次、实时运行态快照（TOCTOU 复检）与审计回调
struct CleanExecutionContext {
    var batch: CleanTransactionBatch
    let storageMode: CleanStorageMode
    let brewSnapshot: ScanSnapshot?
    let liveFastRuntime: FastRuntimeActivitySnapshot
    let liveRuntime: RuntimeActivitySnapshot
    let bundlePathsById: [String: String]
    let childrenByParentId: [String: CleanChildItem]
    let onLine: (String) -> Void
}

/// 6.17.1 异构清理执行策略协议（Command / Executor Strategy）
protocol CleanExecutor {
    var name: String { get }
    func canExecute(item: CleanCategoryItem) -> Bool
    /// 返回 true 表示本项处理成功（或安全跳过），false 表示失败需要计入 failed
    func execute(item: CleanCategoryItem, childPaths: [String]?, context: inout CleanExecutionContext) -> Bool
}

/// 文件系统可逆隔离区清理执行器：负责 skeleton-leaf-clean / trash-dir / trash-file 及其子项清理
final class SkeletonQuarantineExecutor: CleanExecutor {
    let name = "SkeletonQuarantineExecutor"

    func canExecute(item: CleanCategoryItem) -> Bool {
        switch item.cleanKind {
        case "skeleton-leaf-clean", "trash-dir", "trash-file":
            return true
        default:
            return false
        }
    }

    func execute(item: CleanCategoryItem, childPaths: [String]?, context: inout CleanExecutionContext) -> Bool {
        let guarder = CleanSafetyGuard.shared
        let fm = FileManager.default
        let cleanCore = CleanCore.shared
        let quarantine = CleanQuarantineManager.shared

        let bp = context.bundlePathsById[item.id]
        let extraProcs: Set<String> = item.id.hasPrefix("sys:xcode-derived")
            ? ["xcode", "xcodebuild", "sourcekitservice", "swift-frontend", "clang"]
            : (item.id == "sys:pip" ? ["pip", "pip3", "python", "python3"] : [])

        if item.category == "downloads" {
            let realLower = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path.lowercased()
            if context.liveRuntime.mountedImagePaths.contains(realLower)
                || context.liveRuntime.mountedImagePaths.contains(item.path.lowercased()) {
                context.onLine("⚠ 已安全跳过（磁盘映像正处于挂载状态）：\(item.name)")
                return true
            }
        }

        if guarder.isAppOrToolRunning(
            appId: item.appId,
            bundlePath: bp,
            itemPath: item.path,
            extraProcessNames: extraProcs,
            runtime: context.liveRuntime
        ) || context.liveFastRuntime.hasOpenHandleFast(under: item.path)
            || ((item.category == "browser" || item.category == "apps") && guarder.hasActiveSQLiteWAL(in: item.path, withinSeconds: 120)) {
            context.onLine("⚠ 已安全跳过（执行前复检到应用/进程处于运行状态、持有句柄或 WAL 活跃）：\(item.name)")
            return true
        }

        if let subPaths = childPaths {
            var ok = true
            let allowedChildren = context.childrenByParentId
            for cp in subPaths {
                guard allowedChildren[cp] != nil,
                      guarder.isSafeCleanPath(cp),
                      !guarder.isDangerousFileObject(cp),
                      !context.liveFastRuntime.hasOpenHandleFast(under: cp) else {
                    context.onLine("⚠ 安全拦截：已跳过非受控、活跃或危险路径 \(cp)")
                    ok = false
                    continue
                }
                guard fm.fileExists(atPath: cp) else { continue }
                let sz = allowedChildren[cp]?.size ?? 0
                do {
                    let tx = try quarantine.stageEntry(
                        batchId: context.batch.batchId,
                        originalPath: cp,
                        itemId: item.id,
                        appId: item.appId,
                        appName: item.appName,
                        category: item.category,
                        size: sz,
                        storageMode: context.storageMode
                    )
                    context.batch.items.append(tx)
                    cleanCore.appendCleanAuditLog(
                        batchId: context.batch.batchId, id: item.id, path: cp,
                        stored: tx.storedPath, size: sz, status: "staged-\(context.storageMode.rawValue)"
                    )
                    context.onLine("✓ 已安全隔离（可一键撤销）：\((cp as NSString).lastPathComponent)")
                } catch {
                    cleanCore.appendCleanAuditLog(
                        batchId: context.batch.batchId, id: item.id, path: cp,
                        stored: "", size: sz, status: "failed:\(error.localizedDescription)"
                    )
                    context.onLine("✗ 清理失败 \(cp)：\(error.localizedDescription)")
                    ok = false
                }
            }
            return ok
        }

        if item.cleanKind == "skeleton-leaf-clean" {
            let res = cleanCore.cleanDirectoryPreservingSkeleton(
                item: item,
                batchId: context.batch.batchId,
                storageMode: context.storageMode,
                runtime: context.liveRuntime,
                onLine: context.onLine
            )
            context.batch.items.append(contentsOf: res.staged)
            return res.failedCount == 0
        }

        guard guarder.isSafeCleanPath(item.path),
              !guarder.isDangerousFileObject(item.path),
              !context.liveFastRuntime.hasOpenHandleFast(under: item.path),
              !context.liveRuntime.hasOpenHandle(under: item.path) else {
            context.onLine("⚠ 安全拦截：已跳过危险或占用路径 \(item.path)")
            return false
        }
        guard fm.fileExists(atPath: item.path) else { return true }
        do {
            let tx = try quarantine.stageEntry(
                batchId: context.batch.batchId,
                originalPath: item.path,
                itemId: item.id,
                appId: item.appId,
                appName: item.appName,
                category: item.category,
                size: item.size,
                storageMode: context.storageMode
            )
            context.batch.items.append(tx)
            cleanCore.appendCleanAuditLog(
                batchId: context.batch.batchId, id: item.id, path: item.path,
                stored: tx.storedPath, size: item.size, status: "staged-\(context.storageMode.rawValue)"
            )
            context.onLine("✓ 已安全隔离：\(item.name)（可一键撤销）")
            return true
        } catch {
            cleanCore.appendCleanAuditLog(
                batchId: context.batch.batchId, id: item.id, path: item.path,
                stored: "", size: item.size, status: "failed:\(error.localizedDescription)"
            )
            context.onLine("✗ 清理失败 \(item.name)：\(error.localizedDescription)")
            return false
        }
    }
}

/// 插件自定义 CLI / 维护命令执行器：负责 git maintenance / git lfs prune / git worktree prune 等
final class GitMaintenanceExecutor: CleanExecutor {
    let name = "GitMaintenanceExecutor"

    func canExecute(item: CleanCategoryItem) -> Bool {
        item.cleanKind == "plugin-custom-exec"
    }

    func execute(item: CleanCategoryItem, childPaths: [String]?, context: inout CleanExecutionContext) -> Bool {
        return CleanScanOrchestrator.shared.executePluginTargetIfOwned(
            itemId: item.id,
            batch: &context.batch,
            liveRuntime: context.liveFastRuntime,
            onLine: context.onLine
        ) ?? false
    }
}

/// Homebrew 原生 CLI 维护执行器：负责 brew cleanup / brew cleanup --prune=all / brew autoremove
final class BrewCliExecutor: CleanExecutor {
    let name = "BrewCliExecutor"

    func canExecute(item: CleanCategoryItem) -> Bool {
        switch item.cleanKind {
        case "brew-cleanup", "brew-cleanup-all", "brew-autoremove":
            return true
        default:
            return false
        }
    }

    func execute(item: CleanCategoryItem, childPaths: [String]?, context: inout CleanExecutionContext) -> Bool {
        if item.cleanKind == "brew-cleanup" || item.cleanKind == "brew-cleanup-all" {
            let pruneAll = (item.cleanKind == "brew-cleanup-all")
            context.batch.cliCommands.append(pruneAll ? "HOMEBREW_NO_AUTOREMOVE=1 brew cleanup --prune=all" : "HOMEBREW_NO_AUTOREMOVE=1 brew cleanup")
            let sem = DispatchSemaphore(value: 0)
            var exitCode: Int32 = 1
            ActionRunner.shared.runCleanupHoldingLock(pruneAll: pruneAll, onLine: context.onLine) { code in
                exitCode = code
                sem.signal()
            }
            sem.wait()
            return exitCode == 0
        }

        if item.cleanKind == "brew-autoremove" {
            let sem = DispatchSemaphore(value: 0)
            var exitCode: Int32 = 1
            var removedRecords: [BrewRemovedRecord] = []
            ActionRunner.shared.runAutoremoveHoldingLock(snapshot: context.brewSnapshot, onLine: context.onLine) { code, removed in
                exitCode = code
                removedRecords = removed
                sem.signal()
            }
            sem.wait()
            context.batch.brewRemovedFormulae.append(contentsOf: removedRecords)
            if !removedRecords.isEmpty {
                let reinstallCmd = "brew install " + removedRecords.map { $0.name }.joined(separator: " ")
                context.batch.cliCommands.append("恢复命令：\(reinstallCmd)")
            }
            return exitCode == 0
        }

        return false
    }
}

/// 异构清理执行分派器：按策略列表统一分派清理执行
final class CleanExecutorDispatcher {
    static let shared = CleanExecutorDispatcher()

    let executors: [CleanExecutor]

    init(executors: [CleanExecutor] = [
        SkeletonQuarantineExecutor(),
        GitMaintenanceExecutor(),
        BrewCliExecutor()
    ]) {
        self.executors = executors
    }

    func execute(item: CleanCategoryItem, childPaths: [String]?, context: inout CleanExecutionContext) -> Bool {
        guard let executor = executors.first(where: { $0.canExecute(item: item) }) else {
            return true
        }
        return executor.execute(item: item, childPaths: childPaths, context: &context)
    }
}
