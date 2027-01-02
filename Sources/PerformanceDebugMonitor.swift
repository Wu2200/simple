import UIKit
import WebKit

private final class DisplayLinkTargetProxy: NSObject {
    weak var owner: PerformanceDebugManager?

    init(owner: PerformanceDebugManager) {
        self.owner = owner
    }

    @objc func handleTick(_ link: CADisplayLink) {
        owner?.handleDisplayLinkTick(link)
    }
}

final class PerformanceDebugManager {
    static let shared = PerformanceDebugManager()
    static let didToggleNotification = NSNotification.Name("PerformanceDebugManagerDidToggleNotification")
    static let probeScriptIdentifier = "__simple_perf_debug_probe__"

    private let enabledKey = "simple_perf_debug_enabled_v1"
    private let maxEventCount = 80
    private let launchDate = Date()
    private let cachedMachineIdentifier = PerformanceSystemMetrics.machineIdentifier()
    private let cachedOSBuildVersion = PerformanceSystemMetrics.osBuildVersion()
    private let cachedPhysicalMemoryMB = PerformanceSystemMetrics.bytesToMB(ProcessInfo.processInfo.physicalMemory)
    private let cachedAppVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    private let cachedAppBuild: String = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    private var lastPanelUpdateTimestamp: CFTimeInterval = 0

    private let stateLock = NSLock()
    private var cachedEnabled: Bool
    private var events: [DebugEventEntry] = []
    private var counters: [String: Int] = [:]
    private var memoryWarningCount = 0
    private var webProcessTerminationCount = 0

    private weak var browserViewController: BrowserViewController?
    private var overlayView: FloatingDebugOverlayView?

    private var displayLink: CADisplayLink?
    private var sampleTimer: Timer?

    private var lastFrameTimestamp: CFTimeInterval = 0
    private var fpsWindowStart: CFTimeInterval = 0
    private var fpsWindowFrames: Int = 0
    private var currentFPS: Double = 0
    private var minFPS: Double = 0
    private var fpsSum: Double = 0
    private var fpsSampleCount: Int = 0
    private var maxFrameDurationMs: Double = 0
    private var jankFramesOver33ms: Int = 0
    private var severeStallsOver100ms: Int = 0
    private var freezeStallsOver250ms: Int = 0
    private var ignoreStallsUntil: CFTimeInterval = 0

    private var lastMemoryFootprintMB: Double = 0
    private var lastResidentMB: Double = 0
    private var lastAvailableMB: Double = 0
    private var lastCPUUsagePercent: Double = 0

    private var latestWebSummary: DebugWebSummary?
    private var latestWebSnapshot: DebugWebSnapshot?
    private var lastReport: PerformanceDebugReport?
    private var isSummaryPollInFlight = false
    private var summaryPollStartedAt: CFTimeInterval = 0
    private var isWebUnresponsive = false

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    var isEnabled: Bool {
        get {
            stateLock.lock()
            let value = cachedEnabled
            stateLock.unlock()
            return value
        }
        set {
            setEnabled(newValue)
        }
    }

    private init() {
        cachedEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceOrientationDidChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
    }

    func setEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = (cachedEnabled != enabled)
        cachedEnabled = enabled
        stateLock.unlock()

        UserDefaults.standard.set(enabled, forKey: enabledKey)

        let applyOnMain = { [weak self] in
            guard let self = self else { return }
            if enabled {
                self.startMonitoring()
                self.ensureOverlayVisible()
                self.recordEvent(category: "native", level: "info", message: "已开启悬浮调试监控")
            } else {
                self.stopMonitoring()
                self.hideOverlay()
            }
            if changed {
                NotificationCenter.default.post(
                    name: Self.didToggleNotification,
                    object: nil,
                    userInfo: ["enabled": enabled]
                )
            }
        }

        if Thread.isMainThread {
            applyOnMain()
        } else {
            DispatchQueue.main.async(execute: applyOnMain)
        }
    }

    func attach(to browserVC: BrowserViewController) {
        browserViewController = browserVC
        if isEnabled {
            startMonitoring()
            ensureOverlayVisible()
        } else {
            hideOverlay()
        }
    }

    func bringOverlayToFront(below topView: UIView? = nil) {
        guard let overlay = overlayView, let superview = overlay.superview else { return }
        if let topView = topView, topView.superview === superview {
            superview.insertSubview(overlay, belowSubview: topView)
        } else {
            superview.bringSubviewToFront(overlay)
        }
    }

    func isTouchInDebugUI(_ touch: UITouch) -> Bool {
        guard let overlay = overlayView, !overlay.isHidden else { return false }
        let point = touch.location(in: overlay)
        return overlay.containsInteractivePoint(point)
    }

    func handleActiveTabChanged() {
        guard isEnabled else { return }
        latestWebSummary = nil
        latestWebSnapshot = nil
        isSummaryPollInFlight = false
        isWebUnresponsive = false
        if let tab = browserViewController?.activeTab {
            tab.applyDebugMonitoringState(enabled: true)
            let urlText = PerformanceDebugSanitizer.sanitizeURLString(tab.url?.absoluteString)
            recordEvent(category: "webkit", level: "info", message: "切换标签页: \(urlText.isEmpty ? "主页" : urlText)")
        }
        refreshUI()
    }

    func resetMetrics() {
        stateLock.lock()
        events.removeAll()
        counters.removeAll()
        memoryWarningCount = 0
        webProcessTerminationCount = 0
        stateLock.unlock()

        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        currentFPS = 0
        minFPS = 0
        fpsSum = 0
        fpsSampleCount = 0
        maxFrameDurationMs = 0
        jankFramesOver33ms = 0
        severeStallsOver100ms = 0
        freezeStallsOver250ms = 0
        latestWebSummary = nil
        latestWebSnapshot = nil
        lastReport = nil
        isWebUnresponsive = false

        if let tab = browserViewController?.activeTab, !tab.isOnHome {
            tab.webView.evaluateJavaScript(
                "if (window.__simple_debug_probe__) { window.__simple_debug_probe__.reset(); }",
                completionHandler: nil
            )
        }
        recordEvent(category: "native", level: "info", message: "已清空调试记录与统计峰值")
        refreshFullSnapshotForPanel()
    }

    func incrementCounter(_ key: String) {
        guard isEnabled else { return }
        stateLock.lock()
        counters[key, default: 0] += 1
        stateLock.unlock()
    }

    func recordMemoryWarning() {
        guard isEnabled else { return }
        stateLock.lock()
        memoryWarningCount += 1
        let count = memoryWarningCount
        stateLock.unlock()
        recordEvent(category: "memory", level: "warn", message: "收到系统内存警告 #\(count)")
    }

    func recordWebProcessTermination(url: URL?) {
        guard isEnabled else { return }
        stateLock.lock()
        webProcessTerminationCount += 1
        let count = webProcessTerminationCount
        stateLock.unlock()
        let safeURL = PerformanceDebugSanitizer.sanitizeURLString(url?.absoluteString)
        recordEvent(category: "webkit", level: "error", message: "WebContent进程被系统终止 #\(count): \(safeURL)")
    }

    func recordEvent(category: String, level: String = "info", message: String) {
        guard isEnabled else { return }
        let cleanMsg = PerformanceDebugSanitizer.truncate(message, maxLength: 240)
        stateLock.lock()
        let ts = timeFormatter.string(from: Date())
        events.append(DebugEventEntry(timestamp: ts, category: category, level: level, message: cleanMsg))
        if events.count > maxEventCount {
            events.removeFirst(events.count - maxEventCount)
        }
        stateLock.unlock()
    }

    func recordedEventsSnapshot() -> [DebugEventEntry] {
        stateLock.lock()
        let copy = events
        stateLock.unlock()
        return copy
    }

    func handleWebDebugMessage(_ body: Any) {
        guard isEnabled, let dict = body as? [String: Any] else { return }
        let kind = (dict["kind"] as? String) ?? "web"
        let level = (dict["level"] as? String) ?? "warn"
        let message = (dict["message"] as? String) ?? ""
        if !message.isEmpty {
            recordEvent(category: kind, level: level, message: message)
        }
    }

    @objc private func handleAppWillResignActive() {
        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        ignoreStallsUntil = CACurrentMediaTime() + 1.5
    }

    @objc private func handleAppDidBecomeActive() {
        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        ignoreStallsUntil = CACurrentMediaTime() + 1.2
    }

    @objc private func handleDeviceOrientationDidChange() {
        guard isEnabled else { return }
        let device = UIDevice.current.orientation
        let sceneOrientation: UIInterfaceOrientation
        if let vc = browserViewController {
            sceneOrientation = CustomPlayerOrientationManager.currentInterfaceOrientation(for: vc)
        } else {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            sceneOrientation = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.interfaceOrientation ?? .unknown
        }
        recordEvent(
            category: "rotation",
            level: "info",
            message: "物理方向变化 -> \(CustomPlayerOrientationManager.describe(deviceOrientation: device)) (scene=\(CustomPlayerOrientationManager.describe(interfaceOrientation: sceneOrientation)))"
        )
    }

    func recordOrientationStateIfMismatched(sceneOrientation: UIInterfaceOrientation, reason: String) {
        guard isEnabled else { return }
        let device = UIDevice.current.orientation
        let mismatch = (device.isPortrait && !sceneOrientation.isPortrait) || (device.isLandscape && !sceneOrientation.isLandscape)
        guard mismatch else { return }
        recordEvent(
            category: "rotation",
            level: "warn",
            message: "方向不一致(\(reason)): device=\(CustomPlayerOrientationManager.describe(deviceOrientation: device)) scene=\(CustomPlayerOrientationManager.describe(interfaceOrientation: sceneOrientation))"
        )
    }

    private func startMonitoring() {
        if displayLink == nil {
            lastFrameTimestamp = 0
            fpsWindowStart = 0
            fpsWindowFrames = 0
            ignoreStallsUntil = CACurrentMediaTime() + 0.8
            let proxy = DisplayLinkTargetProxy(owner: self)
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkTargetProxy.handleTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if sampleTimer == nil {
            sampleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.handleSampleTimerTick()
            }
            if let timer = sampleTimer {
                RunLoop.main.add(timer, forMode: .common)
            }
            handleSampleTimerTick()
        }
    }

    private func stopMonitoring() {
        displayLink?.invalidate()
        displayLink = nil
        sampleTimer?.invalidate()
        sampleTimer = nil
        isSummaryPollInFlight = false
        isWebUnresponsive = false
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = link.timestamp
        guard lastFrameTimestamp > 0 else {
            lastFrameTimestamp = now
            fpsWindowStart = now
            fpsWindowFrames = 0
            return
        }

        let dt = now - lastFrameTimestamp
        lastFrameTimestamp = now

        if now >= ignoreStallsUntil && dt > 0 && dt < 30.0 {
            let dtMs = dt * 1000.0
            if dtMs > maxFrameDurationMs {
                maxFrameDurationMs = PerformanceSystemMetrics.round1(dtMs)
            }
            if dtMs > 33.3 {
                jankFramesOver33ms += 1
            }
            if dtMs > 100.0 {
                severeStallsOver100ms += 1
                recordEvent(
                    category: "native",
                    level: dtMs > 250.0 ? "error" : "warn",
                    message: "原生主线程卡顿 \(Int(dtMs))ms"
                )
            }
            if dtMs > 250.0 {
                freezeStallsOver250ms += 1
            }
        }

        fpsWindowFrames += 1
        let elapsed = now - fpsWindowStart
        if elapsed >= 0.5 {
            let fps = Double(fpsWindowFrames) / elapsed
            currentFPS = PerformanceSystemMetrics.round1(fps)
            if now >= ignoreStallsUntil && fps > 0 {
                if minFPS == 0 || currentFPS < minFPS {
                    minFPS = currentFPS
                }
                fpsSum += currentFPS
                fpsSampleCount += 1
            }
            fpsWindowStart = now
            fpsWindowFrames = 0
        }
    }

    private func handleSampleTimerTick() {
        let mem = PerformanceSystemMetrics.processMemoryInfo()
        lastMemoryFootprintMB = PerformanceSystemMetrics.bytesToMB(mem.footprintBytes)
        lastResidentMB = PerformanceSystemMetrics.bytesToMB(mem.residentBytes)
        lastAvailableMB = PerformanceSystemMetrics.bytesToMB(mem.availableBytes)
        lastCPUUsagePercent = PerformanceSystemMetrics.processCPUUsagePercent()

        pollActiveWebSummaryIfNeeded()
        refreshUI()
    }

    private func pollActiveWebSummaryIfNeeded() {
        guard let vc = browserViewController else { return }
        let tab = vc.activeTab
        guard !tab.isOnHome, !tab.isDisplayingFailurePage, tab.url != nil else {
            latestWebSummary = nil
            isWebUnresponsive = false
            return
        }

        let now = CACurrentMediaTime()
        if isSummaryPollInFlight {
            if (now - summaryPollStartedAt) >= 2.0 {
                isWebUnresponsive = true
                refreshUI()
            }
            return
        }

        isSummaryPollInFlight = true
        summaryPollStartedAt = now
        let targetTabId = tab.id

        let js = """
        (function() {
            if (!window.__simple_debug_probe__ || !window.__simple_debug_probe__.active) {
                return "__NEEDS_INJECT__";
            }
            return window.__simple_debug_probe__.getSummary();
        })();
        """

        tab.webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self else { return }
            self.isSummaryPollInFlight = false
            self.isWebUnresponsive = false

            guard self.browserViewController?.activeTab.id == targetTabId else { return }
            if let str = result as? String {
                if str == "__NEEDS_INJECT__" {
                    tab.applyDebugMonitoringState(enabled: true)
                    return
                }
                if let data = str.data(using: .utf8),
                   let summary = try? JSONDecoder().decode(DebugWebSummary.self, from: data) {
                    self.latestWebSummary = summary
                }
            }
            self.refreshPillOnly()
        }
    }

    private func ensureOverlayVisible() {
        guard let vc = browserViewController else { return }
        if let existing = overlayView, existing.superview === vc.view {
            existing.isHidden = false
            bringOverlayToFront(below: vc.currentToastView)
            refreshUI(forcePanel: true)
            return
        }

        overlayView?.removeFromSuperview()
        let overlay = FloatingDebugOverlayView(frame: vc.view.bounds)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.onCopyTapped = { [weak self] completion in
            self?.copyFullReportToClipboard(showToast: true) { report in
                completion(!report.web.probeTimedOut)
            }
        }
        overlay.onRefreshTapped = { [weak self] in
            self?.refreshFullSnapshotForPanel()
        }
        overlay.onClearTapped = { [weak self] in
            self?.resetMetrics()
        }
        overlay.onExpandChanged = { [weak self] isExpanded in
            if isExpanded {
                self?.refreshFullSnapshotForPanel()
            } else {
                self?.refreshPillOnly()
            }
        }

        vc.view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: vc.view.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: vc.view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: vc.view.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: vc.view.bottomAnchor)
        ])
        overlayView = overlay
        bringOverlayToFront(below: vc.currentToastView)
        refreshUI(forcePanel: true)
    }

    private func hideOverlay() {
        overlayView?.removeFromSuperview()
        overlayView = nil
    }

    func refreshFullSnapshotForPanel() {
        guard isEnabled else { return }
        collectFullReport { [weak self] report in
            guard let self = self else { return }
            self.lastReport = report
            self.latestWebSnapshot = report.web
            self.refreshUI(forcePanel: true)
        }
    }

    func copyFullReportToClipboard(showToast: Bool = true, completion: ((PerformanceDebugReport) -> Void)? = nil) {
        collectFullReport { [weak self] report in
            guard let self = self else { return }
            self.lastReport = report
            self.latestWebSnapshot = report.web
            let text = report.formattedClipboardText()
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if showToast {
                if report.web.probeTimedOut {
                    self.browserViewController?.showToastNotice("已复制调试数据，网页主线程无响应")
                } else {
                    self.browserViewController?.showToastNotice("已复制调试数据")
                }
            }
            self.refreshUI()
            completion?(report)
        }
    }

    func collectFullReport(completion: @escaping (PerformanceDebugReport) -> Void) {
        let deviceSnapshot = buildDeviceSnapshot()
        let nativeSnapshot = buildNativeSnapshot()
        let currentEvents = recordedEventsSnapshot()
        let capturedAt = isoFormatter.string(from: Date())

        guard let vc = browserViewController else {
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: "",
                pageTitle: "",
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: DebugWebSnapshot.empty(probeError: "浏览器视图未挂载"),
                events: currentEvents
            )
            completion(report)
            return
        }

        let tab = vc.activeTab
        let safePageURL = PerformanceDebugSanitizer.sanitizeURLString(tab.url?.absoluteString ?? tab.webView.url?.absoluteString)
        let safeTitle = PerformanceDebugSanitizer.truncate(tab.title, maxLength: 120)

        if tab.isOnHome || tab.isDisplayingFailurePage || safePageURL.isEmpty {
            let web = DebugWebSnapshot.empty(
                url: safePageURL,
                title: safeTitle,
                probeError: tab.isOnHome ? "当前在主页" : "当前在错误页"
            )
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: safePageURL,
                pageTitle: safeTitle,
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: web,
                events: currentEvents
            )
            completion(report)
            return
        }

        var completed = false
        let finish: (DebugWebSnapshot) -> Void = { webSnapshot in
            guard !completed else { return }
            completed = true
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: safePageURL,
                pageTitle: safeTitle,
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: webSnapshot,
                events: self.recordedEventsSnapshot()
            )
            completion(report)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard !completed else { return }
            var fallback = self?.latestWebSnapshot ?? DebugWebSnapshot.empty(url: safePageURL, title: safeTitle)
            if let summary = self?.latestWebSummary {
                fallback.webFPS = summary.webFPS
                fallback.minWebFPS = summary.minWebFPS
                fallback.maxRafGapMs = summary.maxRafGapMs
                fallback.rafStallsOver100ms = summary.rafStallsOver100ms
                fallback.longTaskCount = summary.longTaskCount
                fallback.longTaskMaxMs = summary.longTaskMaxMs
                fallback.eventLoopMaxLagMs = summary.eventLoopMaxLagMs
                fallback.domNodeCount = summary.domNodeCount
                fallback.mutationRatePerSec = summary.mutationRatePerSec
            }
            fallback.probeTimedOut = true
            fallback.probeError = "网页JS主线程超过1500ms无响应"
            self?.recordEvent(category: "web", level: "error", message: "采样超时: 网页JS主线程超过1500ms无响应")
            finish(fallback)
        }

        let evalJS = """
        (function() {
            if (!window.__simple_debug_probe__ || !window.__simple_debug_probe__.active) {
                \(Self.probeScriptSource)
            }
            if (window.__simple_debug_probe__) {
                return window.__simple_debug_probe__.collectSnapshot();
            }
            return "";
        })();
        """

        tab.webView.evaluateJavaScript(evalJS) { result, error in
            guard !completed else { return }
            if let str = result as? String, !str.isEmpty,
               let data = str.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(DebugWebSnapshot.self, from: data) {
                finish(decoded)
                return
            }
            let errText = error?.localizedDescription ?? "网页快照解析失败"
            finish(DebugWebSnapshot.empty(url: safePageURL, title: safeTitle, probeError: errText))
        }
    }

    private func buildDeviceSnapshot() -> DebugDeviceSnapshot {
        let processInfo = ProcessInfo.processInfo
        let screen = UIScreen.main
        return DebugDeviceSnapshot(
            machine: cachedMachineIdentifier,
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion,
            osBuild: cachedOSBuildVersion,
            processorCount: processInfo.processorCount,
            activeProcessorCount: processInfo.activeProcessorCount,
            physicalMemoryMB: cachedPhysicalMemoryMB,
            thermalState: PerformanceSystemMetrics.thermalStateName(processInfo.thermalState),
            isLowPowerMode: processInfo.isLowPowerModeEnabled,
            screenWidth: PerformanceSystemMetrics.round1(Double(screen.bounds.width)),
            screenHeight: PerformanceSystemMetrics.round1(Double(screen.bounds.height)),
            screenScale: PerformanceSystemMetrics.round1(Double(screen.scale)),
            maxRefreshRateHz: screen.maximumFramesPerSecond,
            appVersion: cachedAppVersion,
            appBuild: cachedAppBuild,
            uptimeSeconds: PerformanceSystemMetrics.round1(Date().timeIntervalSince(launchDate))
        )
    }

    private func buildNativeSnapshot(refreshSystemMetrics: Bool = true) -> DebugNativeSnapshot {
        if refreshSystemMetrics {
            let mem = PerformanceSystemMetrics.processMemoryInfo()
            lastMemoryFootprintMB = PerformanceSystemMetrics.bytesToMB(mem.footprintBytes)
            lastResidentMB = PerformanceSystemMetrics.bytesToMB(mem.residentBytes)
            lastAvailableMB = PerformanceSystemMetrics.bytesToMB(mem.availableBytes)
            lastCPUUsagePercent = PerformanceSystemMetrics.processCPUUsagePercent()
        }

        let footprintMB = lastMemoryFootprintMB
        let residentMB = lastResidentMB
        let availableMB = lastAvailableMB
        let cpuUsage = lastCPUUsagePercent

        let vc = browserViewController
        let tabs = vc?.tabs ?? []
        let activeIndex = vc?.activeTabIndex ?? 0
        let activeTab = vc?.activeTab
        let currentURLString = activeTab?.url?.absoluteString ?? activeTab?.webView.url?.absoluteString ?? ""
        let currentHost = activeTab?.url?.host ?? activeTab?.webView.url?.host

        let loadedWebTabCount = tabs.filter { tab in
            guard let urlStr = tab.webView.url?.absoluteString else { return false }
            return !urlStr.isEmpty && urlStr != "about:blank"
        }.count

        let selectedUA = UserAgentStore.shared.getSelectedItem()
        let preferredMode: String
        if let mode = activeTab?.webView.configuration.defaultWebpagePreferences.preferredContentMode {
            switch mode {
            case .desktop:
                preferredMode = "desktop"
            case .mobile:
                preferredMode = "mobile"
            case .recommended:
                preferredMode = "recommended"
            @unknown default:
                preferredMode = "unknown"
            }
        } else {
            preferredMode = "unknown"
        }

        let activeScriptCount = activeTab?.cachedUserScriptCount ?? 0
        let activeUserScriptChars = activeTab?.cachedUserScriptChars ?? 0

        let allUserScripts = UserScriptStore.shared.loadScripts()
        let enabledScripts = allUserScripts.filter { $0.isEnabled }
        let allowScriptsForHost = TabItem.shouldAllowUserScripts(forHost: currentHost)
        let matchedNames: [String]
        if allowScriptsForHost && !currentURLString.isEmpty && currentURLString != "about:blank" {
            matchedNames = enabledScripts
                .filter { UserScriptStore.shared.isScriptMatching(script: $0, urlString: currentURLString) }
                .map { "\($0.name)[\($0.runAt ?? "document-idle")]" }
        } else {
            matchedNames = []
        }

        let adBlockSummary = AdBlockManager.shared.currentDebugSummary(forHost: currentHost)

        stateLock.lock()
        let countersCopy = counters
        let memWarn = memoryWarningCount
        let procTerm = webProcessTerminationCount
        stateLock.unlock()

        let avgFPS = fpsSampleCount > 0 ? PerformanceSystemMetrics.round1(fpsSum / Double(fpsSampleCount)) : currentFPS
        let deviceOrientationText = CustomPlayerOrientationManager.describe(deviceOrientation: UIDevice.current.orientation)
        let sceneOrientationText: String
        let supportedMaskText: String
        let topVCName: String
        if let vc = vc {
            let scene = CustomPlayerOrientationManager.activeWindowScene(for: vc)
            sceneOrientationText = CustomPlayerOrientationManager.describe(interfaceOrientation: scene?.interfaceOrientation ?? .unknown)
            var topVC: UIViewController = vc
            while let presented = topVC.presentedViewController, !presented.isBeingDismissed {
                topVC = presented
            }
            topVCName = String(describing: type(of: topVC))
            let mask = UIApplication.shared.supportedInterfaceOrientations(for: vc.viewIfLoaded?.window)
            supportedMaskText = "app=\(CustomPlayerOrientationManager.describe(mask: mask))/top=\(CustomPlayerOrientationManager.describe(mask: topVC.supportedInterfaceOrientations))"
        } else {
            sceneOrientationText = "unknown"
            topVCName = "none"
            supportedMaskText = CustomPlayerOrientationManager.describe(mask: CustomPlayerOrientationManager.supportedOrientations)
        }

        return DebugNativeSnapshot(
            currentFPS: currentFPS,
            minFPS: minFPS,
            avgFPS: avgFPS,
            maxFrameDurationMs: maxFrameDurationMs,
            jankFramesOver33ms: jankFramesOver33ms,
            severeStallsOver100ms: severeStallsOver100ms,
            freezeStallsOver250ms: freezeStallsOver250ms,
            physFootprintMB: footprintMB,
            residentMemoryMB: residentMB,
            availableMemoryMB: availableMB,
            appCPUUsagePercent: cpuUsage,
            memoryWarningCount: memWarn,
            webProcessTerminationCount: procTerm,
            tabCount: tabs.count,
            activeTabIndex: activeIndex,
            loadedWebTabCount: loadedWebTabCount,
            activeTabIsLoading: activeTab?.isLoading ?? false,
            activeTabWebViewIsLoading: activeTab?.webView.isLoading ?? false,
            activeTabEstimatedProgress: PerformanceSystemMetrics.round1((activeTab?.webView.estimatedProgress ?? 0) * 100.0) / 100.0,
            activeTabHasCommitted: activeTab?.hasCommittedCurrentPage ?? false,
            activeTabReloadCoverVisible: activeTab?.isReloadCoverVisible ?? false,
            activeTabWebViewURL: PerformanceDebugSanitizer.sanitizeURLString(activeTab?.webView.url?.absoluteString),
            isFullscreen: vc?.isFullscreen ?? false,
            deviceOrientation: deviceOrientationText,
            sceneOrientation: sceneOrientationText,
            supportedOrientationsMask: supportedMaskText,
            topViewControllerName: topVCName,
            videoPlayerFullscreen: vc?.activeVideoPlayerVC?.isPlayerFullscreen ?? false,
            eyeProtectionEnabled: EyeProtectionManager.shared.isEnabled,
            userAgentMode: UserAgentStore.shared.currentMode.rawValue,
            selectedUAName: selectedUA.name,
            customUserAgent: activeTab?.webView.customUserAgent ?? selectedUA.uaString,
            preferredContentMode: preferredMode,
            activeTabUserScriptCount: activeScriptCount,
            activeTabUserScriptChars: activeUserScriptChars,
            enabledUserScriptCount: enabledScripts.count,
            matchedUserScripts: matchedNames,
            adBlockGlobalEnabled: adBlockSummary.globalEnabled,
            adBlockEnabledForHost: adBlockSummary.hostEnabled,
            adBlockReady: adBlockSummary.isReady,
            adBlockEnabledSubscriptions: adBlockSummary.enabledSubscriptionCount,
            adBlockRuleListCount: adBlockSummary.inMemoryRuleListCount,
            adBlockCosmeticScriptCount: adBlockSummary.inMemoryCosmeticScriptCount,
            adBlockCosmeticScriptChars: adBlockSummary.inMemoryCosmeticScriptChars,
            adBlockTotalRuleCount: adBlockSummary.totalCompiledRuleCount,
            nativeCounters: countersCopy
        )
    }

    private func refreshPillOnly() {
        guard let overlay = overlayView else { return }
        let appFPSInt = Int(currentFPS.rounded())
        let memInt = Int(lastMemoryFootprintMB.rounded())
        let webFPS = latestWebSummary?.webFPS ?? latestWebSnapshot?.webFPS
        let pillText: String
        let statusColor: UIColor

        if isWebUnresponsive {
            pillText = "\(appFPSInt)/卡死 · \(memInt)M"
            statusColor = .systemRed
        } else if let webFPS = webFPS, webFPS > 0 {
            let webFPSInt = Int(webFPS.rounded())
            pillText = "\(appFPSInt)/\(webFPSInt) · \(memInt)M"
            let worst = min(currentFPS, webFPS)
            if worst < 30 {
                statusColor = .systemRed
            } else if worst < 50 {
                statusColor = .systemOrange
            } else {
                statusColor = .systemGreen
            }
        } else {
            pillText = "\(appFPSInt) FPS · \(memInt)M"
            if currentFPS > 0 && currentFPS < 30 {
                statusColor = .systemRed
            } else if currentFPS > 0 && currentFPS < 50 {
                statusColor = .systemOrange
            } else {
                statusColor = .systemGreen
            }
        }

        overlay.updatePill(text: pillText, statusColor: statusColor)
    }

    private func refreshUI(forcePanel: Bool = false) {
        refreshPillOnly()
        guard let overlay = overlayView, overlay.isExpanded else { return }
        if !forcePanel && overlay.isUserInteracting {
            return
        }
        let now = CACurrentMediaTime()
        if !forcePanel && (now - lastPanelUpdateTimestamp) < 0.95 {
            return
        }
        lastPanelUpdateTimestamp = now

        let device = buildDeviceSnapshot()
        let native = buildNativeSnapshot(refreshSystemMetrics: false)
        let web = latestWebSnapshot ?? lastReport?.web ?? DebugWebSnapshot.empty()
        let currentEvents = recordedEventsSnapshot()
        let pageURL = PerformanceDebugSanitizer.sanitizeURLString(browserViewController?.activeTab.url?.absoluteString)
        overlay.updatePanelContent(
            pageURL: pageURL,
            device: device,
            native: native,
            webSummary: latestWebSummary,
            webSnapshot: web,
            isWebUnresponsive: isWebUnresponsive,
            events: currentEvents
        )
    }
}
