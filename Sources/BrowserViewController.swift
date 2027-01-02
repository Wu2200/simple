import UIKit
import WebKit

final class BrowserViewController: UIViewController, UITextFieldDelegate, UITextViewDelegate, TabItemDelegate, UIGestureRecognizerDelegate, UIDocumentPickerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    var tabs: [TabItem] = []
    var activeTabIndex = 0
    var isFullscreen = false
    var progressObservation: NSKeyValueObservation?
    var isCompletingProgress = false

    var fullscreenMode: FullscreenMode {
        get {
            FullscreenMode(rawValue: UserDefaults.standard.integer(forKey: "browser_fullscreen_mode_v1")) ?? .full
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "browser_fullscreen_mode_v1")
        }
    }

    var editingShortcutIdForCustomIcon: String?
    var cachedAddBookmarkIcon: UIImage?

    var activeTab: TabItem {
        if tabs.indices.contains(activeTabIndex) {
            return tabs[activeTabIndex]
        }
        if let first = tabs.first {
            return first
        }
        let fallback = TabItem()
        fallback.delegate = self
        tabs.append(fallback)
        activeTabIndex = 0
        return fallback
    }

    let webContainer = UIView()
    let homeView = UIView()
    let homeScrollView = UIScrollView()
    let homeSearchContainer = UIView()
    let homeSearchField = AddressTextField()
    let shortcutsStack = UIStackView()

    let failureOverlayView = UIView()
    let failureIconView = UIImageView()
    let failureTitleLabel = UILabel()
    let failureReasonLabel = UILabel()
    let failureURLLabel = UILabel()
    let failureBackButton = TouchButton()
    let failureReloadButton = TouchButton()
    let failureContinueButton = TouchButton()

    let statusBarBackgroundView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    let editingDimmingView = UIView()
    let addressSuggestionsView = AddressSuggestionsView()

    let bottomPanel = UIView()
    let miniAudioBar = CustomMiniAudioBarView()
    let addressContainer = UIView()
    let addressContentView = UIView()
    let lockButton = TouchButton()
    let addressField = AddressTextField()
    let expandedAddressTextView = UITextView()
    let expandButton = TouchButton()
    let clearButton = TouchButton()
    let scanButton = TouchButton()
    let reloadButton = TouchButton()
    let progressView = UIProgressView(progressViewStyle: .default)

    let navigationStack = UIStackView()
    let backButton = TouchButton()
    let forwardButton = TouchButton()
    let pluginButton = TouchButton()
    let tabsButton = TouchButton()
    let moreButton = TouchButton()

    var bottomPanelBottomConstraint: NSLayoutConstraint?
    var addressContainerHeightConstraint: NSLayoutConstraint?
    var isAddressExpanded = false
    var isTransitioningAddressExpansion = false
    var isSubmittingExpandedAddress = false
    var miniAudioBarLeadingConstraint: NSLayoutConstraint?
    var miniAudioBarTopConstraint: NSLayoutConstraint?
    var miniAudioBarWidthConstraint: NSLayoutConstraint?
    var miniAudioBarDragStartOrigin: CGPoint = .zero
    var miniAudioBarCurrentOrigin: CGPoint = .zero
    var isDraggingMiniAudioBar = false
    var lastSentFloatingButtonBottomInset: Int = -1
    var webTopSafeConstraint: NSLayoutConstraint?
    var webTopFullscreenConstraint: NSLayoutConstraint?
    var webBottomPanelConstraint: NSLayoutConstraint?
    var webBottomFullscreenConstraint: NSLayoutConstraint?

    var fullscreenExitGesture: UILongPressGestureRecognizer?
    var keyboardDismissTapGesture: UITapGestureRecognizer?

    struct DownloadPromptRequest {
        let url: URL?
        let filename: String
        let onConfirm: ((Bool) -> Void)?
    }

    var queuedDownloadPrompts: [DownloadPromptRequest] = []
    var activeDownloadPromptRequest: DownloadPromptRequest?
    var activeDownloadPromptAlert: UIAlertController?
    var downloadPromptRetryScheduled = false

    var isShowingLongPressMenu = false
    weak var activeCalloutOverlay: UIView?
    weak var currentToastView: UIView?
    var currentToastAction: (() -> Void)?
    var activeVideoPlayerVC: CustomVideoPlayerViewController?

    var gentleToolbarIconColor: UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.86, alpha: 1.0) : UIColor(red: 0.28, green: 0.28, blue: 0.31, alpha: 1.0)
        }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    override var prefersStatusBarHidden: Bool {
        if activeVideoPlayerVC?.isPlayerFullscreen == true {
            return true
        }
        return isFullscreen && fullscreenMode == .full
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        if activeVideoPlayerVC?.isPlayerFullscreen == true {
            return true
        }
        return isFullscreen
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        if activeVideoPlayerVC?.isPlayerFullscreen == true {
            return .bottom
        }
        return []
    }

    override var shouldAutorotate: Bool {
        true
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        CustomPlayerOrientationManager.supportedOrientations
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureInterface()
        configureHomeView()
        configureKeyboardObservers()
        configureKeyboardDismissal()
        configureFullscreenExitGesture()
        configureAddressLongPressMenu()
        configureInstallerObserver()
        configureSessionObservers()
        configureDownloadObservers()
        configureFaviconObserver()
        restorePreviousSession()
        PerformanceDebugManager.shared.attach(to: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        EyeProtectionManager.shared.restoreState(in: view.window)
        PerformanceDebugManager.shared.attach(to: self)
        ensureBottomPanelPosition()
        if !tabs.isEmpty, tabs.indices.contains(activeTabIndex), homeView.alpha < 0.5 {
            reloadTerminatedTabIfNeeded(activeTab)
        }
        presentNextDownloadPromptIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        ensureBottomPanelPosition()
        updateMiniAudioBarLayout()
    }

    func updateMiniAudioBarLayout() {
        guard !isDraggingMiniAudioBar else { return }
        let boundsSize = view.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        let safe = view.safeAreaInsets
        let barHeight: CGFloat = 84
        let barWidth = round(min(max(260, boundsSize.width - safe.left - safe.right - 24), 400))
        miniAudioBarWidthConstraint?.constant = barWidth

        let minX = safe.left + 8
        let maxX = max(minX, boundsSize.width - safe.right - barWidth - 8)
        let minY = safe.top + 6
        let maxBottomRef = bottomPanel.frame.minY > 0 ? (bottomPanel.frame.minY - 8) : (boundsSize.height - safe.bottom - 8)
        let maxY = max(minY, min(boundsSize.height - safe.bottom - barHeight - 8, maxBottomRef - barHeight))

        let targetOrigin: CGPoint
        if let norm = CustomPlayerSettings.shared.miniAudioBarNormalizedPosition {
            let fullMaxY = max(minY, boundsSize.height - safe.bottom - barHeight - 8)
            let x = minX + (maxX - minX) * norm.x
            let y = minY + (fullMaxY - minY) * norm.y
            targetOrigin = CGPoint(
                x: round(min(max(x, minX), maxX)),
                y: round(min(max(y, minY), fullMaxY))
            )
        } else {
            let defaultX = round((boundsSize.width - barWidth) * 0.5)
            targetOrigin = CGPoint(
                x: min(max(defaultX, minX), maxX),
                y: round(maxY)
            )
        }
        miniAudioBarCurrentOrigin = targetOrigin
        miniAudioBarLeadingConstraint?.constant = targetOrigin.x
        miniAudioBarTopConstraint?.constant = targetOrigin.y
        syncFloatingPlayerButtonInset()
    }

    func syncFloatingPlayerButtonInset(force: Bool = false) {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex) else { return }
        let inset: Int
        if miniAudioBar.isHidden || miniAudioBar.alpha <= 0.01 {
            inset = 24
        } else {
            let barHeight = miniAudioBar.bounds.height > 0 ? miniAudioBar.bounds.height : 84
            let barTop = miniAudioBarCurrentOrigin.y > 0 ? miniAudioBarCurrentOrigin.y : miniAudioBar.frame.minY
            let webBottom = webContainer.frame.maxY
            if webBottom > 0 && barTop < webBottom {
                let barBottom = barTop + barHeight
                // Only lift the button when the mini bar is near the bottom area of the web view
                if barBottom >= webBottom - 160 {
                    inset = max(24, Int(round(webBottom - barTop + 6)))
                } else {
                    inset = 24
                }
            } else {
                inset = 24
            }
        }
        if !force && inset == lastSentFloatingButtonBottomInset { return }
        lastSentFloatingButtonBottomInset = inset
        let js = "(function(){if(typeof window.__simple_player_set_bottom_inset__==='function'){window.__simple_player_set_bottom_inset__(\(inset));}})();"
        activeTab.webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func handleMiniAudioBarDrag(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let boundsSize = view.bounds.size
        let safe = view.safeAreaInsets
        let barWidth = miniAudioBarWidthConstraint?.constant ?? miniAudioBar.bounds.width
        let barHeight: CGFloat = 84
        let minX = safe.left + 8
        let maxX = max(minX, boundsSize.width - safe.right - barWidth - 8)
        let minY = safe.top + 6
        let maxY = max(minY, boundsSize.height - safe.bottom - barHeight - 8)

        switch gesture.state {
        case .began:
            isDraggingMiniAudioBar = true
            miniAudioBarDragStartOrigin = miniAudioBar.frame.origin
            miniAudioBarCurrentOrigin = miniAudioBarDragStartOrigin
        case .changed:
            let nextX = miniAudioBarDragStartOrigin.x + translation.x
            let nextY = miniAudioBarDragStartOrigin.y + translation.y
            let clampedX = min(max(nextX, minX), maxX)
            let clampedY = min(max(nextY, minY), maxY)
            miniAudioBarCurrentOrigin = CGPoint(x: round(clampedX), y: round(clampedY))
            miniAudioBarLeadingConstraint?.constant = miniAudioBarCurrentOrigin.x
            miniAudioBarTopConstraint?.constant = miniAudioBarCurrentOrigin.y
            view.layoutIfNeeded()
        case .ended, .cancelled, .failed:
            isDraggingMiniAudioBar = false
            let normX = (maxX > minX) ? Double((miniAudioBarCurrentOrigin.x - minX) / (maxX - minX)) : 0.5
            let normY = (maxY > minY) ? Double((miniAudioBarCurrentOrigin.y - minY) / (maxY - minY)) : 1.0
            CustomPlayerSettings.shared.saveMiniAudioBarPosition(x: normX, y: normY)
            syncFloatingPlayerButtonInset()
        default:
            break
        }
    }

    func ensureBottomPanelPosition() {
        if !addressField.isFirstResponder &&
            !expandedAddressTextView.isFirstResponder &&
            !isTransitioningAddressExpansion &&
            (bottomPanelBottomConstraint?.constant ?? 0) != 0 {
            bottomPanelBottomConstraint?.constant = 0
            view.layoutIfNeeded()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let oldSize = view.bounds.size
        let deviceText = CustomPlayerOrientationManager.describe(deviceOrientation: UIDevice.current.orientation)
        let sceneText = CustomPlayerOrientationManager.describe(interfaceOrientation: CustomPlayerOrientationManager.currentInterfaceOrientation(for: self))
        PerformanceDebugManager.shared.recordEvent(
            category: "rotation",
            level: "info",
            message: "浏览器旋转 \(Int(oldSize.width))x\(Int(oldSize.height))->\(Int(size.width))x\(Int(size.height)) (scene=\(sceneText), device=\(deviceText), videoFS=\(activeVideoPlayerVC?.isPlayerFullscreen == true))"
        )
        dismissCalloutMenu()
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self = self else { return }
            self.view.layoutIfNeeded()
            self.updateMiniAudioBarLayout()
        }, completion: { [weak self] _ in
            guard let self = self else { return }
            if self.isAddressExpanded {
                self.updateExpandedAddressHeight(animated: false)
            }
            self.ensureBottomPanelPosition()
            self.updateMiniAudioBarLayout()
            self.setNeedsStatusBarAppearanceUpdate()
        })
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        PerformanceDebugManager.shared.recordMemoryWarning()
        for (idx, tab) in tabs.enumerated() {
            if idx != activeTabIndex {
                tab.snapshot = nil
            }
        }
    }

    deinit {
        persistCurrentSession()
        NotificationCenter.default.removeObserver(self)
        progressObservation?.invalidate()
    }

    func resetProgress() {
        isCompletingProgress = false
        progressView.layer.removeAllAnimations()
        progressView.alpha = 0
        progressView.setProgress(0, animated: false)
    }

    func completeProgress() {
        guard !isCompletingProgress else { return }
        isCompletingProgress = true
        progressView.setProgress(1.0, animated: true)
        UIView.animate(withDuration: 0.25, delay: 0.05, options: [.curveEaseOut, .allowUserInteraction], animations: { [weak self] in
            self?.progressView.alpha = 0
        }, completion: { [weak self] _ in
            self?.progressView.setProgress(0, animated: false)
            self?.isCompletingProgress = false
        })
    }

    func configureSessionObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionPersistenceNotification),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionPersistenceNotification),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionPersistenceNotification),
            name: UIApplication.willTerminateNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc func handleAppDidBecomeActive() {
        ensureBottomPanelPosition()
        if !tabs.isEmpty, tabs.indices.contains(activeTabIndex) {
            let currentTab = activeTab
            let isShowingWeb = homeView.alpha < 0.5 && !currentTab.isDisplayingFailurePage
            if isShowingWeb {
                reloadTerminatedTabIfNeeded(currentTab)
            }
        }
    }

    @objc func handleSessionPersistenceNotification() {
        persistCurrentSession()
    }

    func restorePreviousSession() {
        guard let session = BrowserSessionStore.shared.loadSession() else {
            createNewTab(loadURL: nil)
            return
        }

        let restoredTabs = session.tabs.map { item -> TabItem in
            let restoredURL = item.urlString.flatMap(URL.init(string:))
            let tab = TabItem(initialHost: restoredURL?.host, isDormant: true)
            tab.delegate = self
            tab.restoreSession(
                url: restoredURL,
                title: item.title
            )
            return tab
        }

        guard !restoredTabs.isEmpty else {
            createNewTab(loadURL: nil)
            return
        }

        tabs = restoredTabs
        activeTabIndex = min(max(0, session.activeIndex), tabs.count - 1)
        switchTab(to: activeTabIndex)
    }

    func persistCurrentSession() {
        guard !tabs.isEmpty else {
            BrowserSessionStore.shared.clearSession()
            return
        }

        let items = tabs.map { tab in
            BrowserTabSessionItem(
                urlString: tab.sessionURL()?.absoluteString,
                title: tab.title
            )
        }

        BrowserSessionStore.shared.saveSession(
            tabs: items,
            activeIndex: activeTabIndex
        )
    }

    func safePresentAlert(_ alert: UIViewController, animated: Bool = true, completion: (() -> Void)? = nil) {
        guard view.window != nil else { return }
        var topController: UIViewController = self
        while let presented = topController.presentedViewController, !presented.isBeingDismissed {
            topController = presented
        }
        if topController.isBeingPresented {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.safePresentAlert(alert, animated: animated, completion: completion)
            }
            return
        }
        if topController is UIAlertController {
            return
        }
        topController.present(alert, animated: animated, completion: completion)
    }

    func formattedAddress(for url: URL?) -> String {
        guard let url = url else { return "" }
        let raw = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        if raw.isEmpty || raw == "about:blank" { return "" }
        return raw
    }

    func configureKeyboardObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )
    }

    func configureKeyboardDismissal() {
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tapGesture.cancelsTouchesInView = false
        tapGesture.delaysTouchesEnded = false
        tapGesture.delegate = self
        view.addGestureRecognizer(tapGesture)
        keyboardDismissTapGesture = tapGesture
    }

    func configureFullscreenExitGesture() {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleFullscreenExitGesture(_:)))
        gesture.minimumPressDuration = 1.3
        gesture.numberOfTouchesRequired = 2
        gesture.cancelsTouchesInView = false
        gesture.delaysTouchesBegan = false
        gesture.delaysTouchesEnded = false
        gesture.delegate = self
        gesture.isEnabled = false
        view.addGestureRecognizer(gesture)
        fullscreenExitGesture = gesture
    }
}
