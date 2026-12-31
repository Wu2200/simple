import UIKit
import WebKit

final class TabItem: NSObject {
    let id = UUID()
    let webView: WKWebView
    private let reloadCoverView = UIView()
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
    private var homeReturnURL: URL?
    private var homeReturnTitle: String?
    private var wasFailurePageWhenReturnedHome = false
    var hasCommittedCurrentPage = false
    private var abandonedBackHistoryCount = 0
    private var isDestroyed = false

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

    init(configuration passedConfig: WKWebViewConfiguration? = nil, initialHost: String? = nil, isPopup: Bool = false) {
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
        let initialAdBlockActive = AdBlockManager.shared.configureContentRuleLists(
            on: userContentController,
            targetHost: initialHost
        )

        let safeWebView = SafeDropWebView(frame: .zero, configuration: configuration)
        webView = safeWebView
        super.init()

        isAwaitingInitialPopupNavigation = isPopup
        lastAppliedAdBlockActive = initialAdBlockActive

        safeWebView.onDropNotice = { [weak self] message in
            self?.delegate?.tabRequestShowToast(message)
        }

        webView.customUserAgent = UserAgentStore.shared.getSelectedUA()

        userContentController.add(WeakScriptMessageHandler(target: self), name: "GM")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "DownloadBridge")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "ContextMenuBridge")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "HistoryBridge")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "ResourceBridge")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "DebugBridge")
        userContentController.add(WeakScriptMessageHandler(target: self), name: "PlayerBridge")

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

        AdBlockManager.shared.registerAttachedWebView(webView)
        rebuildUserContentScripts(forHost: initialHost, force: true)

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.keyboardDismissMode = .onDrag
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.isOpaque = true

        reloadCoverView.translatesAutoresizingMaskIntoConstraints = false
        reloadCoverView.backgroundColor = .systemBackground
        reloadCoverView.isHidden = true
        webView.addSubview(reloadCoverView)
        NSLayoutConstraint.activate([
            reloadCoverView.topAnchor.constraint(equalTo: webView.topAnchor),
            reloadCoverView.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            reloadCoverView.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            reloadCoverView.bottomAnchor.constraint(equalTo: webView.bottomAnchor)
        ])

        webView.scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleScrollViewPan(_:)))

        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.handleURLChange(wv.url)
            }
        }

        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.handleTitleChange(wv.title)
            }
        }

        canGoBackObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.syncBackForwardGestureState()
                self.delegate?.tabDidUpdate(self)
            }
        }

        canGoForwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.delegate?.tabDidUpdate(self)
            }
        }
    }

    deinit {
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
        let cleanupOnMain = {
            cover.layer.removeAllAnimations()
            cover.alpha = 0
            cover.isHidden = true
            cover.removeFromSuperview()
            AdBlockManager.shared.detach(from: wv)
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.stopLoading()
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "GM")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "DownloadBridge")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "ContextMenuBridge")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "HistoryBridge")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "ResourceBridge")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "DebugBridge")
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "PlayerBridge")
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
        }) { [weak self] _ in
            self?.reloadCoverView.isHidden = true
        }
    }

    func stopLoading() {
        hideReloadCover()
        webView.stopLoading()
    }

    @objc private func handleMemoryWarningNotification() {
        guard webView.window == nil else { return }
        suspendForMemoryWarning()
    }

    func reloadFromTop() {
        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = true
        isSuspendingToBlank = false
        needsReloadAfterTermination = false
        userScrolledDuringLoading = false
        lastAutoFullscreenCheckedURL = nil
        hasCommittedCurrentPage = false
        injectedRuntimeScriptIDs.removeAll()
        webView.scrollView.setContentOffset(.zero, animated: false)
        showReloadCover()
        if let currentURL = url ?? webView.url {
            webView.load(URLRequest(url: currentURL))
        } else {
            webView.reload()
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

        webView.stopLoading()
        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        AudioPlaybackManager.shared.stopIfOwned(by: id)
        CustomVideoPlayerLifecycle.stopIfOwned(by: id)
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
        if url != targetURL {
            AudioPlaybackManager.shared.clearSessionHistory(for: id)
            AudioPlaybackManager.shared.stopIfOwned(by: id)
            CustomVideoPlayerLifecycle.stopIfOwned(by: id)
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
        AudioPlaybackManager.shared.clearSessionHistory(for: id)
        AudioPlaybackManager.shared.stopIfOwned(by: id)
        CustomVideoPlayerLifecycle.stopIfOwned(by: id)
        reloadCoverView.layer.removeAllAnimations()
        reloadCoverView.alpha = 0
        reloadCoverView.isHidden = true
        reloadCoverView.removeFromSuperview()
        NotificationCenter.default.removeObserver(self)
        AdBlockManager.shared.detach(from: webView)
        delegate = nil
        urlObservation?.invalidate()
        urlObservation = nil
        titleObservation?.invalidate()
        titleObservation = nil
        canGoBackObservation?.invalidate()
        canGoBackObservation = nil
        canGoForwardObservation?.invalidate()
        canGoForwardObservation = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.evaluateJavaScript("""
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
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "GM")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "DownloadBridge")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ContextMenuBridge")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "HistoryBridge")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "ResourceBridge")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "DebugBridge")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "PlayerBridge")
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        externalFrameMedia.clear()
        webView.removeFromSuperview()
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
        let url = pendingRestoreURL
        pendingRestoreURL = nil
        return url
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
