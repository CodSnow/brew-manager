import Foundation
import Darwin

enum MemoryPressureLevel: Int, Comparable {
    case normal = 0
    case warning = 1
    case critical = 2

    static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

protocol MemoryEvictable: AnyObject {
    func evictMemory(level: MemoryPressureLevel)
}

/// 全局自有内存治理中枢：监听系统内存压力、协调弱引用缓存驱逐、动态调节并发度并向内核归还空闲堆页
final class AppMemoryGovernance {
    static let shared = AppMemoryGovernance()

    private let lock = NSLock()
    private let listeners = NSHashTable<AnyObject>.weakObjects()
    private var pressureSource: DispatchSourceMemoryPressure?
    private(set) var currentLevel: MemoryPressureLevel = .normal
    var onPressureChanged: ((MemoryPressureLevel) -> Void)?

    private init() {}

    func register(_ target: MemoryEvictable) {
        lock.lock()
        listeners.add(target)
        lock.unlock()
    }

    func startMonitoring() {
        lock.lock()
        if pressureSource != nil {
            lock.unlock()
            return
        }
        let src = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let data = src.data
            let level: MemoryPressureLevel
            if data.contains(.critical) {
                level = .critical
            } else if data.contains(.warning) {
                level = .warning
            } else {
                level = .normal
            }
            self.applyLevel(level)
        }
        src.resume()
        pressureSource = src
        lock.unlock()
    }

    func triggerManualTrim(level: MemoryPressureLevel = .warning) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.applyLevel(level)
        }
    }

    private func applyLevel(_ level: MemoryPressureLevel) {
        lock.lock()
        currentLevel = level
        let targets = listeners.allObjects.compactMap { $0 as? MemoryEvictable }
        let callback = onPressureChanged
        lock.unlock()

        switch level {
        case .normal:
            SharedScanPool.shared.queue.maxConcurrentOperationCount = 5
        case .warning:
            SharedScanPool.shared.queue.maxConcurrentOperationCount = 2
        case .critical:
            SharedScanPool.shared.queue.maxConcurrentOperationCount = 1
        }

        if level >= .warning {
            for target in targets {
                target.evictMemory(level: level)
            }
            malloc_zone_pressure_relief(nil, 0)
        }

        if let callback {
            DispatchQueue.main.async {
                callback(level)
            }
        }
    }
}
