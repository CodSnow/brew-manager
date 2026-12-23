import Foundation

/// 线程安全的会话级状态仓库：接入 AppMemoryGovernance，在系统内存警告或后台休眠时淘汰非活跃 Tab 快照
final class AppSessionStore: MemoryEvictable {
    static let shared = AppSessionStore()

    private let lock = NSLock()
    var brewSnapshot: ScanSnapshot?
    var clusters: [ClusterInfo] = []
    var pipEnvironments: [PipEnvironment] = []
    var desktopApps: [DesktopAppInfo] = []
    var cachedBrewVersion: String?
    var activeTab: String = "list"

    private init() {
        AppMemoryGovernance.shared.register(self)
    }

    func withLock<T>(_ body: (AppSessionStore) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }

    func evictMemory(level: MemoryPressureLevel) {
        lock.lock()
        defer { lock.unlock() }
        if level >= .warning {
            if activeTab != "cluster" { clusters.removeAll(keepingCapacity: false) }
            if activeTab != "pip" { pipEnvironments.removeAll(keepingCapacity: false) }
            if activeTab != "apps" { desktopApps.removeAll(keepingCapacity: false) }
        }
        if level == .critical {
            if activeTab != "list" && activeTab != "cluster" {
                brewSnapshot = nil
            }
        }
    }
}
