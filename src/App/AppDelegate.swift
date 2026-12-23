import Cocoa
import WebKit

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler {

    private var window: NSWindow!
    private var webViewHost: ManagedWebViewHost!
    private var webView: WKWebView { webViewHost.webView }
    private var backgroundTrimWork: DispatchWorkItem?
    private lazy var logCoalescer = StreamLineCoalescer(flushInterval: 0.10) { [weak self] id, lines in
        self?.stream(id, ["line": lines.joined(separator: "\n"), "lines": lines])
    }

    private let scanner = Scanner()
    private let runner = ActionRunner.shared

    private var snapshot: ScanSnapshot? {
        get { AppSessionStore.shared.withLock { $0.brewSnapshot } }
        set { AppSessionStore.shared.withLock { $0.brewSnapshot = newValue } }
    }
    private var clusters: [ClusterInfo] {
        get { AppSessionStore.shared.withLock { $0.clusters } }
        set { AppSessionStore.shared.withLock { $0.clusters = newValue } }
    }
    private var pipEnvironmentsCache: [PipEnvironment] {
        get { AppSessionStore.shared.withLock { $0.pipEnvironments } }
        set { AppSessionStore.shared.withLock { $0.pipEnvironments = newValue } }
    }
    private var desktopAppsCache: [DesktopAppInfo] {
        get { AppSessionStore.shared.withLock { $0.desktopApps } }
        set { AppSessionStore.shared.withLock { $0.desktopApps = newValue } }
    }

    private var cachedBrewVersion: String? {
        get { AppSessionStore.shared.withLock { $0.cachedBrewVersion } }
        set { AppSessionStore.shared.withLock { $0.cachedBrewVersion = newValue } }
    }
    private let scanTokenLock = NSLock()
    private var brewSizeGeneration: UInt64 = 0
    private var activeBrewSizeToken: ScanCancellationToken?
    private var desktopSizeGeneration: UInt64 = 0
    private var activeDesktopSizeToken: ScanCancellationToken?

    /// 调试用：--screenshot <path> 启动后自动截取界面并退出
    var screenshotPath: String?
    /// 调试用：截图前执行的 JavaScript
    var screenshotScript: String?

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        FastAPFSScanner.configureProcessDatalessProtection()
        AppLogger.shared.info("Lifecycle", "Brew Manager 启动 v\(appVersion)")
        CleanScanCache.shared.startWatching()
        AppMemoryGovernance.shared.onPressureChanged = { level in
            AppLogger.shared.info("Memory", "系统内存压力变更: \(level)")
            if level >= .warning {
                CleanScanCache.shared.evictMemory(aggressive: level == .critical)
            }
        }
        AppMemoryGovernance.shared.startMonitoring()
        buildMenu()
        buildWindow()
        bindWindowMemoryLifecycle()
        loadUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        CleanScanCache.shared.flushToDiskAndStop()
        ProcessRunner.shared.cancelAllStreams()
    }

    private func bindWindowMemoryLifecycle() {
        let nc = NotificationCenter.default
        let scheduleTrim = { [weak self] in
            guard let self else { return }
            self.backgroundTrimWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let isHiddenOrMini = self.window.isMiniaturized || !NSApp.isActive
                if isHiddenOrMini && !ActionRunner.shared.isBusy {
                    CleanScanCache.shared.evictMemory(aggressive: false)
                    AppMemoryGovernance.shared.triggerManualTrim(level: .warning)
                }
            }
            self.backgroundTrimWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        }
        let cancelTrim = { [weak self] in
            self?.backgroundTrimWork?.cancel()
            self?.backgroundTrimWork = nil
        }
        nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { _ in scheduleTrim() }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in scheduleTrim() }
        nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { _ in cancelTrim() }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in cancelTrim() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// 有任务执行时退出需确认，避免 brew 变成孤儿进程在后台继续
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ActionRunner.shared.isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "有任务正在执行"
        alert.informativeText = "升级 / 卸载 / 清理仍在后台运行，现在退出会让 brew 脱离界面继续执行。确定要退出吗？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续并退出")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // MARK: - 窗口

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return short + " (build " + build + ")"
    }

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 1240, height: 820)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Brew Manager"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 1020, height: 640)
        // 与 HTML 侧边栏背景保持一致，让透明标题栏与内容区无缝衔接
        window.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.137, green: 0.137, blue: 0.145, alpha: 1)
                : NSColor(srgbRed: 0.925, green: 0.925, blue: 0.937, alpha: 1)
        }
        window.center()
        window.setFrameAutosaveName("BrewManagerMainWindow")

        webViewHost = ManagedWebViewHost(handlerName: "brew", delegate: self, bridgeScript: Self.bridgeScript)
        webViewHost.onDidFinishNavigation = { [weak self] wv in
            self?.handleWebViewDidFinishNavigation(wv)
        }

        let container = NSView()
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadUI() {
        guard let resourceURL = Bundle.main.resourceURL else {
            showFatal("应用资源缺失")
            return
        }
        let indexURL = resourceURL.appendingPathComponent("index.html")
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            showFatal("未找到界面文件 index.html")
            return
        }
        webView.loadFileURL(indexURL, allowingReadAccessTo: resourceURL)
    }

    private func showFatal(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Brew Manager 无法启动"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func handleWebViewDidFinishNavigation(_ webView: WKWebView) {
        guard let path = screenshotPath else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            if self.screenshotScript != nil {
                webView.evaluateJavaScript("var __s=document.createElement('style');__s.textContent='*{transition:none!important;animation:none!important}';document.head.appendChild(__s);")
            }
            if let script = self.screenshotScript {
                webView.evaluateJavaScript(script) { result, error in
                    let message = "script result=\(String(describing: result)) error=\(String(describing: error))\n"
                    FileHandle.standardError.write(message.data(using: .utf8)!)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                self.captureScreenshot(webView, path: path)
            }
        }
    }

    private func captureScreenshot(_ webView: WKWebView, path: String) {
        let config = WKSnapshotConfiguration()
            config.rect = webView.bounds
            webView.takeSnapshot(with: config) { image, error in
                if let image,
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    FileHandle.standardError.write("screenshot written: \(path)\n".data(using: .utf8)!)
                } else {
                    FileHandle.standardError.write("screenshot failed: \(error?.localizedDescription ?? "unknown")\n".data(using: .utf8)!)
                }
                NSApp.terminate(nil)
            }
    }

    // MARK: - 菜单

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Brew Manager", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Brew Manager", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Brew Manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - JS 桥

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String,
              let id = body["id"] as? String else { return }
        let args = body["args"] as? [String: Any] ?? [:]
        handle(action: action, args: args, id: id)
    }

    private func handle(action: String, args: [String: Any], id: String) {
        switch action {
        case "scan":
            performScan(id: id, args: args)
        case "computeSizes":
            performSizes(id: id, args: args)
        case "cancelBrewSizes":
            cancelActiveBrewSizeScan()
            resolve(id, ["ok": true])
        case "cancelDesktopSizes":
            cancelActiveDesktopSizeScan()
            resolve(id, ["ok": true])
        case "previewUninstall":
            previewUninstall(id: id, args: args)
        case "uninstall":
            performUninstall(id: id, args: args)
        case "previewUpgrade":
            previewUpgrade(id: id, args: args)
        case "upgrade":
            performUpgrade(id: id, args: args)
        case "pipEnvironments":
            performPipEnvironments(id: id)
        case "pipPackages":
            performPipPackages(id: id, args: args)
        case "pipUninstall":
            performPipUninstall(id: id, args: args)
        case "pipUpgrade":
            performPipUpgrade(id: id, args: args)
        case "pipCheckOutdated":
            performPipOutdated(id: id, args: args)
        case "cancelAction":
            performCancelAction(id: id)
        case "appInfo":
            resolve(id, ["version": appVersion])
        case "npmOverview":
            performNpmOverview(id: id)
        case "npmGitnexusData":
            performNpmGitnexusData(id: id)
        case "npmDeleteNpx":
            performNpmDeleteNpx(id: id, args: args)
        case "npmCleanCacache":
            performNpmCleanCacache(id: id)
        case "npmDeleteGitnexus":
            performNpmDeleteGitnexus(id: id, args: args)
        case "desktopAppsScan":
            performDesktopAppsScan(id: id, args: args)
        case "desktopAppsSizes":
            performDesktopAppsSizes(id: id, args: args)
        case "desktopAppsCheckOutdated":
            performDesktopAppsCheckOutdated(id: id)
        case "desktopAppPreviewUninstall":
            performDesktopAppPreviewUninstall(id: id, args: args)
        case "desktopAppUninstall":
            performDesktopAppUninstall(id: id, args: args)
        case "desktopAppOpenUninstaller":
            performDesktopAppOpenUninstaller(id: id, args: args)
        case "desktopAppUpgrade":
            performDesktopAppUpgrade(id: id, args: args)
        case "cleanScan":
            performCleanScan(id: id, args: args)
        case "cleanCancelScan":
            CleanCore.shared.cancelCurrentScan()
            resolve(id, ["ok": true])
        case "cleanListChildren":
            performCleanListChildren(id: id, args: args)
        case "cleanResolveIcons":
            performCleanResolveIcons(id: id, args: args)
        case "cleanExecute":
            performCleanExecute(id: id, args: args)
        case "cleanRefreshItems":
            performCleanRefreshItems(id: id, args: args)
        case "cleanPrecheckRunning":
            performCleanPrecheckRunning(id: id, args: args)
        case "cleanQuitApps":
            performCleanQuitApps(id: id, args: args)
        case "cleanHistoryList":
            performCleanHistoryList(id: id)
        case "cleanRestoreBatch":
            performCleanRestoreBatch(id: id, args: args)
        case "cleanPurgeQuarantine":
            performCleanPurgeQuarantine(id: id, args: args)
        case "cleanFirstAidRepair":
            performCleanFirstAidRepair(id: id, args: args)
        case "gitScan":
            performGitScan(id: id, args: args)
        case "cancelGitScan":
            GitCore.shared.cancelCurrentScan()
            resolve(id, ["ok": true])
        case "gitAddFolder":
            performGitAddFolder(id: id)
        case "gitRemoveFolder":
            performGitRemoveFolder(id: id, args: args)
        case "gitClean":
            performGitClean(id: id, args: args)
        case "dockerOverview":
            performDockerOverview(id: id)
        case "dockerStartApp":
            resolve(id, ["ok": DockerCore.shared.startDockerDesktop()])
        case "dockerAction":
            performDockerAction(id: id, args: args)
        case "memorySnapshot":
            performMemorySnapshot(id: id, args: args)
        case "memoryTerminate":
            performMemoryTerminate(id: id, args: args)
        case "memoryBatchClean":
            performMemoryBatchClean(id: id, args: args)
        case "setActiveTab":
            let tab = args["tab"] as? String ?? "list"
            AppSessionStore.shared.withLock { $0.activeTab = tab }
            resolve(id, ["ok": true])
        case "logError":
            let msg = args["message"] as? String ?? ""
            if !msg.isEmpty { AppLogger.shared.error("WebUI", msg) }
            resolve(id, ["ok": true])
        case "previewCleanup":
            previewCleanup(id: id)
        case "cleanup":
            performCleanup(id: id)
        case "autoremove":
            performAutoremove(id: id)
        case "reveal":
            revealPath(args["path"] as? String)
            resolve(id, ["ok": true])
        case "openURL":
            openURL(args["url"] as? String)
            resolve(id, ["ok": true])
        case "copy":
            copyText(args["text"] as? String ?? "")
            resolve(id, ["ok": true])
        default:
            reject(id, "未知操作：\(action)")
        }
    }

    // MARK: - 扫描

    private func cancelActiveBrewSizeScan() {
        scanTokenLock.lock()
        activeBrewSizeToken?.cancel()
        scanTokenLock.unlock()
    }

    private func cancelActiveDesktopSizeScan() {
        scanTokenLock.lock()
        activeDesktopSizeToken?.cancel()
        scanTokenLock.unlock()
    }

    private func performScan(id: String, args: [String: Any] = [:]) {
        let force = args["force"] as? Bool ?? false
        let fastFirst = args["fastFirst"] as? Bool ?? true
        let prevByName = force ? [:] : (snapshot?.byName ?? [:])

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            FastAPFSScanner.configureThreadIOPolicy(isBackground: false)

            // 阶段 1：零 Ruby 冷启动极速首屏，先将本地包列表与初始依赖簇通过 stream 推出
            if fastFirst && prevByName.isEmpty {
                let skeletonSnap = self.scanner.scanFastLocalSkeleton()
                let skeletonClusters = self.scanner.buildClustersFast(from: skeletonSnap)
                self.stream(id, [
                    "phase": "skeleton",
                    "packages": Self.toJSONable(skeletonSnap.packages),
                    "clusters": Self.toJSONable(skeletonClusters)
                ])
            }

            // 阶段 2：完整 brew 元数据融合（desc / homepage / outdated / caveats / pkgutilIDs）
            do {
                var snap = try self.scanner.scan()
                for i in snap.packages.indices {
                    let name = snap.packages[i].name
                    if let prev = prevByName[name], prev.version == snap.packages[i].version {
                        if prev.size >= 0 {
                            snap.packages[i].size = prev.size
                            snap.packages[i].sizeMethod = prev.sizeMethod
                        }
                        if snap.packages[i].icon == nil, prev.icon != nil {
                            snap.packages[i].icon = prev.icon
                        }
                    } else if snap.packages[i].size < 0, snap.packages[i].kind == "formula" {
                        let dir = snap.packages[i].path.isEmpty
                            ? "\(BrewCore.shared.cellar)/\(name)"
                            : snap.packages[i].path
                        if let hit = CleanScanCache.shared.lookup(path: dir) {
                            snap.packages[i].size = hit.totalAllocatedSize
                            snap.packages[i].sizeMethod = "cellar"
                        }
                    }
                }
                let clusters = self.scanner.buildClustersFast(from: snap)
                self.snapshot = snap
                self.clusters = clusters
                let overview = self.buildOverview(snap)
                self.resolve(id, [
                    "packages": Self.toJSONable(snap.packages),
                    "clusters": Self.toJSONable(clusters),
                    "overview": Self.toJSONable(overview)
                ])
            } catch {
                self.reject(id, error.localizedDescription)
            }
        }
    }

    private func performSizes(id: String, args: [String: Any] = [:]) {
        guard let snap = snapshot else {
            reject(id, "请先完成扫描")
            return
        }
        let force = args["force"] as? Bool ?? false
        let targets = force ? snap.packages : snap.packages.filter { $0.size < 0 }

        scanTokenLock.lock()
        activeBrewSizeToken?.cancel()
        brewSizeGeneration += 1
        let gen = brewSizeGeneration
        let token = ScanCancellationToken(generation: gen)
        activeBrewSizeToken = token
        scanTokenLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let batchRes = self.scanner.computeSizesProgressive(
                for: targets,
                fullSnapshot: snap,
                token: token,
                force: force
            ) { update in
                if let payload = Self.toJSONable(update) as? [String: Any] {
                    self.stream(id, payload)
                }
            }

            self.scanTokenLock.lock()
            let stillLatest = (self.brewSizeGeneration == gen) && !batchRes.wasCancelled
            self.scanTokenLock.unlock()
            guard stillLatest else {
                self.resolve(id, ["cancelled": true])
                return
            }

            var updated = snap
            var plainSizes: [String: Int64] = [:]
            var plainMethods: [String: String] = [:]
            for i in updated.packages.indices {
                let name = updated.packages[i].name
                if let result = batchRes.sizes[name] {
                    updated.packages[i].size = result.0
                    updated.packages[i].sizeMethod = result.1
                }
                if updated.packages[i].size >= 0 {
                    plainSizes[name] = updated.packages[i].size
                    plainMethods[name] = updated.packages[i].sizeMethod
                }
            }
            self.snapshot = updated
            self.clusters = batchRes.clusters
            let overview = self.buildOverview(
                updated,
                cellarSizeOverride: batchRes.cellarSize,
                caskroomSizeOverride: batchRes.caskroomSize
            )

            self.resolve(id, [
                "sizes": plainSizes,
                "methods": plainMethods,
                "clusters": Self.toJSONable(batchRes.clusters),
                "overview": Self.toJSONable(overview)
            ])
        }
    }

    private func buildOverview(
        _ snap: ScanSnapshot,
        cellarSizeOverride: Int64? = nil,
        caskroomSizeOverride: Int64? = nil
    ) -> Overview {
        let packages = snap.packages
        if cachedBrewVersion == nil {
            cachedBrewVersion = (try? BrewCore.shared.run(["--version"], timeout: 15))?
                .stdout.split(separator: "\n").first.map(String.init) ?? ""
        }

        let cellarSize = cellarSizeOverride
            ?? Scanner.directorySizeFast(BrewCore.shared.cellar, useCache: true)
        let caskroomSize = caskroomSizeOverride
            ?? Scanner.directorySizeFast(BrewCore.shared.caskroom, useCache: true)
        let cacheSize = Scanner.directorySizeFast(BrewCore.shared.cacheDir, useCache: true)

        return Overview(
            formulaCount: packages.filter { $0.kind == "formula" }.count,
            caskCount: packages.filter { $0.kind == "cask" }.count,
            totalSize: packages.reduce(Int64(0)) { $0 + max(0, $1.size) },
            cellarSize: cellarSize,
            caskroomSize: caskroomSize,
            cacheSize: cacheSize,
            outdatedCount: packages.filter { $0.outdated }.count,
            leafCount: packages.filter { $0.isLeaf }.count,
            requestedCount: packages.filter { $0.requested }.count,
            brewVersion: cachedBrewVersion ?? "",
            prefix: BrewCore.shared.prefix,
            scannedAt: Date().timeIntervalSince1970,
            sizeReady: packages.allSatisfy { $0.size >= 0 }
        )
    }

    // MARK: - 卸载

    private func previewUninstall(id: String, args: [String: Any]) {
        guard let snap = snapshot, let name = args["name"] as? String else {
            reject(id, "请先完成扫描")
            return
        }
        guard let preview = runner.previewUninstall(name: name, snapshot: snap) else {
            reject(id, "未找到该软件包")
            return
        }
        resolve(id, Self.toJSONable(preview))
    }

    private func performUninstall(id: String, args: [String: Any]) {
        guard let snap = snapshot,
              let name = args["name"] as? String,
              let kind = args["kind"] as? String else {
            reject(id, "参数缺失")
            return
        }

        runner.uninstall(
            name: name,
            kind: kind,
            snapshot: snap,
            onLine: { [weak self] line in
                self?.streamLine(id, line)
            },
            completion: { [weak self] code in
                guard let self else { return }
                CleanScanCache.shared.invalidatePaths([
                    BrewCore.shared.cellar,
                    BrewCore.shared.caskroom,
                    BrewCore.shared.cacheDir
                ])
                self.done(id, Int32(code))
                self.resolve(id, ["code": code])
            }
        )
    }

    // MARK: - 升级

    private func previewUpgrade(id: String, args: [String: Any]) {
        guard let snap = snapshot, let name = args["name"] as? String else {
            reject(id, "请先完成扫描")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let preview = self.runner.previewUpgrade(name: name, snapshot: snap) else {
                self.reject(id, "未找到该软件包")
                return
            }
            self.resolve(id, Self.toJSONable(preview))
        }
    }

    private func performUpgrade(id: String, args: [String: Any]) {
        guard let snap = snapshot,
              let name = args["name"] as? String,
              let kind = args["kind"] as? String else {
            reject(id, "参数缺失")
            return
        }
        runner.upgrade(
            name: name,
            kind: kind,
            snapshot: snap,
            onLine: { [weak self] line in
                self?.streamLine(id, line)
            },
            completion: { [weak self] code in
                guard let self else { return }
                CleanScanCache.shared.invalidatePaths([
                    BrewCore.shared.cellar,
                    BrewCore.shared.caskroom,
                    BrewCore.shared.cacheDir
                ])
                self.done(id, Int32(code))
                self.resolve(id, ["code": code])
            }
        )
    }

    // MARK: - npm / 工具缓存

    private func performNpmOverview(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.resolve(id, Self.toJSONable(NpmCore.shared.overviewFast()))
        }
    }

    private func performNpmGitnexusData(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.resolve(id, Self.toJSONable(NpmCore.shared.gitnexusData()))
        }
    }

    private func performNpmDeleteNpx(id: String, args: [String: Any]) {
        guard let hash = args["hash"] as? String else {
            reject(id, "参数缺失")
            return
        }
        NpmCore.shared.deleteNpxEntry(hash: hash, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            CleanScanCache.shared.invalidatePaths([
                NSHomeDirectory() + "/.npm/_npx",
                NSHomeDirectory() + "/.npm/_npx/" + hash
            ])
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func performNpmCleanCacache(id: String) {
        NpmCore.shared.cleanCacache(onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            CleanScanCache.shared.invalidatePaths([
                NSHomeDirectory() + "/.npm/_cacache"
            ])
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func performNpmDeleteGitnexus(id: String, args: [String: Any]) {
        guard let entry = args["entry"] as? [String: Any],
              let toolData = decodeToolDataEntry(entry) else {
            reject(id, "参数缺失")
            return
        }
        NpmCore.shared.deleteGitnexusData(entry: toolData, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            CleanScanCache.shared.invalidatePaths([
                toolData.dataDir,
                NSHomeDirectory() + "/.gitnexus"
            ])
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func decodeToolDataEntry(_ dict: [String: Any]) -> ToolDataEntry? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(ToolDataEntry.self, from: data)
    }

    // MARK: - 取消

    private func performCancelAction(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let had = BrewCore.shared.hasActiveStream
            BrewCore.shared.cancelActiveStreams()
            self.resolve(id, ["cancelled": had])
        }
    }

    // MARK: - Python 包

    private func performPipEnvironments(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let environments = PipCore.shared.discoverEnvironments()
            self.pipEnvironmentsCache = environments
            self.resolve(id, Self.toJSONable(environments))
        }
    }

    private func pipEnv(byId envId: String) -> PipEnvironment? {
        pipEnvironmentsCache.first { $0.id == envId }
    }

    private func performPipPackages(id: String, args: [String: Any]) {
        guard let envId = args["id"] as? String, let env = pipEnv(byId: envId) else {
            reject(id, "环境不存在，请刷新列表")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (version, packages) = try PipCore.shared.listPackages(environment: env)
                self.resolve(id, [
                    "pythonVersion": version,
                    "packages": Self.toJSONable(packages)
                ])
            } catch {
                self.reject(id, error.localizedDescription)
            }
        }
    }

    private func performPipUninstall(id: String, args: [String: Any]) {
        guard let envId = args["id"] as? String,
              let env = pipEnv(byId: envId),
              let name = args["name"] as? String else {
            reject(id, "参数缺失")
            return
        }
        PipCore.shared.uninstall(environment: env, name: name, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func performPipUpgrade(id: String, args: [String: Any]) {
        guard let envId = args["id"] as? String,
              let env = pipEnv(byId: envId),
              let name = args["name"] as? String else {
            reject(id, "参数缺失")
            return
        }
        PipCore.shared.upgrade(environment: env, name: name, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func performPipOutdated(id: String, args: [String: Any]) {
        guard let envId = args["id"] as? String, let env = pipEnv(byId: envId) else {
            reject(id, "环境不存在，请刷新列表")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let outdated = PipCore.shared.checkOutdated(environment: env)
            self.resolve(id, Self.toJSONable(outdated))
        }
    }

    // MARK: - 桌面应用

    private func desktopApp(byId appId: String) -> DesktopAppInfo? {
        desktopAppsCache.first { $0.id == appId }
    }

    private func performDesktopAppsScan(id: String, args: [String: Any] = [:]) {
        let brewSnap = snapshot
        let force = args["force"] as? Bool ?? false
        let prevCache: [String: DesktopAppInfo] = force
            ? [:]
            : Dictionary(uniqueKeysWithValues: desktopAppsCache.map { ($0.id, $0) })
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let apps = DesktopAppCore.shared.scan(brewSnapshot: brewSnap, previousCache: prevCache)
            let hasMas = DesktopAppCore.shared.hasMasCLI() != nil
            DispatchQueue.main.async {
                self.desktopAppsCache = apps
                self.resolve(id, [
                    "apps": Self.toJSONable(apps),
                    "hasMas": hasMas
                ])
            }
        }
    }

    private func performDesktopAppsSizes(id: String, args: [String: Any] = [:]) {
        let force = args["force"] as? Bool ?? false
        let targets = force ? desktopAppsCache : desktopAppsCache.filter { $0.size < 0 }

        scanTokenLock.lock()
        activeDesktopSizeToken?.cancel()
        desktopSizeGeneration += 1
        let gen = desktopSizeGeneration
        let token = ScanCancellationToken(generation: gen)
        activeDesktopSizeToken = token
        scanTokenLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let sizes = DesktopAppCore.shared.computeSizesProgressive(
                for: targets,
                token: token,
                force: force
            ) { done, total, partial in
                self.stream(id, [
                    "generation": gen,
                    "done": done,
                    "total": total,
                    "partialSizes": partial
                ])
            }

            DispatchQueue.main.async {
                self.scanTokenLock.lock()
                let stillLatest = (self.desktopSizeGeneration == gen) && !token.isCancelled
                self.scanTokenLock.unlock()
                guard stillLatest else {
                    self.resolve(id, ["cancelled": true])
                    return
                }

                var allSizes: [String: Int64] = [:]
                for i in self.desktopAppsCache.indices {
                    let appId = self.desktopAppsCache[i].id
                    if let size = sizes[appId] {
                        self.desktopAppsCache[i].size = size
                    }
                    if self.desktopAppsCache[i].size >= 0 {
                        allSizes[appId] = self.desktopAppsCache[i].size
                    }
                }
                self.resolve(id, ["sizes": allSizes])
            }
        }
    }

    private func performDesktopAppsCheckOutdated(id: String) {
        let apps = desktopAppsCache
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let updates = DesktopAppCore.shared.checkOutdated(apps: apps)
            let byId = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })
            DispatchQueue.main.async {
                for i in self.desktopAppsCache.indices {
                    let appId = self.desktopAppsCache[i].id
                    if let u = byId[appId] {
                        self.desktopAppsCache[i].outdated = u.outdated
                        self.desktopAppsCache[i].latestVersion = u.latestVersion
                        self.desktopAppsCache[i].updateDownloadURL = u.updateDownloadURL
                    }
                }
                self.resolve(id, ["updates": Self.toJSONable(updates)])
            }
        }
    }

    private func performDesktopAppPreviewUninstall(id: String, args: [String: Any]) {
        guard let appId = args["id"] as? String, let app = desktopApp(byId: appId) else {
            reject(id, "未找到该应用，请刷新列表")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let preview = DesktopAppCore.shared.previewUninstall(app: app)
            self.resolve(id, Self.toJSONable(preview))
        }
    }

    private func performDesktopAppUninstall(id: String, args: [String: Any]) {
        guard let appId = args["id"] as? String, let app = desktopApp(byId: appId) else {
            reject(id, "未找到该应用，请刷新列表")
            return
        }
        let deleteMode = (args["deleteMode"] as? String) ?? "trash"
        let selectedPaths = (args["selectedPaths"] as? [String]).map { Set($0) }
        let selectedPerms = (args["selectedPermissions"] as? [String]).map { Set($0) }
        let opts = DesktopAppCore.UninstallOptions(
            deleteMode: deleteMode,
            runNativeScript: args["runNativeScript"] as? Bool ?? false,
            resetNetwork: args["resetNetwork"] as? Bool ?? true,
            selectedPaths: selectedPaths,
            selectedPermissionIds: selectedPerms
        )
        DesktopAppCore.shared.uninstall(app: app, options: opts, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            CleanScanCache.shared.invalidatePaths([
                "/Applications",
                NSHomeDirectory() + "/Applications",
                BrewCore.shared.caskroom
            ])
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    private func performDesktopAppOpenUninstaller(id: String, args: [String: Any]) {
        guard let appId = args["id"] as? String, let app = desktopApp(byId: appId) else {
            reject(id, "未找到该应用，请刷新列表")
            return
        }
        let ok = DesktopAppCore.shared.openNativeUninstaller(app: app)
        if ok {
            resolve(id, ["ok": true])
        } else {
            reject(id, "未找到原厂卸载程序")
        }
    }

    private func performDesktopAppUpgrade(id: String, args: [String: Any]) {
        guard let appId = args["id"] as? String, let app = desktopApp(byId: appId) else {
            reject(id, "未找到该应用，请刷新列表")
            return
        }
        DesktopAppCore.shared.upgrade(app: app, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            CleanScanCache.shared.invalidatePaths([
                app.path,
                "/Applications",
                NSHomeDirectory() + "/Applications",
                BrewCore.shared.cacheDir
            ])
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    // MARK: - 综合垃圾清理

    private func performCleanScan(id: String, args: [String: Any] = [:]) {
        let brewSnap = snapshot
        let includeDownloads = args["includeDownloads"] as? Bool ?? false
        let workspaceRoots = (args["workspaceRoots"] as? [String]) ?? []
        let enabledPlugins = (args["enabledPlugins"] as? [String]).map { Set($0) }
        CleanCore.shared.scanProgressive(
            brewSnapshot: brewSnap,
            includeDownloads: includeDownloads,
            workspaceRoots: workspaceRoots,
            enabledPlugins: enabledPlugins,
            onEvent: { [weak self] event in
                guard let self else { return }
                if let payload = Self.toJSONable(event) as? [String: Any] {
                    self.stream(id, payload)
                }
            },
            completion: { [weak self] overview, cancelled in
                guard let self else { return }
                if cancelled || overview == nil {
                    self.resolve(id, ["cancelled": true])
                    return
                }
                self.resolve(id, Self.toJSONable(overview!))
            }
        )
    }

    private func performCleanListChildren(id: String, args: [String: Any]) {
        guard let parentId = args["id"] as? String else {
            reject(id, "参数缺失")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let children = CleanCore.shared.listChildrenFast(parentId: parentId)
            self.resolve(id, ["children": Self.toJSONable(children)])
        }
    }

    private func performCleanResolveIcons(id: String, args: [String: Any]) {
        let appIds = args["appIds"] as? [String] ?? []
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let icons = CleanCore.shared.resolveMissingIcons(appIds: appIds)
            self.resolve(id, ["icons": icons])
        }
    }

    private func performCleanExecute(id: String, args: [String: Any]) {
        var targets: [CleanCore.CleanTarget] = []
        if let rawItems = args["items"] as? [[String: Any]] {
            for raw in rawItems {
                guard let itemId = raw["id"] as? String else { continue }
                let childPaths = raw["childPaths"] as? [String]
                targets.append(CleanCore.CleanTarget(id: itemId, childPaths: childPaths))
            }
        } else if let ids = args["ids"] as? [String] {
            targets = ids.map { CleanCore.CleanTarget(id: $0, childPaths: nil) }
        } else {
            reject(id, "参数缺失")
            return
        }

        let modeRaw = (args["storageMode"] as? String) ?? "quarantine"
        let storageMode = CleanStorageMode(rawValue: modeRaw) ?? .quarantine
        let runningPolicy = (args["runningPolicy"] as? String) ?? "skip"

        CleanCore.shared.cleanSelected(
            targets: targets,
            brewSnapshot: snapshot,
            storageMode: storageMode,
            runningPolicy: runningPolicy,
            onLine: { [weak self] line in
                self?.streamLine(id, line)
            },
            completion: { [weak self] code, batchId in
                guard let self else { return }
                self.done(id, Int32(code))
                self.resolve(id, ["code": code, "batchId": batchId ?? ""])
            }
        )
    }

    private func performCleanRefreshItems(id: String, args: [String: Any]) {
        let ids = (args["ids"] as? [String]) ?? []
        let expandedIds = (args["expandedIds"] as? [String]) ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = CleanCore.shared.refreshItems(ids: ids, expandedIds: expandedIds)
            self.resolve(id, Self.toJSONable(result))
        }
    }

    private func performCleanPrecheckRunning(id: String, args: [String: Any]) {
        let ids = (args["ids"] as? [String]) ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let running = CleanCore.shared.precheckRunningApps(for: ids)
            self.resolve(id, ["runningApps": Self.toJSONable(running)])
        }
    }

    private func performCleanQuitApps(id: String, args: [String: Any]) {
        let bundleIds = (args["bundleIds"] as? [String]) ?? []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let results = CleanCore.shared.gracefullyQuitApps(bundleIds: bundleIds, timeout: 6.0)
            self.resolve(id, ["results": results])
        }
    }

    private func performCleanHistoryList(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let summary = CleanQuarantineManager.shared.summary(expiryDays: 7.0)
            self.resolve(id, Self.toJSONable(summary))
        }
    }

    private func performCleanRestoreBatch(id: String, args: [String: Any]) {
        guard let batchId = args["batchId"] as? String, !batchId.isEmpty else {
            reject(id, "缺少批次号 batchId")
            return
        }
        let filterAppId = args["appId"] as? String
        let filterEntryIds = (args["entryIds"] as? [String]).map { Set($0) }
        let policyRaw = (args["conflictPolicy"] as? String) ?? "safeMerge"
        let policy = CleanRestoreConflictPolicy(rawValue: policyRaw) ?? .safeMerge

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = CleanQuarantineManager.shared.restore(
                batchId: batchId,
                filterAppId: filterAppId,
                filterEntryIds: filterEntryIds,
                conflictPolicy: policy,
                onLine: { [weak self] line in
                    self?.streamLine(id, line)
                }
            )
            CleanScanCache.shared.invalidatePaths([
                "/Applications",
                NSHomeDirectory() + "/Applications"
            ])
            self.done(id, result.failedCount == 0 ? 0 : 1)
            self.resolve(id, Self.toJSONable(result))
        }
    }

    private func performCleanPurgeQuarantine(id: String, args: [String: Any]) {
        let mode = (args["mode"] as? String) ?? "selected"
        let batchIds = (args["batchIds"] as? [String]) ?? []

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let reclaimed: Int64
            switch mode {
            case "expired":
                let days = (args["olderThanDays"] as? Double) ?? 7.0
                reclaimed = CleanQuarantineManager.shared.purgeExpiredBatches(olderThanDays: days) { line in
                    self.streamLine(id, line)
                }
            case "all":
                let allIds = CleanQuarantineManager.shared.listBatches()
                    .filter { $0.storageMode == .quarantine && $0.status != "purged" }
                    .map { $0.batchId }
                reclaimed = CleanQuarantineManager.shared.purgeBatches(batchIds: allIds) { line in
                    self.streamLine(id, line)
                }
            default:
                reclaimed = CleanQuarantineManager.shared.purgeBatches(batchIds: batchIds) { line in
                    self.streamLine(id, line)
                }
            }
            self.done(id, 0)
            self.resolve(id, ["reclaimedBytes": reclaimed])
        }
    }

    private func performCleanFirstAidRepair(id: String, args: [String: Any]) {
        let batchId = args["batchId"] as? String
        let appId = args["appId"] as? String
        let targetDir = args["targetAppSupportDir"] as? String

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = CleanQuarantineManager.shared.repairFirstAid(
                batchId: batchId,
                appId: appId,
                targetAppSupportDir: targetDir,
                onLine: { [weak self] line in
                    self?.streamLine(id, line)
                }
            )
            self.done(id, result.permissionIssues.isEmpty ? 0 : 1)
            self.resolve(id, Self.toJSONable(result))
        }
    }

    // MARK: - Git 仓库缓存清理

    private func performGitScan(id: String, args: [String: Any]) {
        let force = args["force"] as? Bool ?? false
        GitCore.shared.scanProgressive(
            force: force,
            onEvent: { [weak self] event in
                guard let self else { return }
                if let payload = Self.toJSONable(event) as? [String: Any] {
                    self.stream(id, payload)
                }
            },
            completion: { [weak self] overview, cancelled in
                guard let self else { return }
                if cancelled || overview == nil {
                    self.resolve(id, ["cancelled": true])
                    return
                }
                self.resolve(id, Self.toJSONable(overview!))
            }
        )
    }

    private func performGitAddFolder(id: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let panel = NSOpenPanel()
            panel.title = "选择包含 Git 项目的目录"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.canCreateDirectories = false
            panel.beginSheetModal(for: self.window) { response in
                guard response == .OK else {
                    self.resolve(id, ["cancelled": true])
                    return
                }
                let picked = panel.urls.map { $0.path }
                let updated = GitCore.shared.addCustomFolders(picked)
                self.resolve(id, ["customFolders": updated])
            }
        }
    }

    private func performGitRemoveFolder(id: String, args: [String: Any]) {
        guard let path = args["path"] as? String else {
            reject(id, "参数缺失")
            return
        }
        let updated = GitCore.shared.removeCustomFolder(path)
        resolve(id, ["customFolders": updated])
    }

    private func performGitClean(id: String, args: [String: Any]) {
        let repoPaths = (args["repoPaths"] as? [String]) ?? []
        let timeRange = (args["timeRange"] as? String) ?? "30d"
        let cleanMode = (args["cleanMode"] as? String) ?? "gc"
        guard !repoPaths.isEmpty else {
            reject(id, "未选中任何 Git 仓库")
            return
        }
        GitCore.shared.cleanRepos(
            repoPaths: repoPaths,
            timeRange: timeRange,
            cleanMode: cleanMode,
            onLine: { [weak self] line in
                self?.streamLine(id, line)
            },
            completion: { [weak self] code, freed in
                guard let self else { return }
                self.done(id, Int32(code))
                self.resolve(id, ["code": code, "freedBytes": freed])
            }
        )
    }

    // MARK: - 内存管理

    private func performMemorySnapshot(id: String, args: [String: Any]) {
        let mode = args["mode"] as? String ?? "all"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.stream(id, MemoryCore.shared.systemSkeleton())
            let snap = MemoryCore.shared.captureSnapshot(mode: mode, topLimit: 120)
            self.resolveEncodable(id, snap)
        }
    }

    private func decodeIdentityToken(_ dict: [String: Any]?) -> ProcessIdentityToken? {
        guard let dict,
              let pid = (dict["pid"] as? NSNumber)?.int32Value else { return nil }
        return ProcessIdentityToken(
            pid: pid,
            startTimeSec: (dict["startTimeSec"] as? NSNumber)?.int64Value ?? 0,
            startTimeUsec: (dict["startTimeUsec"] as? NSNumber)?.int32Value ?? 0,
            uid: (dict["uid"] as? NSNumber)?.uint32Value ?? 0,
            executablePath: dict["executablePath"] as? String ?? ""
        )
    }

    private func performMemoryTerminate(id: String, args: [String: Any]) {
        guard let pidNum = args["pid"] as? NSNumber else {
            reject(id, "缺少 pid 参数")
            return
        }
        let mode = args["mode"] as? String ?? "graceful"
        let identity = decodeIdentityToken(args["identity"] as? [String: Any])
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let res = MemoryCore.shared.terminateTarget(pid: pidNum.int32Value, mode: mode, expectedIdentity: identity)
            self.resolveEncodable(id, res)
        }
    }

    private func performMemoryBatchClean(id: String, args: [String: Any]) {
        let rawTargets = args["targets"] as? [[String: Any]] ?? []
        let legacyPids = (args["pids"] as? [NSNumber] ?? []).map { $0.int32Value }
        var targets: [(pid: Int32, identity: ProcessIdentityToken?)] = rawTargets.compactMap { item in
            guard let pid = (item["pid"] as? NSNumber)?.int32Value else { return nil }
            return (pid, decodeIdentityToken(item["identity"] as? [String: Any]))
        }
        if targets.isEmpty && !legacyPids.isEmpty {
            targets = legacyPids.map { ($0, nil) }
        }
        let mode = args["mode"] as? String ?? "graceful"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let res = MemoryCore.shared.batchGracefulQuit(targets: targets, mode: mode)
            self.resolveEncodable(id, res)
        }
    }

    // MARK: - Docker

    private func performDockerOverview(id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let overview = DockerCore.shared.overview()
            self.resolve(id, Self.toJSONable(overview))
        }
    }

    private func performDockerAction(id: String, args: [String: Any]) {
        guard let op = args["op"] as? String else {
            reject(id, "参数缺失")
            return
        }
        let target = (args["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cmdArgs: [String]
        switch op {
        case "rmi":
            guard !target.isEmpty else { reject(id, "缺少镜像 ID"); return }
            cmdArgs = ["rmi", target]
        case "rm":
            guard !target.isEmpty else { reject(id, "缺少容器 ID"); return }
            cmdArgs = ["rm", target]
        case "stop":
            guard !target.isEmpty else { reject(id, "缺少容器 ID"); return }
            cmdArgs = ["stop", target]
        case "volumeRm":
            guard !target.isEmpty else { reject(id, "缺少数据卷名称"); return }
            cmdArgs = ["volume", "rm", target]
        case "builderPrune":
            cmdArgs = ["builder", "prune", "-f"]
        case "systemPrune":
            cmdArgs = ["system", "prune", "-f"]
        default:
            reject(id, "不支持的 Docker 操作：\(op)")
            return
        }

        DockerCore.shared.runDockerAction(args: cmdArgs, onLine: { [weak self] line in
            self?.streamLine(id, line)
        }, completion: { [weak self] code in
            guard let self else { return }
            self.done(id, code)
            self.resolve(id, ["code": code])
        })
    }

    // MARK: - 清理

    private func previewCleanup(id: String) {
        guard let snap = snapshot else {
            reject(id, "请先完成扫描")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let preview = self.runner.previewCleanup(snapshot: snap)
            self.resolve(id, Self.toJSONable(preview))
        }
    }

    private func performCleanup(id: String) {
        runner.runCleanup(
            onLine: { [weak self] line in self?.streamLine(id, line) },
            completion: { [weak self] code in
                guard let self else { return }
                CleanScanCache.shared.invalidatePaths([
                    BrewCore.shared.cellar,
                    BrewCore.shared.caskroom,
                    BrewCore.shared.cacheDir
                ])
                self.done(id, Int32(code))
                self.resolve(id, ["code": code])
            }
        )
    }

    private func performAutoremove(id: String) {
        runner.runAutoremove(
            snapshot: snapshot,
            onLine: { [weak self] line in self?.streamLine(id, line) },
            completion: { [weak self] code in
                guard let self else { return }
                CleanScanCache.shared.invalidatePaths([
                    BrewCore.shared.cellar,
                    BrewCore.shared.caskroom,
                    BrewCore.shared.cacheDir
                ])
                self.done(id, Int32(code))
                self.resolve(id, ["code": code])
            }
        )
    }

    // MARK: - 系统能力

    private func revealPath(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        let clean = path.components(separatedBy: "\n").first ?? path
        let expanded = (clean as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expanded)])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: (expanded as NSString).deletingLastPathComponent))
        }
    }

    private func openURL(_ urlString: String?) {
        guard let urlString, let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    private func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    // MARK: - 回调

    private func resolveEncodable<T: Encodable>(_ id: String, _ value: T) {
        let json = BridgeJSONCodec.encodeToJSONString(value) ?? "null"
        let idLiteral = Self.jsonString(id)
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("window.__brew.resolve(\(idLiteral), \(json))")
        }
    }

    private func resolve(_ id: String, _ payload: Any) {
        let json = Self.jsonString(payload)
        let idLiteral = Self.jsonString(id)
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("window.__brew.resolve(\(idLiteral), \(json))")
        }
    }

    private func reject(_ id: String, _ message: String) {
        AppLogger.shared.warn("Bridge", "reject(\(id)): \(message)")
        let idLiteral = Self.jsonString(id)
        let messageLiteral = Self.jsonString(message)
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("window.__brew.reject(\(idLiteral), \(messageLiteral))")
        }
    }

    private func streamLine(_ id: String, _ line: String) {
        logCoalescer.append(id: id, line: line)
    }

    private func stream(_ id: String, _ payload: [String: Any]) {
        let idLiteral = Self.jsonString(id)
        let json = Self.jsonString(payload)
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("window.__brew.stream(\(idLiteral), \(json))")
        }
    }

    private func done(_ id: String, _ code: Int32) {
        logCoalescer.flush(id: id)
        let idLiteral = Self.jsonString(id)
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("window.__brew.done(\(idLiteral), \(code))")
        }
    }

    // MARK: - JSON

    private static func toJSONable<T: Encodable>(_ value: T) -> Any {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        return object
    }

    private static func jsonString(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return text
    }

    private static func jsonString(_ value: String) -> String {
        return jsonString(value as Any)
    }

    // MARK: - 注入脚本

    private static let bridgeScript = """
    (function () {
      var seq = 0;
      var pending = {};
      window.__brew = {
        call: function (action, args, onStream) {
          return new Promise(function (resolve, reject) {
            var id = 'r' + (++seq);
            pending[id] = { resolve: resolve, reject: reject, onStream: onStream };
            window.webkit.messageHandlers.brew.postMessage({ id: id, action: action, args: args || {} });
          });
        },
        resolve: function (id, data) {
          var entry = pending[id];
          if (entry) { delete pending[id]; entry.resolve(data); }
        },
        reject: function (id, message) {
          var entry = pending[id];
          if (entry) { delete pending[id]; entry.reject(new Error(message)); }
        },
        stream: function (id, payload) {
          var entry = pending[id];
          if (entry && entry.onStream) { entry.onStream(payload); }
          window.dispatchEvent(new CustomEvent('brew-stream', { detail: { id: id, payload: payload } }));
        },
        done: function (id, code) {
          window.dispatchEvent(new CustomEvent('brew-done', { detail: { id: id, code: code } }));
        }
      };
    })();
    """
}