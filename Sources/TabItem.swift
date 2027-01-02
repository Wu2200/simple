import UIKit
import WebKit

final class TabItem: NSObject {
    static let reloadLivenessTimeout: TimeInterval = 2.0
    static let reloadNavigationStartTimeout: TimeInterval = 2.5
    static let reloadColdStartGracePeriod: TimeInterval = 2.0
    private static let scriptMessageHandlerNames = [
        "GM",
        "DownloadBridge",
        "ContextMenuBridge",
        "HistoryBridge",
        "ResourceBridge",
        "DebugBridge",
        "PlayerBridge"
    ]

    struct ReloadLivenessState {
        var probeResponded = false
        var navigationStarted = false
        var cancelled = false
        var isAdBlockBlocking = false
        var isWithinColdStartWindow = false
        var isOnHome = false
        var isDestroyed = false
        var isSuspendingToBlank = false
        var hasValidTargetURL = false
        var isAppActive = true

        var shouldRebuild: Bool {
            !cancelled &&
            !isDestroyed &&
            !isOnHome &&
            !isSuspendingToBlank &&
            hasValidTargetURL &&
            !isAdBlockBlocking &&
            !isWithinColdStartWindow &&
            isAppActive &&
            !probeResponded &&
            !navigationStarted
        }
    }

    let id = UUID()
    private(set) var webView: WKWebView
    private let reloadCoverView = UIView()
    private var webViewCreatedAt: TimeInterval = 0
    private var reloadWatchdogToken: UUID?
    private var reloadWatchdogWorkItem: DispatchWorkItem?
    private var reloadNavigationWatchdogWorkItem: DispatchWorkItem?
    private var blankRecoveryProbeToken: UUID?
    private var blankRecoveryTimeoutWorkItem: DispatchWorkItem?
    private var reloadLivenessState = ReloadLivenessState()
    let gmBridgeToken = UUID().uuidString
    var title = "主页"
    var url: URL?
    var isLoading = false
    var snapshot: UIImage?
    var registeredCommands: [RegisteredMenuCommand] = []
    var externalFrameMedia = CustomPlayerExternalMediaStore()

    var sourceTabID: UUID?
    var failedURL: URL?
    var failureError: Error?
    var isDisplayingFailurePage = false
    var previousURL: URL?
    var failureOriginURL: URL?
    var lastAutoFullscreenCheckedURL: URL?
    var hasTriggeredAutoFullscreen = false
    var isAwaitingInitialPopupNavigation = false
    var isClosingBlockedPopup = false
    var isClosingDownloadTab = false
    var isExplicitUserLoad = false
    private var pendingRestoreURL: URL?
    var needsReloadAfterTermination = false
    private var lastTerminationReloadTime: TimeInterval = 0
    private var rapidTerminationCount: Int = 0

    static func shouldRecoverBlankDocumentProbe(
        probeHref: String?,
        nodeCount: Int,
        readyState: String,
        tabURL: URL?
    ) -> Bool {
        guard let tabURL = tabURL,
              let scheme = tabURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        let cleanHref = probeHref?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if cleanHref.isEmpty || cleanHref == "about:blank" {
            return true
        }
        if nodeCount <= 3 && readyState.lowercased() == "complete" {
            return true
        }
        return false
    }

    static func shouldIgnoreBlankDocumentCallback(
        currentWebURL: URL?,
        tabURL: URL?,
        isOnHome: Bool,
        isDisplayingFailurePage: Bool
    ) -> Bool {
        guard !isOnHome, !isDisplayingFailurePage else { return false }
        let webStr = currentWebURL?.absoluteString ?? ""
        let isBlank = webStr.isEmpty || webStr == "about:blank"
        guard isBlank else { return false }
        let tabStr = tabURL?.absoluteString ?? ""
        return !tabStr.isEmpty && tabStr != "about:blank"
    }

    func resetRapidTerminationCount() {
        rapidTerminationCount = 0
        lastTerminationReloadTime = 0
    }

    func shouldAttemptTerminationReload() -> Bool {
        let now = Date().timeIntervalSince1970
        if now - lastTerminationReloadTime < 2.0 {
            rapidTerminationCount += 1
        } else {
            rapidTerminationCount = 0
        }
        lastTerminationReloadTime = now
        return rapidTerminationCount < 3
    }

    var hasInjectedScriptsForCurrentPage = false
    var injectedRuntimeScriptIDs = Set<String>()
    var isSuspendingToBlank = false
    var isLoadingFailureDocument = false
    var navigationActionURL: URL?
    var userScrolledDuringLoading = false
    var lastNewTabRequestedURL: URL?
    var lastNewTabRequestedTime: TimeInterval = 0
    var lastAppliedAdBlockActive: Bool?
    var cachedUserScriptCount: Int = 0
    var cachedUserScriptChars: Int = 0
    var installedScriptsSignature: String?
    var scriptDataRebuildWorkItem: DispatchWorkItem?
    var activeGMXHRTasks: [String: URLSessionDataTask] = [:]
    private var homeReturnURL: URL?
    private var homeReturnTitle: String?
    private var wasFailurePageWhenReturnedHome = false
    var hasCommittedCurrentPage = false
    private(set) var isDormantRestoreTab = false
    private var pendingAdBlockLoadToken: UUID?
    private var abandonedBackHistoryCount = 0
    private(set) var isDestroyed = false

    var isAwaitingAdBlockReadyLoad: Bool {
        pendingAdBlockLoadToken != nil
    }

    var hasPendingRestoreURL: Bool {
        pendingRestoreURL != nil
    }

    var isReloadCoverVisible: Bool {
        !reloadCoverView.isHidden && reloadCoverView.alpha > 0.01
    }

    enum HomeForwardNavigationResult: Equatable {
        case none
        case restoredImmediately(URL)
        case needsLoad(URL)
    }

    var isOnHome: Bool {
        url == nil && !isDisplayingFailurePage && !isAwaitingInitialPopupNavigation
    }

    var shouldAutoCloseUncommittedDownloadTab: Bool {
        !hasCommittedCurrentPage && sourceTabID != nil && !isExplicitUserLoad && !isOnHome
    }

    static let knownDownloadExtensions: Set<String> = [
        "ipa", "apk", "xapk", "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz",
        "dmg", "pkg", "deb", "torrent", "iso", "bin", "exe", "msi"
    ]

    static func isUserScriptURL(_ url: URL) -> Bool {
        url.path.hasSuffix(".user.js") || url.absoluteString.hasSuffix(".user.js")
    }

    static func isDirectDownloadURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return knownDownloadExtensions.contains(ext)
    }

    static func shouldAllowUserScripts(forHost host: String?) -> Bool {
        guard let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleanHost.isEmpty else {
            return true
        }
        return DomainSettingsStore.shared.getBool(domain: cleanHost, setting: "userScripts", defaultVal: true)
    }

    var canWebViewGoBack: Bool {
        webView.canGoBack && webView.backForwardList.backList.count > abandonedBackHistoryCount
    }

    var canNavigateForwardFromHome: Bool {
        isOnHome ? (homeReturnURL != nil) : webView.canGoForward
    }

    private var urlObservation: NSKeyValueObservation?
    private var titleObservation: NSKeyValueObservation?
    private var canGoBackObservation: NSKeyValueObservation?
    private var canGoForwardObservation: NSKeyValueObservation?

    weak var delegate: TabItemDelegate?

    convenience override init() {
        self.init(configuration: nil, initialHost: nil, isPopup: false)
    }

    private static func makeConfiguredWebView(
        passedConfig: WKWebViewConfiguration? = nil,
        initialHost: String?,
        isDormant: Bool = false
    ) -> (webView: SafeDropWebView, initialAdBlockActive: Bool) {
        let configuration: WKWebViewConfiguration
        if let passed = passedConfig {
            configuration = passed
        } else {
            configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .default()
        }

        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = false

        let selectedItem = UserAgentStore.shared.getSelectedItem()
        let isDesktop = selectedItem.category == .desktop || selectedItem.id == "default_mac"
        configuration.defaultWebpagePreferences.preferredContentMode = isDesktop ? .desktop : .mobile

        let userContentController = WKUserContentController()
        configuration.userContentController = userContentController
        let initialAdBlockActive: Bool
        if isDormant {
            initialAdBlockActive = AdBlockManager.shared.shouldBlock(for: initialHost)
        } else {
            initialAdBlockActive = AdBlockManager.shared.configureContentRuleLists(
                on: userContentController,
                targetHost: initialHost
            )
        }

        let safeWebView = SafeDropWebView(frame: .zero, configuration: configuration)
        return (safeWebView, initialAdBlockActive)
    }

    private func attachWebView(
        _ safeWebView: SafeDropWebView,
        initialAdBlockActive: Bool,
        initialHost: String?,
        isDormant: Bool = false
    ) {
        webViewCreatedAt = Date().timeIntervalSince1970
        isDormantRestoreTab = isDormant
        lastAppliedAdBlockActive = isDormant ? nil : initialAdBlockActive

        safeWebView.onDropNotice = { [weak self] message in
            self?.delegate?.tabRequestShowToast(message)
        }

        safeWebView.customUserAgent = UserAgentStore.shared.getSelectedUA()

        let controller = safeWebView.configuration.userContentController
        for name in Self.scriptMessageHandlerNames {
            controller.add(WeakScriptMessageHandler(target: self), name: name)
        }

        if !isDormant {
            AdBlockManager.shared.registerAttachedWebView(safeWebView)
            rebuildUserContentScripts(forHost: initialHost, force: true)
        }

        safeWebView.navigationDelegate = self
        safeWebView.uiDelegate = self
        safeWebView.allowsLinkPreview = false
        safeWebView.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.0, *) {
            safeWebView.isFindInteractionEnabled = true
        }
        safeWebView.scrollView.keyboardDismissMode = .onDrag
        safeWebView.scrollView.contentInsetAdjustmentBehavior = .never
        safeWebView.backgroundColor = .white
        safeWebView.scrollView.backgroundColor = .white
        safeWebView.isOpaque = true

        reloadCoverView.translatesAutoresizingMaskIntoConstraints = false
        reloadCoverView.backgroundColor = .systemBackground
        reloadCoverView.isUserInteractionEnabled = false
        reloadCoverView.isHidden = true
        reloadCoverView.removeFromSuperview()
        safeWebView.addSubview(reloadCoverView)
        NSLayoutConstraint.activate([
            reloadCoverView.topAnchor.constraint(equalTo: safeWebView.topAnchor),
            reloadCoverView.leadingAnchor.constraint(equalTo: safeWebView.leadingAnchor),
            reloadCoverView.trailingAnchor.constraint(equalTo: safeWebView.trailingAnchor),
            reloadCoverView.bottomAnchor.constraint(equalTo: safeWebView.bottomAnchor)
        ])

        safeWebView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleScrollViewPan(_:)))

        urlObservation = safeWebView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self, self.webView === wv else { return }
                self.handleURLChange(wv.url)
            }
        }

        titleObservation = safeWebView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self, self.webView === wv else { return }
                self.handleTitleChange(wv.title)
            }
        }

        canGoBackObservation = safeWebView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self, self.webView === wv else { return }
                self.syncBackForwardGestureState()
                self.delegate?.tabDidUpdate(self)
            }
        }

        canGoForwardObservation = safeWebView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self, self.webView === wv else { return }
                self.delegate?.tabDidUpdate(self)
            }
        }
    }

    private func detachAndTeardownWebView(_ oldWebView: WKWebView, sendBlankAndPauseMedia: Bool) {
        urlObservation?.invalidate()
        urlObservation = nil
        titleObservation?.invalidate()
        titleObservation = nil
        canGoBackObservation?.invalidate()
        canGoBackObservation = nil
        canGoForwardObservation?.invalidate()
        canGoForwardObservation = nil

        reloadCoverView.layer.removeAllAnimations()
        reloadCoverView.alpha = 0
        reloadCoverView.isHidden = true
        reloadCoverView.removeFromSuperview()

        AdBlockManager.shared.detach(from: oldWebView)
        for (_, task) in activeGMXHRTasks {
            task.cancel()
        }
        activeGMXHRTasks.removeAll()
        if let safeOld = oldWebView as? SafeDropWebView {
            safeOld.onDropNotice = nil
        }
        oldWebView.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(handleScrollViewPan(_:)))
        oldWebView.navigationDelegate = nil
        oldWebView.uiDelegate = nil
        oldWebView.stopLoading()

        if sendBlankAndPauseMedia {
            oldWebView.evaluateJavaScript("""
            (function(){
                try {
                    var media = document.querySelectorAll('audio, video');
                    for(var i=0; i<media.length; i++){
                        media[i].pause();
                        media[i].src = '';
                        media[i].load();
                    }
                } catch(e){}
            })();
            """, completionHandler: nil)
        }

        let controller = oldWebView.configuration.userContentController
        for name in Self.scriptMessageHandlerNames {
            controller.removeScriptMessageHandler(forName: name)
        }

        if sendBlankAndPauseMedia {
            oldWebView.load(URLRequest(url: URL(string: "about:blank")!))
        }
        oldWebView.removeFromSuperview()
    }

    init(
        configuration passedConfig: WKWebViewConfiguration? = nil,
        initialHost: String? = nil,
        isPopup: Bool = false,
        isDormant: Bool = false
    ) {
        let created = Self.makeConfiguredWebView(
            passedConfig: passedConfig,
            initialHost: initialHost,
            isDormant: isDormant
        )
        webView = created.webView
        super.init()

        isAwaitingInitialPopupNavigation = isPopup
        attachWebView(
            created.webView,
            initialAdBlockActive: created.initialAdBlockActive,
            initialHost: initialHost,
            isDormant: isDormant
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCustomPlayerSettingsUpdatedNotification(_:)),
            name: CustomPlayerSettings.didUpdateNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAdBlockRulesAppliedNotification(_:)),
            name: NSNotification.Name("SimpleAdBlockRulesApplied"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleUserScriptsUpdatedNotification(_:)),
            name: UserScriptStore.didUpdateScriptsNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScriptDataUpdatedNotification(_:)),
            name: ScriptDataStore.didUpdateValuesNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarningNotification),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDebugModeToggledNotification(_:)),
            name: PerformanceDebugManager.didToggleNotification,
            object: nil
        )
    }

    deinit {
        reloadWatchdogWorkItem?.cancel()
        reloadWatchdogWorkItem = nil
        reloadNavigationWatchdogWorkItem?.cancel()
        reloadNavigationWatchdogWorkItem = nil
        reloadWatchdogToken = nil
        blankRecoveryTimeoutWorkItem?.cancel()
        blankRecoveryTimeoutWorkItem = nil
        blankRecoveryProbeToken = nil
        scriptDataRebuildWorkItem?.cancel()
        scriptDataRebuildWorkItem = nil
        for (_, task) in activeGMXHRTasks {
            task.cancel()
        }
        activeGMXHRTasks.removeAll()
        NotificationCenter.default.removeObserver(self)
        urlObservation?.invalidate()
        urlObservation = nil
        titleObservation?.invalidate()
        titleObservation = nil
        canGoBackObservation?.invalidate()
        canGoBackObservation = nil
        canGoForwardObservation?.invalidate()
        canGoForwardObservation = nil
        delegate = nil

        guard !isDestroyed else { return }
        isDestroyed = true

        let wv = webView
        let cover = reloadCoverView
        let handlerNames = Self.scriptMessageHandlerNames
        let cleanupOnMain = {
            cover.layer.removeAllAnimations()
            cover.alpha = 0
            cover.isHidden = true
            cover.removeFromSuperview()
            AdBlockManager.shared.detach(from: wv)
            (wv as? SafeDropWebView)?.onDropNotice = nil
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.stopLoading()
            let controller = wv.configuration.userContentController
            for name in handlerNames {
                controller.removeScriptMessageHandler(forName: name)
            }
            wv.load(URLRequest(url: URL(string: "about:blank")!))
            wv.removeFromSuperview()
        }

        if Thread.isMainThread {
            cleanupOnMain()
        } else {
            DispatchQueue.main.async(execute: cleanupOnMain)
        }
    }

    @objc private func handleScrollViewPan(_ gesture: UIPanGestureRecognizer) {
        if isLoading && (gesture.state == .began || gesture.state == .changed) {
            userScrolledDuringLoading = true
        }
    }

    func showReloadCover() {
        guard !isDestroyed else { return }
        reloadCoverView.layer.removeAllAnimations()
        reloadCoverView.alpha = 1
        reloadCoverView.isHidden = false
        webView.bringSubviewToFront(reloadCoverView)
    }

    func activateIfDormant(forHost explicitHost: String? = nil) {
        guard isDormantRestoreTab, !isDestroyed else { return }
        isDormantRestoreTab = false
        let effectiveHost = explicitHost ?? url?.host ?? webView.url?.host
        AdBlockManager.shared.registerAttachedWebView(webView)
        AdBlockManager.shared.applyRules(to: webView, targetHost: effectiveHost)
        lastAppliedAdBlockActive = AdBlockManager.shared.shouldBlock(for: effectiveHost)
        rebuildUserContentScripts(forHost: effectiveHost, force: false)
    }

    func cancelPendingAdBlockLoad() {
        pendingAdBlockLoadToken = nil
    }

    func loadRequestWhenAdBlockReady(_ request: URLRequest, showCover: Bool = false) {
        guard !isDestroyed else { return }
        let targetURL = request.url
        activateIfDormant(forHost: targetURL?.host)
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()

        if showCover {
            showReloadCover()
        }
        isLoading = true
        delegate?.tabDidUpdate(self)

        let executeLoad: (WKWebView) -> Void = { [weak self] targetWebView in
            guard let self = self,
                  !self.isDestroyed,
                  !self.isOnHome,
                  self.webView === targetWebView else {
                return
            }
            if let targetURL = targetURL, let currentURL = self.url, currentURL != targetURL {
                return
            }
            if let host = targetURL?.host {
                self.syncAdBlockStateIfNeeded(forHost: host)
            }
            targetWebView.load(request)
        }

        let currentWebView = webView
        if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
            let token = UUID()
            pendingAdBlockLoadToken = token
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "info",
                message: "等待AdBlock就绪后加载: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL?.absoluteString))"
            )
            AdBlockManager.shared.performWhenReady { [weak self, weak currentWebView] in
                guard let self = self,
                      let currentWebView = currentWebView,
                      self.pendingAdBlockLoadToken == token else {
                    return
                }
                self.pendingAdBlockLoadToken = nil
                executeLoad(currentWebView)
            }
        } else {
            executeLoad(currentWebView)
        }
    }

    func hideReloadCover() {
        guard !reloadCoverView.isHidden else { return }
        if isDestroyed || reloadCoverView.superview == nil || reloadCoverView.window == nil {
            reloadCoverView.layer.removeAllAnimations()
            reloadCoverView.alpha = 0
            reloadCoverView.isHidden = true
            return
        }
        UIView.animate(withDuration: 0.15, animations: { [weak self] in
            self?.reloadCoverView.alpha = 0
        }) { [weak self] finished in
            guard let self = self else { return }
            if finished || self.reloadCoverView.alpha <= 0.01 {
                self.reloadCoverView.isHidden = true
            }
        }
    }

    func stopLoading() {
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        isLoading = false
        hideReloadCover()
        webView.stopLoading()
    }

    private func normalizedWebURL(_ candidate: URL?) -> URL? {
        guard let candidate = candidate else { return nil }
        let str = candidate.absoluteString
        guard !str.isEmpty && str != "about:blank" else { return nil }
        return candidate
    }

    func cancelBlankRecoveryProbe() {
        blankRecoveryTimeoutWorkItem?.cancel()
        blankRecoveryTimeoutWorkItem = nil
        blankRecoveryProbeToken = nil
    }

    func probeAndRecoverIfBlankOrTerminated() {
        guard !isDestroyed,
              !isOnHome,
              !isDisplayingFailurePage,
              !isLoading,
              !isAwaitingAdBlockReadyLoad,
              !hasPendingRestoreURL,
              !isSuspendingToBlank,
              !isDormantRestoreTab,
              UIApplication.shared.applicationState == .active,
              let targetURL = normalizedWebURL(url) ?? normalizedWebURL(webView.url),
              let scheme = targetURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }

        cancelBlankRecoveryProbe()
        let token = UUID()
        let watchedWebView = webView
        blankRecoveryProbeToken = token

        let timeoutWorkItem = DispatchWorkItem { [weak self, weak watchedWebView] in
            guard let self = self,
                  let watchedWebView = watchedWebView,
                  self.blankRecoveryProbeToken == token,
                  self.webView === watchedWebView,
                  !self.isDestroyed,
                  !self.isOnHome,
                  !self.isLoading,
                  !self.isDisplayingFailurePage,
                  UIApplication.shared.applicationState == .active else {
                return
            }
            self.blankRecoveryProbeToken = nil
            self.blankRecoveryTimeoutWorkItem = nil
            PerformanceDebugManager.shared.recordEvent(
                category: "webkit",
                level: "warn",
                message: "切回标签页探测无响应，自动重建恢复: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
            )
            self.rebuildWebView(loading: targetURL)
        }
        blankRecoveryTimeoutWorkItem = timeoutWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadLivenessTimeout, execute: timeoutWorkItem)

        let probeJS = """
        (function() {
            return JSON.stringify({
                href: location.href || '',
                nodes: document.getElementsByTagName('*').length,
                readyState: document.readyState || ''
            });
        })();
        """

        watchedWebView.evaluateJavaScript(probeJS) { [weak self, weak watchedWebView] result, error in
            DispatchQueue.main.async {
                guard let self = self,
                      let watchedWebView = watchedWebView,
                      self.blankRecoveryProbeToken == token,
                      self.webView === watchedWebView else {
                    return
                }
                self.cancelBlankRecoveryProbe()

                guard !self.isDestroyed,
                      !self.isOnHome,
                      !self.isLoading,
                      !self.isDisplayingFailurePage else {
                    return
                }

                if let nsError = error as NSError?,
                   nsError.domain == WKError.errorDomain,
                   (nsError.code == WKError.Code.webContentProcessTerminated.rawValue ||
                    nsError.code == WKError.Code.webViewInvalidated.rawValue) {
                    PerformanceDebugManager.shared.recordEvent(
                        category: "webkit",
                        level: "warn",
                        message: "检测到后台标签进程已终止，自动重建恢复: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
                    )
                    self.rebuildWebView(loading: targetURL)
                    return
                }

                if let jsonStr = result as? String,
                   let data = jsonStr.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let href = obj["href"] as? String
                    let nodes = obj["nodes"] as? Int ?? 0
                    let readyState = obj["readyState"] as? String ?? ""
                    if Self.shouldRecoverBlankDocumentProbe(
                        probeHref: href,
                        nodeCount: nodes,
                        readyState: readyState,
                        tabURL: targetURL
                    ) {
                        PerformanceDebugManager.shared.recordEvent(
                            category: "webkit",
                            level: "warn",
                            message: "检测到后台标签空白文档(href=\(href ?? ""), nodes=\(nodes))，自动刷新恢复: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
                        )
                        self.reloadFromTop(checkLiveness: true, forceFreshRequest: true)
                    }
                }
            }
        }
    }

    func cancelReloadLivenessWatchdog() {
        reloadLivenessState.cancelled = true
        reloadWatchdogWorkItem?.cancel()
        reloadWatchdogWorkItem = nil
        reloadNavigationWatchdogWorkItem?.cancel()
        reloadNavigationWatchdogWorkItem = nil
        reloadWatchdogToken = nil
    }

    func markReloadLivenessProbeResponded() {
        guard reloadWatchdogToken != nil else { return }
        reloadLivenessState.probeResponded = true
        reloadWatchdogWorkItem?.cancel()
        reloadWatchdogWorkItem = nil
    }

    func markReloadLivenessNavigationStarted() {
        guard reloadWatchdogToken != nil else { return }
        reloadLivenessState.navigationStarted = true
        reloadWatchdogWorkItem?.cancel()
        reloadWatchdogWorkItem = nil
        reloadNavigationWatchdogWorkItem?.cancel()
        reloadNavigationWatchdogWorkItem = nil
        reloadWatchdogToken = nil
    }

    private func startReloadLivenessWatchdog(for targetURL: URL) {
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()

        let token = UUID()
        let watchedWebView = webView
        let state = ReloadLivenessState(
            probeResponded: false,
            navigationStarted: false,
            cancelled: false,
            isAdBlockBlocking: AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady,
            isWithinColdStartWindow: (Date().timeIntervalSince1970 - webViewCreatedAt) < Self.reloadColdStartGracePeriod,
            isOnHome: isOnHome,
            isDestroyed: isDestroyed,
            isSuspendingToBlank: isSuspendingToBlank,
            hasValidTargetURL: true,
            isAppActive: UIApplication.shared.applicationState == .active
        )
        guard state.shouldRebuild else { return }

        reloadWatchdogToken = token
        reloadLivenessState = state

        let workItem = DispatchWorkItem { [weak self, weak watchedWebView] in
            guard let self = self,
                  let watchedWebView = watchedWebView,
                  self.reloadWatchdogToken == token,
                  self.webView === watchedWebView else {
                return
            }

            self.reloadLivenessState.isAdBlockBlocking = AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady
            self.reloadLivenessState.isOnHome = self.isOnHome
            self.reloadLivenessState.isDestroyed = self.isDestroyed
            self.reloadLivenessState.isSuspendingToBlank = self.isSuspendingToBlank
            self.reloadLivenessState.isAppActive = UIApplication.shared.applicationState == .active

            let shouldRebuild = self.reloadLivenessState.shouldRebuild
            self.reloadWatchdogWorkItem = nil
            if shouldRebuild {
                self.reloadNavigationWatchdogWorkItem?.cancel()
                self.reloadNavigationWatchdogWorkItem = nil
                self.reloadWatchdogToken = nil
            }
            guard shouldRebuild else { return }

            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "warn",
                message: "网页进程超过\(Int(Self.reloadLivenessTimeout))s无响应，自动重建并刷新: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
            )
            self.rebuildWebView(loading: targetURL)
            self.delegate?.tabRequestShowToast("网页无响应，已重启并刷新")
        }

        reloadWatchdogWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadLivenessTimeout, execute: workItem)

        let navWorkItem = DispatchWorkItem { [weak self, weak watchedWebView] in
            guard let self = self,
                  let watchedWebView = watchedWebView,
                  self.reloadWatchdogToken == token,
                  self.webView === watchedWebView else {
                return
            }
            let canRebuild = !self.reloadLivenessState.cancelled &&
                !self.reloadLivenessState.navigationStarted &&
                !self.isDestroyed &&
                !self.isOnHome &&
                !self.isSuspendingToBlank &&
                !(AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady) &&
                UIApplication.shared.applicationState == .active
            self.cancelReloadLivenessWatchdog()
            guard canRebuild else { return }

            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "warn",
                message: "刷新超过\(Self.reloadNavigationStartTimeout)s未启动导航，自动重建并刷新: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
            )
            self.rebuildWebView(loading: targetURL)
            self.delegate?.tabRequestShowToast("网页无响应，已重启并刷新")
        }

        reloadNavigationWatchdogWorkItem = navWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadNavigationStartTimeout, execute: navWorkItem)

        watchedWebView.evaluateJavaScript("location.href || ''") { [weak self, weak watchedWebView] result, error in
            DispatchQueue.main.async {
                guard let self = self,
                      let watchedWebView = watchedWebView,
                      self.reloadWatchdogToken == token,
                      self.webView === watchedWebView else {
                    return
                }
                if let nsError = error as NSError? {
                    if nsError.domain == WKError.errorDomain &&
                       (nsError.code == WKError.Code.webContentProcessTerminated.rawValue ||
                        nsError.code == WKError.Code.webViewInvalidated.rawValue) {
                        self.cancelReloadLivenessWatchdog()
                        PerformanceDebugManager.shared.recordEvent(
                            category: "webkit",
                            level: "warn",
                            message: "刷新探测发现进程已终止，立即重建WebView: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
                        )
                        self.rebuildWebView(loading: targetURL)
                    }
                    return
                }
                let href = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if !href.isEmpty && href != "about:blank" {
                    self.markReloadLivenessProbeResponded()
                }
            }
        }
    }

    enum ReloadStrategy: Equatable {
        case reloadFromOrigin
        case loadIgnoringLocalCache(URL)
        case reloadFallback
    }

    static func resolveReloadStrategy(
        targetURL: URL?,
        webViewURL: URL?,
        hasCommittedCurrentPage: Bool,
        hasCurrentBackForwardItem: Bool,
        isDisplayingFailurePage: Bool,
        isReloadAfterTermination: Bool,
        forceFreshRequest: Bool = false
    ) -> ReloadStrategy {
        guard let targetURL = targetURL,
              !targetURL.absoluteString.isEmpty,
              targetURL.absoluteString != "about:blank" else {
            return .reloadFallback
        }
        if !forceFreshRequest,
           !isDisplayingFailurePage,
           !isReloadAfterTermination,
           hasCommittedCurrentPage,
           hasCurrentBackForwardItem,
           let webViewURL = webViewURL,
           webViewURL == targetURL {
            return .reloadFromOrigin
        }
        return .loadIgnoringLocalCache(targetURL)
    }

    func rebuildWebView(loading targetURL: URL) {
        guard !isDestroyed else { return }
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        resetRapidTerminationCount()

        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        externalFrameMedia.clear()
        registeredCommands.removeAll()
        injectedRuntimeScriptIDs.removeAll()
        hasInjectedScriptsForCurrentPage = false
        hasCommittedCurrentPage = false
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = true
        isSuspendingToBlank = false
        needsReloadAfterTermination = false
        userScrolledDuringLoading = false
        lastAutoFullscreenCheckedURL = nil
        abandonedBackHistoryCount = 0
        clearFailureState()

        url = targetURL
        navigationActionURL = targetURL

        let oldWebView = webView
        detachAndTeardownWebView(oldWebView, sendBlankAndPauseMedia: false)

        let created = Self.makeConfiguredWebView(initialHost: targetURL.host, isDormant: false)
        let newWebView = created.webView
        webView = newWebView
        attachWebView(newWebView, initialAdBlockActive: created.initialAdBlockActive, initialHost: targetURL.host, isDormant: false)

        delegate?.tabDidReplaceWebView(self, oldWebView: oldWebView)

        let request = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData)
        loadRequestWhenAdBlockReady(request, showCover: true)
    }

    @objc private func handleMemoryWarningNotification() {
        guard webView.window == nil else { return }
        suspendForMemoryWarning()
    }

    func reloadFromTop(
        checkLiveness: Bool = true,
        forceFreshRequest: Bool = false,
        resetTerminationCount: Bool = true
    ) {
        guard !isDestroyed else { return }
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        if resetTerminationCount {
            resetRapidTerminationCount()
        }
        let wasAfterTermination = needsReloadAfterTermination
        let wasFailurePage = isDisplayingFailurePage
        let wasCommitted = hasCommittedCurrentPage
        let hasCurrentItem = webView.backForwardList.currentItem != nil

        let targetURL = normalizedWebURL(url)
            ?? normalizedWebURL(webView.url)
            ?? normalizedWebURL(failedURL)
            ?? normalizedWebURL(previousURL)
        activateIfDormant(forHost: targetURL?.host)

        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = true
        isSuspendingToBlank = false
        needsReloadAfterTermination = false
        userScrolledDuringLoading = false
        lastAutoFullscreenCheckedURL = nil
        hasCommittedCurrentPage = false
        injectedRuntimeScriptIDs.removeAll()

        let currentWebURL = normalizedWebURL(webView.url)
        let strategy = Self.resolveReloadStrategy(
            targetURL: targetURL,
            webViewURL: currentWebURL,
            hasCommittedCurrentPage: wasCommitted,
            hasCurrentBackForwardItem: hasCurrentItem,
            isDisplayingFailurePage: wasFailurePage,
            isReloadAfterTermination: wasAfterTermination,
            forceFreshRequest: forceFreshRequest
        )

        webView.stopLoading()
        webView.scrollView.setContentOffset(.zero, animated: false)
        showReloadCover()
        isLoading = true
        delegate?.tabDidUpdate(self)

        let watchedWebView = webView
        let executeReload: () -> Void = { [weak self, weak watchedWebView] in
            guard let self = self,
                  let watchedWebView = watchedWebView,
                  !self.isDestroyed,
                  !self.isOnHome,
                  self.webView === watchedWebView else {
                return
            }
            if let host = targetURL?.host {
                self.syncAdBlockStateIfNeeded(forHost: host)
            }
            if checkLiveness, let targetURL = targetURL {
                self.startReloadLivenessWatchdog(for: targetURL)
            }
            switch strategy {
            case .reloadFromOrigin:
                PerformanceDebugManager.shared.recordEvent(
                    category: "nav",
                    level: "info",
                    message: "刷新(reloadFromOrigin): \(PerformanceDebugSanitizer.sanitizeURLString(targetURL?.absoluteString))"
                )
                if watchedWebView.reloadFromOrigin() == nil {
                    if let fallbackURL = targetURL {
                        PerformanceDebugManager.shared.recordEvent(
                            category: "nav",
                            level: "warn",
                            message: "reloadFromOrigin返回nil，回退忽略缓存加载: \(PerformanceDebugSanitizer.sanitizeURLString(fallbackURL.absoluteString))"
                        )
                        watchedWebView.load(URLRequest(url: fallbackURL, cachePolicy: .reloadIgnoringLocalCacheData))
                    } else {
                        self.cancelReloadLivenessWatchdog()
                        self.isLoading = false
                        self.hideReloadCover()
                        self.delegate?.tabDidUpdate(self)
                    }
                }
            case .loadIgnoringLocalCache(let freshURL):
                PerformanceDebugManager.shared.recordEvent(
                    category: "nav",
                    level: "info",
                    message: "刷新(忽略本地缓存): \(PerformanceDebugSanitizer.sanitizeURLString(freshURL.absoluteString))"
                )
                watchedWebView.load(URLRequest(url: freshURL, cachePolicy: .reloadIgnoringLocalCacheData))
            case .reloadFallback:
                if watchedWebView.reloadFromOrigin() == nil && watchedWebView.reload() == nil {
                    self.cancelReloadLivenessWatchdog()
                    self.isLoading = false
                    self.hideReloadCover()
                    self.delegate?.tabDidUpdate(self)
                }
            }
        }

        if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
            let token = UUID()
            pendingAdBlockLoadToken = token
            AdBlockManager.shared.performWhenReady { [weak self] in
                guard let self = self, self.pendingAdBlockLoadToken == token else { return }
                self.pendingAdBlockLoadToken = nil
                executeReload()
            }
        } else {
            executeReload()
        }
    }

    func syncBackForwardGestureState() {
        webView.allowsBackForwardNavigationGestures = !isOnHome && canWebViewGoBack
    }

    func navigateToHome() {
        if isOnHome {
            hideReloadCover()
            isLoading = false
            snapshot = nil
            syncBackForwardGestureState()
            return
        }

        let currentPageURL = (isDisplayingFailurePage ? (failedURL ?? url) : (url ?? webView.url)).flatMap { candidate -> URL? in
            let str = candidate.absoluteString
            return (str.isEmpty || str == "about:blank") ? nil : candidate
        }
        let currentPageTitle = title
        let wasFailureOrIncomplete = isDisplayingFailurePage || !hasCommittedCurrentPage

        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        webView.stopLoading()
        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        AudioPlaybackManager.shared.stopIfOwned(by: id)
        webView.evaluateJavaScript("""
        (function(){
            try {
                var media = document.querySelectorAll('audio, video');
                for (var i = 0; i < media.length; i++) {
                    media[i].pause();
                }
            } catch(e) {}
        })();
        """, completionHandler: nil)

        hideReloadCover()
        clearFailureState()
        isLoading = false
        isSuspendingToBlank = false
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = false
        url = nil
        title = "主页"
        previousURL = nil
        navigationActionURL = nil
        lastAutoFullscreenCheckedURL = nil
        hasTriggeredAutoFullscreen = false
        snapshot = nil
        injectedRuntimeScriptIDs.removeAll()
        registeredCommands.removeAll()

        if let currentPageURL = currentPageURL {
            homeReturnURL = currentPageURL
            homeReturnTitle = currentPageTitle
            wasFailurePageWhenReturnedHome = wasFailureOrIncomplete
        } else {
            homeReturnURL = nil
            homeReturnTitle = nil
            wasFailurePageWhenReturnedHome = false
        }

        syncBackForwardGestureState()
    }

    func prepareForExplicitLoad(url targetURL: URL, isUserInitiated: Bool = true) {
        activateIfDormant(forHost: targetURL.host)
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        resetRapidTerminationCount()
        if url != targetURL {
            AudioPlaybackManager.shared.clearSessionHistory(for: id)
            AudioPlaybackManager.shared.stopIfOwned(by: id)
        }
        if isOnHome {
            if let existingWebURL = webView.url, existingWebURL.absoluteString != "about:blank" {
                abandonedBackHistoryCount = webView.backForwardList.backList.count + 1
            }
            showReloadCover()
        }

        homeReturnURL = nil
        homeReturnTitle = nil
        wasFailurePageWhenReturnedHome = false
        hasCommittedCurrentPage = false
        needsReloadAfterTermination = false
        isSuspendingToBlank = false
        isAwaitingInitialPopupNavigation = false
        isClosingDownloadTab = false
        isExplicitUserLoad = isUserInitiated
        clearFailureState()
        url = targetURL
        navigationActionURL = targetURL
        lastAutoFullscreenCheckedURL = targetURL
        title = targetURL.host ?? targetURL.absoluteString
        snapshot = nil
        if ["http", "https"].contains(targetURL.scheme?.lowercased() ?? "") {
            syncAdBlockStateIfNeeded(forHost: targetURL.host)
        }
        syncBackForwardGestureState()
    }

    func prepareForwardNavigationFromHome() -> HomeForwardNavigationResult {
        guard isOnHome,
              let savedURL = homeReturnURL,
              savedURL.absoluteString != "about:blank" else {
            return .none
        }

        let savedTitle = homeReturnTitle
        let currentWebURLString = webView.url?.absoluteString ?? ""
        let canRestoreLiveWebView = !wasFailurePageWhenReturnedHome &&
            !isSuspendingToBlank &&
            hasCommittedCurrentPage &&
            !currentWebURLString.isEmpty &&
            currentWebURLString != "about:blank" &&
            webView.url == savedURL

        homeReturnURL = nil
        homeReturnTitle = nil
        wasFailurePageWhenReturnedHome = false
        clearFailureState()
        needsReloadAfterTermination = false
        isSuspendingToBlank = false
        url = savedURL
        lastAutoFullscreenCheckedURL = savedURL
        if let savedTitle = savedTitle, !savedTitle.isEmpty, savedTitle != "主页" {
            title = savedTitle
        } else {
            title = savedURL.host ?? savedURL.absoluteString
        }
        snapshot = nil
        syncBackForwardGestureState()

        if canRestoreLiveWebView {
            hideReloadCover()
            return .restoredImmediately(savedURL)
        } else {
            hasCommittedCurrentPage = false
            showReloadCover()
            return .needsLoad(savedURL)
        }
    }

    func destroy() {
        guard !isDestroyed else { return }
        isDestroyed = true
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        AudioPlaybackManager.shared.stopIfOwned(by: id)
        NotificationCenter.default.removeObserver(self)
        delegate = nil
        detachAndTeardownWebView(webView, sendBlankAndPauseMedia: true)
        externalFrameMedia.clear()
        snapshot = nil
    }

    func clearFailureState() {
        hideReloadCover()
        isDisplayingFailurePage = false
        needsReloadAfterTermination = false
        failedURL = nil
        failureError = nil
        failureOriginURL = nil
    }

    func restoreSession(url: URL?, title: String) {
        self.url = url
        self.title = title.isEmpty ? (url?.host ?? "新标签页") : title
        self.pendingRestoreURL = url
        self.needsReloadAfterTermination = false
        self.isDisplayingFailurePage = false
        self.failedURL = nil
        self.failureError = nil
        self.failureOriginURL = nil
        self.homeReturnURL = nil
        self.homeReturnTitle = nil
        self.wasFailurePageWhenReturnedHome = false
        self.hasCommittedCurrentPage = false
        self.abandonedBackHistoryCount = 0
        self.syncBackForwardGestureState()
    }

    func consumePendingRestoreURL() -> URL? {
        isSuspendingToBlank = false
        let restored = pendingRestoreURL
        pendingRestoreURL = nil
        if let restored = restored {
            activateIfDormant(forHost: restored.host)
        }
        return restored
    }

    func suspendForMemoryWarning() {
        suspendWebContent(clearSnapshot: true)
    }

    private func suspendWebContent(clearSnapshot: Bool) {
        guard !isDisplayingFailurePage else { return }
        guard let target = sessionURL() else { return }
        if clearSnapshot {
            snapshot = nil
        }
        url = target
        pendingRestoreURL = target
        isLoading = false
        needsReloadAfterTermination = false
        isSuspendingToBlank = true
        injectedRuntimeScriptIDs.removeAll()
        externalFrameMedia.clear()
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        hideReloadCover()
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    func sessionURL() -> URL? {
        if isDisplayingFailurePage {
            return failedURL ?? url
        }
        let candidate = pendingRestoreURL ?? url
        guard let target = candidate else { return nil }
        let str = target.absoluteString
        if str.isEmpty || str == "about:blank" || str.contains("settings/hatsv2") {
            return nil
        }
        return target
    }

    func handleURLChange(_ newURL: URL?, explicitTitle: String? = nil) {
        guard !isOnHome, !isSuspendingToBlank else { return }
        guard let newURL = newURL, !newURL.absoluteString.contains("about:blank") else { return }

        let scheme = newURL.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return }

        if let currentHost = webView.url?.host?.lowercased(),
           let newHost = newURL.host?.lowercased(),
           currentHost != newHost {
            return
        }

        if !isDisplayingFailurePage {
            var hasChanged = false
            if url != newURL {
                previousURL = url
                url = newURL
                hasChanged = true
                if let host = newURL.host {
                    DomainRelationStore.shared.recordPrimaryDomain(host)
                }
            }
            if let t = explicitTitle, !t.isEmpty, title != t {
                title = t
                hasChanged = true
            } else if let t = webView.title, !t.isEmpty, title != t {
                title = t
                hasChanged = true
            } else if title.isEmpty {
                title = newURL.host ?? "新标签页"
                hasChanged = true
            }
            if hasChanged {
                delegate?.tabDidUpdate(self)
            }
        }
    }

    func handleTitleChange(_ newTitle: String?) {
        guard !isOnHome, !isSuspendingToBlank else { return }
        guard let newTitle = newTitle, !newTitle.isEmpty else { return }
        if !isDisplayingFailurePage {
            if title != newTitle {
                title = newTitle
                delegate?.tabDidUpdate(self)
            }
        }
    }

    func updateSnapshot(completion: (() -> Void)? = nil) {
        guard webView.bounds.width > 0, webView.bounds.height > 0, !webView.isLoading else {
            completion?()
            return
        }

        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds

        webView.takeSnapshot(with: configuration) { [weak self] image, error in
            if error == nil, let image = image {
                self?.snapshot = image
            }
            completion?()
        }
    }
}
