import Foundation
import AppKit
import WebKit
import UniformTypeIdentifiers
import ImageIO

/// 自定义图标按需协议处理器（brew-icon://app?path=<encoded>&px=64）
/// 彻底取代跨桥 Base64 PNG 字符串，统一使用受内存压力驱逐的 NSCache
final class IconSchemeHandler: NSObject, WKURLSchemeHandler, MemoryEvictable {
    static let scheme = "brew-icon"
    static let shared = IconSchemeHandler()

    private let cache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 200
        c.totalCostLimit = 12 * 1024 * 1024 // 12 MB
        return c
    }()

    private let renderQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.brewmanager.icon.render"
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()

    /// 主线程串行追踪活跃 task，防止 stopURLSchemeTask 后重复回调抛出 NSInternalInconsistencyException
    private var activeTaskIds = Set<ObjectIdentifier>()

    private let allowedRoots: [String] = [
        "/Applications",
        "/System/Applications",
        "/System/Library",
        "/opt/homebrew",
        "/usr/local",
        NSHomeDirectory() + "/Applications",
        NSHomeDirectory() + "/Library"
    ]

    private override init() {
        super.init()
        AppMemoryGovernance.shared.register(self)
    }

    func evictMemory(level: MemoryPressureLevel) {
        switch level {
        case .normal:
            cache.totalCostLimit = 12 * 1024 * 1024
        case .warning:
            cache.totalCostLimit = 4 * 1024 * 1024
            cache.removeAllObjects()
        case .critical:
            cache.totalCostLimit = 2 * 1024 * 1024
            cache.removeAllObjects()
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let tid = ObjectIdentifier(urlSchemeTask)
        activeTaskIds.insert(tid)

        guard let url = urlSchemeTask.request.url,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawPath = comps.queryItems?.first(where: { $0.name == "path" })?.value,
              !rawPath.isEmpty else {
            deliverEmptyOnMain(urlSchemeTask)
            return
        }

        let pxRaw = Int(comps.queryItems?.first(where: { $0.name == "px" })?.value ?? "64") ?? 64
        let targetPx = min(128, max(32, pxRaw))
        let cleanPath = (rawPath as NSString).standardizingPath

        guard isAllowedIconPath(cleanPath) else {
            deliverEmptyOnMain(urlSchemeTask)
            return
        }

        let cacheKey = "\(cleanPath)#\(targetPx)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            deliverPNGOnMain(urlSchemeTask, data: cached as Data)
            return
        }

        renderQueue.addOperation { [weak self] in
            guard let self else { return }
            let pngData: Data? = autoreleasepool {
                self.renderDownsampledPNG(forAppPath: cleanPath, pixelSize: targetPx)
            }
            if let pngData {
                self.cache.setObject(pngData as NSData, forKey: cacheKey, cost: pngData.count)
                self.deliverPNGOnMain(urlSchemeTask, data: pngData)
            } else {
                self.deliverEmptyOnMain(urlSchemeTask)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTaskIds.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func isAllowedIconPath(_ path: String) -> Bool {
        if path.contains("..") { return false }
        return allowedRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
    }

    private func consumeTaskIfActive(_ task: WKURLSchemeTask) -> Bool {
        let tid = ObjectIdentifier(task)
        return activeTaskIds.remove(tid) != nil
    }

    private func deliverPNGOnMain(_ task: WKURLSchemeTask, data: Data) {
        let work = { [weak self] in
            guard let self, self.consumeTaskIfActive(task) else { return }
            guard let url = task.request.url else { return }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "image/png",
                    "Content-Length": String(data.count),
                    "Cache-Control": "public, max-age=3600"
                ]
            ) ?? URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil)
            task.didReceive(resp)
            task.didReceive(data)
            task.didFinish()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func deliverEmptyOnMain(_ task: WKURLSchemeTask) {
        let work = { [weak self] in
            guard let self, self.consumeTaskIfActive(task) else { return }
            task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable))
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// 绕开 NSImage.tiffRepresentation（避免单张 5.5MB 未压缩中间缓冲），直接 CGContext 降采样输出 PNG
    private func renderDownsampledPNG(forAppPath path: String, pixelSize: Int) -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path)
        var rect = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        guard let cgImg = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        guard let scaled = ctx.makeImage() else { return nil }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, scaled, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
