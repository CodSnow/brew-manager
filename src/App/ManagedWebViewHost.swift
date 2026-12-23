import Foundation
import WebKit

/// 弱引用桥接适配器：打破 WKUserContentController -> AppDelegate 强引用循环
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// 高频日志批流合并器：每 100ms 将多行日志打包为单次 { lines: [...] } 推送至 WebView，大幅削减 IPC 频率
final class StreamLineCoalescer {
    private let lock = NSLock()
    private var pending: [String: [String]] = [:]
    private var scheduled = false
    private let flushInterval: TimeInterval
    private let onFlush: (String, [String]) -> Void

    init(flushInterval: TimeInterval = 0.10, onFlush: @escaping (String, [String]) -> Void) {
        self.flushInterval = flushInterval
        self.onFlush = onFlush
    }

    func append(id: String, line: String) {
        lock.lock()
        pending[id, default: []].append(line)
        if pending[id]!.count > 400 {
            pending[id]!.removeFirst(pending[id]!.count - 400)
        }
        let shouldSchedule = !scheduled
        if shouldSchedule { scheduled = true }
        lock.unlock()

        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
                self?.flushAll()
            }
        }
    }

    func flush(id: String) {
        lock.lock()
        let lines = pending.removeValue(forKey: id) ?? []
        lock.unlock()
        if !lines.isEmpty {
            onFlush(id, lines)
        }
    }

    private func flushAll() {
        lock.lock()
        let snapshot = pending
        pending.removeAll()
        scheduled = false
        lock.unlock()

        for (id, lines) in snapshot where !lines.isEmpty {
            onFlush(id, lines)
        }
    }
}

/// 零中间字典 JSON 编码器：跳过 Encodable -> JSONSerialization -> String 的双份堆拷贝
enum BridgeJSONCodec {
    private static let encoder = JSONEncoder()

    static func encodeToJSONString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// 受控 WebView 宿主：配置非持久化数据存储、注册 brew-icon:// 协议、崩塌自动恢复、内存压力联动
final class ManagedWebViewHost: NSObject, WKNavigationDelegate, MemoryEvictable {
    let webView: WKWebView
    private weak var controller: WKUserContentController?
    private let handlerName: String
    private var crashTimestamps: [Date] = []
    var onDidFinishNavigation: ((WKWebView) -> Void)?

    init(handlerName: String = "brew", delegate: WKScriptMessageHandler, bridgeScript: String) {
        self.handlerName = handlerName
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(IconSchemeHandler.shared, forURLScheme: IconSchemeHandler.scheme)

        let uc = WKUserContentController()
        uc.add(WeakScriptMessageHandler(delegate), name: handlerName)
        uc.addUserScript(WKUserScript(
            source: bridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController = uc
        self.controller = uc

        self.webView = WKWebView(frame: .zero, configuration: config)
        self.webView.setValue(false, forKey: "drawsBackground")
        #if DEBUG
        if #available(macOS 13.3, *) {
            self.webView.isInspectable = true
        }
        #endif
        self.webView.translatesAutoresizingMaskIntoConstraints = false

        super.init()
        self.webView.navigationDelegate = self
        AppMemoryGovernance.shared.register(self)
    }

    deinit {
        controller?.removeScriptMessageHandler(forName: handlerName)
    }

    func evictMemory(level: MemoryPressureLevel) {
        let lvlStr = (level == .critical) ? "critical" : (level == .warning ? "warning" : "normal")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.webView.evaluateJavaScript("window.__brew && window.__brew.onMemoryPressure && window.__brew.onMemoryPressure('\(lvlStr)')", completionHandler: nil)
            if level >= .warning {
                let types = WKWebsiteDataStore.allWebsiteDataTypes()
                self.webView.configuration.websiteDataStore.removeData(ofTypes: types, modifiedSince: .distantPast) {}
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onDidFinishNavigation?(webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        AppLogger.shared.warn("WebKit", "WebContent 进程异常终止，准备自动重载")
        let now = Date()
        crashTimestamps = crashTimestamps.filter { now.timeIntervalSince($0) < 30 }
        guard crashTimestamps.count < 3 else {
            AppLogger.shared.error("WebKit", "30 秒内 WebContent 连续崩塌 3 次，停止自动重载")
            return
        }
        crashTimestamps.append(now)
        webView.reload()
    }
}
