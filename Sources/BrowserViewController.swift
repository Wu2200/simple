import UIKit
import WebKit

enum FullscreenMode: Int {
    case full = 0
    case statusBarOnly = 1
}

struct BrowserTabSessionItem: Codable {
    var urlString: String?
    var title: String
}

struct BrowserSession: Codable {
    var tabs: [BrowserTabSessionItem]
    var activeIndex: Int
}

final class BrowserSessionStore {
    static let shared = BrowserSessionStore()

    private let legacyKey = "browser_tab_session_v1"
    private let maximumTabCount = 30
    private let sessionFileURL: URL
    private var lastSavedSessionData: Data?

    private init() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        sessionFileURL = dir.appendingPathComponent("browser_session_v2.json")
    }

    func loadSession() -> BrowserSession? {
        if let data = try? Data(contentsOf: sessionFileURL),
           let session = try? JSONDecoder().decode(BrowserSession.self, from: data),
           !session.tabs.isEmpty {
            lastSavedSessionData = data
            return session
        }

        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let session = try? JSONDecoder().decode(BrowserSession.self, from: data),
           !session.tabs.isEmpty {
            saveSession(tabs: session.tabs, activeIndex: session.activeIndex)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return session
        }

        return nil
    }

    func saveSession(tabs: [BrowserTabSessionItem], activeIndex: Int) {
        let limitedTabs = Array(tabs.prefix(maximumTabCount))
        guard !limitedTabs.isEmpty else {
            clearSession()
            return
        }

        let safeIndex = min(max(0, activeIndex), limitedTabs.count - 1)
        let session = BrowserSession(tabs: limitedTabs, activeIndex: safeIndex)

        guard let data = try? JSONEncoder().encode(session) else {
            return
        }

        if data == lastSavedSessionData {
            return
        }
        lastSavedSessionData = data
        try? data.write(to: sessionFileURL, options: .atomic)
    }

    func clearSession() {
        lastSavedSessionData = nil
        try? FileManager.default.removeItem(at: sessionFileURL)
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }
}

final class BrowserViewController: UIViewController, UITextFieldDelegate, TabItemDelegate, UIGestureRecognizerDelegate, UIDocumentPickerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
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

    let bottomPanel = UIView()
    let addressContainer = UIView()
    let addressContentView = UIView()
    let lockButton = TouchButton()
    let addressField = AddressTextField()
    let expandButton = TouchButton()
    let clearButton = TouchButton()
    let reloadButton = TouchButton()
    let progressView = UIProgressView(progressViewStyle: .default)

    let navigationStack = UIStackView()
    let backButton = TouchButton()
    let forwardButton = TouchButton()
    let pluginButton = TouchButton()
    let tabsButton = TouchButton()
    let moreButton = TouchButton()

    var bottomPanelBottomConstraint: NSLayoutConstraint?
    var webTopSafeConstraint: NSLayoutConstraint?
    var webTopFullscreenConstraint: NSLayoutConstraint?
    var webBottomPanelConstraint: NSLayoutConstraint?
    var webBottomFullscreenConstraint: NSLayoutConstraint?

    var fullscreenExitGesture: UILongPressGestureRecognizer?
    var keyboardDismissTapGesture: UITapGestureRecognizer?

    private struct DownloadPromptRequest {
        let url: URL?
        let filename: String
        let onConfirm: ((Bool) -> Void)?
    }

    private var queuedDownloadPrompts: [DownloadPromptRequest] = []
    private var activeDownloadPromptRequest: DownloadPromptRequest?
    private var activeDownloadPromptAlert: UIAlertController?
    private var downloadPromptRetryScheduled = false

    var isShowingLongPressMenu = false
    weak var activeCalloutOverlay: UIView?
    weak var currentToastView: UIView?

    var gentleToolbarIconColor: UIColor {
        UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.86, alpha: 1.0) : UIColor(red: 0.28, green: 0.28, blue: 0.31, alpha: 1.0)
        }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    override var prefersStatusBarHidden: Bool {
        isFullscreen && fullscreenMode == .full
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        isFullscreen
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
    }

    func ensureBottomPanelPosition() {
        if !addressField.isFirstResponder && (bottomPanelBottomConstraint?.constant ?? 0) != 0 {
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
        dismissCalloutMenu()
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
        UIView.animate(withDuration: 0.25, delay: 0.05, options: [.curveEaseOut, .allowUserInteraction], animations: {
            self.progressView.alpha = 0
        }, completion: { [weak self] _ in
            self?.progressView.setProgress(0, animated: false)
            self?.isCompletingProgress = false
        })
    }

    func configureInstallerObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInstallUserScriptNotification(_:)),
            name: NSNotification.Name("InstallUserScriptNotification"),
            object: nil
        )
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
            let tab = TabItem()
            tab.delegate = self
            tab.restoreSession(
                url: item.urlString.flatMap(URL.init(string:)),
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

    func configureDownloadObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptDownloadNotification(_:)),
            name: NSNotification.Name("PromptDownloadNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptBlobExportNotification(_:)),
            name: NSNotification.Name("PromptBlobExportNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadStartedNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadFinishedNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadFailedNotification"),
            object: nil
        )
    }

    func showDownloadManager() {
        if addressField.isFirstResponder {
            addressField.resignFirstResponder()
        }
        let vc = DownloadManagerViewController()
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
    }

    @objc func handlePromptDownloadNotification(_ notification: Notification) {
        let url = notification.object as? URL
        let rawFilename = (notification.userInfo?["filename"] as? String) ?? url?.lastPathComponent ?? "文件"
        let request = DownloadPromptRequest(
            url: url,
            filename: rawFilename.isEmpty ? "文件" : rawFilename,
            onConfirm: notification.userInfo?["onConfirm"] as? ((Bool) -> Void)
        )

        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                request.onConfirm?(false)
                return
            }
            self.queuedDownloadPrompts.append(request)
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    private func presentNextDownloadPromptIfNeeded() {
        guard activeDownloadPromptRequest == nil, !queuedDownloadPrompts.isEmpty else { return }
        guard view.window != nil else { return }
        guard !isBeingPresented,
              !isBeingDismissed,
              transitionCoordinator == nil,
              presentedViewController == nil,
              activeDownloadPromptAlert == nil else {
            scheduleDownloadPromptRetry()
            return
        }

        let request = queuedDownloadPrompts.removeFirst()
        activeDownloadPromptRequest = request
        let alert = UIAlertController(
            title: "下载文件",
            message: "\(request.filename)\n\n来源: \(request.url?.host ?? request.url?.absoluteString ?? "未知来源")",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "下载文件", style: .default) { [weak self] _ in
            self?.finishDownloadPrompt(shouldDownload: true)
        })
        alert.addAction(UIAlertAction(title: "复制下载链接", style: .default) { [weak self] _ in
            if let url = request.url {
                UIPasteboard.general.string = url.absoluteString
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            self?.finishDownloadPrompt(shouldDownload: false)
            if request.url != nil {
                self?.showToastNotice("复制成功")
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.finishDownloadPrompt(shouldDownload: false)
        })

        activeDownloadPromptAlert = alert
        present(alert, animated: true)
    }

    private func scheduleDownloadPromptRetry() {
        guard !downloadPromptRetryScheduled else { return }
        downloadPromptRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.downloadPromptRetryScheduled = false
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    private func finishDownloadPrompt(shouldDownload: Bool) {
        guard let request = activeDownloadPromptRequest else { return }
        activeDownloadPromptRequest = nil

        if let onConfirm = request.onConfirm {
            onConfirm(shouldDownload)
        } else if shouldDownload, let url = request.url {
            DownloadCoordinator.shared.startDownload(url: url, filename: request.filename)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.activeDownloadPromptAlert = nil
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    @objc func handlePromptBlobExportNotification(_ notification: Notification) {
        guard let fileURL = notification.object as? URL else { return }
        let filename = (notification.userInfo?["filename"] as? String) ?? fileURL.lastPathComponent
        let fileSize = (notification.userInfo?["fileSize"] as? Int) ?? 0
        let sizeString = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)

        let alert = UIAlertController(
            title: "网页文件已准备就绪",
            message: "\(filename) (\(sizeString))\n\n该文件已在网页中生成完毕，您可以直接导出或保存至下载管理。",
            preferredStyle: .alert
        )

        alert.addAction(UIAlertAction(title: "分享", style: .default) { [weak self] _ in
            guard let self = self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self else { return }
                var topController: UIViewController = self
                while let presented = topController.presentedViewController, !presented.isBeingDismissed {
                    topController = presented
                }
                let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
                if let popover = activity.popoverPresentationController {
                    popover.sourceView = topController.view
                    popover.sourceRect = CGRect(x: topController.view.bounds.midX, y: topController.view.bounds.midY, width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
                topController.present(activity, animated: true)
            }
        })

        alert.addAction(UIAlertAction(title: "存入下载管理", style: .default) { [weak self] _ in
            self?.showToastNotice("已存入下载管理: \(filename)")
        })

        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            try? FileManager.default.removeItem(at: fileURL)
        })

        safePresentAlert(alert)
    }

    @objc func handleDownloadNotification(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if notification.name == NSNotification.Name("DownloadStartedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showToastNotice("已开始下载: \(filename)")
            } else if notification.name == NSNotification.Name("DownloadFinishedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showToastNotice("下载完成: \(filename)")
            } else if notification.name == NSNotification.Name("DownloadFailedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showToastNotice("下载失败: \(filename)")
            }
        }
    }

    @objc func handleInstallUserScriptNotification(_ notification: Notification) {
        guard let scriptURL = notification.object as? URL else { return }

        let task = URLSession.shared.dataTask(with: scriptURL) { [weak self] data, response, error in
            guard let data = data, let code = String(data: data, encoding: .utf8), !code.isEmpty else {
                DispatchQueue.main.async {
                    self?.showToastNotice("下载或解析油猴脚本失败")
                }
                return
            }
            let metadata = UserScriptStore.shared.parseMetadata(from: code)

            DispatchQueue.main.async {
                guard let self = self else { return }
                var scripts = UserScriptStore.shared.loadScripts()
                let existingIndex = UserScriptStore.shared.findExistingScriptIndex(in: scripts, matching: metadata, sourceURL: scriptURL)

                let isUpdate = (existingIndex != nil)
                let alertTitle = isUpdate ? "更新油猴脚本" : "安装油猴脚本"
                let actionTitle = isUpdate ? "覆盖更新" : "安装"

                var messageParts: [String] = []
                messageParts.append("脚本名称: \(metadata.name)")
                if let newVer = metadata.version, !newVer.isEmpty {
                    if let idx = existingIndex, let oldVer = scripts[idx].version, !oldVer.isEmpty {
                        if oldVer == newVer {
                            messageParts.append("版本: \(newVer)")
                        } else {
                            messageParts.append("版本: \(oldVer) ➔ \(newVer)")
                        }
                    } else {
                        messageParts.append("版本: \(newVer)")
                    }
                }
                messageParts.append("匹配规则: \(metadata.match)")
                messageParts.append("运行时机: \(metadata.runAt)")

                if isUpdate {
                    messageParts.append("\n检测到已安装此脚本，是否覆盖更新？")
                } else {
                    messageParts.append("\n是否确定安装此油猴脚本？")
                }

                let alert = UIAlertController(
                    title: alertTitle,
                    message: messageParts.joined(separator: "\n"),
                    preferredStyle: .alert
                )

                alert.addAction(UIAlertAction(title: actionTitle, style: .default) { [weak self] _ in
                    guard let self = self else { return }
                    if let idx = existingIndex, scripts.indices.contains(idx) {
                        var existing = scripts[idx]
                        if existing.excludedHosts == nil {
                            existing.excludedHosts = UserScriptStore.shared.legacyMenuExcludedHosts(for: existing)
                        }
                        existing.name = metadata.name
                        existing.matchPattern = metadata.match
                        existing.code = code
                        existing.runAt = metadata.runAt
                        existing.version = metadata.version ?? existing.version
                        existing.namespace = metadata.namespace ?? existing.namespace
                        existing.updateURL = metadata.updateURL ?? scriptURL.absoluteString
                        existing.downloadURL = metadata.downloadURL ?? scriptURL.absoluteString
                        scripts[idx] = existing
                        UserScriptStore.shared.saveScripts(scripts)
                        self.activeTab.reloadUserScripts()
                        self.showToastNotice("油猴脚本「\(metadata.name)」已更新")
                    } else {
                        let newScript = UserScript(
                            id: UUID().uuidString,
                            name: metadata.name,
                            matchPattern: metadata.match,
                            code: code,
                            isEnabled: true,
                            runAt: metadata.runAt,
                            version: metadata.version,
                            namespace: metadata.namespace,
                            updateURL: metadata.updateURL ?? scriptURL.absoluteString,
                            downloadURL: metadata.downloadURL ?? scriptURL.absoluteString
                        )
                        scripts.append(newScript)
                        UserScriptStore.shared.saveScripts(scripts)
                        self.activeTab.reloadUserScripts()
                        self.showToastNotice("油猴脚本「\(metadata.name)」已安装")
                    }
                })
                alert.addAction(UIAlertAction(title: "取消", style: .cancel))

                self.safePresentAlert(alert)
            }
        }
        task.resume()
    }

    func makeSpacedThreeLinesIcon() -> UIImage {
        let size = CGSize(width: 20, height: 18)
        let renderer = UIGraphicsImageRenderer(size: size)
        let strokeColor = gentleToolbarIconColor.resolvedColor(with: traitCollection)
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.setLineWidth(1.8)
            cg.setLineCap(.round)
            cg.setStrokeColor(strokeColor.cgColor)

            let yOffsets: [CGFloat] = [2.0, 9.0, 16.0]
            for y in yOffsets {
                cg.move(to: CGPoint(x: 1.5, y: y))
                cg.addLine(to: CGPoint(x: 18.5, y: y))
            }
            cg.strokePath()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    func configureFailureView() {
        failureOverlayView.translatesAutoresizingMaskIntoConstraints = false
        failureOverlayView.backgroundColor = .systemBackground
        failureOverlayView.isHidden = true

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.05
        card.layer.shadowRadius = 16
        card.layer.shadowOffset = CGSize(width: 0, height: 4)

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.backgroundColor = UIColor.systemRed.withAlphaComponent(0.12)
        iconContainer.layer.cornerRadius = 26
        iconContainer.layer.cornerCurve = .continuous

        failureIconView.translatesAutoresizingMaskIntoConstraints = false
        failureIconView.image = UIImage(
            systemName: "wifi.exclamationmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
        )
        failureIconView.tintColor = .systemRed
        failureIconView.contentMode = .scaleAspectFit
        iconContainer.addSubview(failureIconView)

        failureTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        failureTitleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        failureTitleLabel.textColor = .label
        failureTitleLabel.textAlignment = .center
        failureTitleLabel.text = "无法打开网页"

        failureReasonLabel.translatesAutoresizingMaskIntoConstraints = false
        failureReasonLabel.font = .systemFont(ofSize: 13, weight: .regular)
        failureReasonLabel.textColor = .secondaryLabel
        failureReasonLabel.textAlignment = .center
        failureReasonLabel.numberOfLines = 0
        failureReasonLabel.text = "请检查网络连接或网址输入后重试。"

        failureURLLabel.translatesAutoresizingMaskIntoConstraints = false
        failureURLLabel.font = .systemFont(ofSize: 11, weight: .regular)
        failureURLLabel.textColor = .tertiaryLabel
        failureURLLabel.textAlignment = .center
        failureURLLabel.numberOfLines = 2

        failureBackButton.translatesAutoresizingMaskIntoConstraints = false
        var backConfig = UIButton.Configuration.gray()
        backConfig.title = "返回"
        backConfig.cornerStyle = .capsule
        backConfig.baseForegroundColor = .label
        backConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureBackButton.configuration = backConfig
        failureBackButton.addTarget(self, action: #selector(goBack), for: .touchUpInside)

        failureReloadButton.translatesAutoresizingMaskIntoConstraints = false
        var reloadConfig = UIButton.Configuration.filled()
        reloadConfig.title = "重新加载"
        reloadConfig.cornerStyle = .capsule
        reloadConfig.baseBackgroundColor = .systemBlue
        reloadConfig.baseForegroundColor = .white
        reloadConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureReloadButton.configuration = reloadConfig
        failureReloadButton.addTarget(self, action: #selector(handleFailureReload), for: .touchUpInside)

        failureContinueButton.translatesAutoresizingMaskIntoConstraints = false
        var continueConfig = UIButton.Configuration.tinted()
        continueConfig.title = "继续访问"
        continueConfig.cornerStyle = .capsule
        continueConfig.baseBackgroundColor = .systemRed
        continueConfig.baseForegroundColor = .systemRed
        continueConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureContinueButton.configuration = continueConfig
        failureContinueButton.addTarget(self, action: #selector(handleFailureContinue), for: .touchUpInside)
        failureContinueButton.isHidden = true

        let failureButtons = UIStackView(arrangedSubviews: [failureBackButton, failureReloadButton, failureContinueButton])
        failureButtons.translatesAutoresizingMaskIntoConstraints = false
        failureButtons.axis = .horizontal
        failureButtons.spacing = 10
        failureButtons.distribution = .fillEqually

        let failureStack = UIStackView(arrangedSubviews: [
            iconContainer,
            failureTitleLabel,
            failureReasonLabel,
            failureURLLabel,
            failureButtons
        ])
        failureStack.translatesAutoresizingMaskIntoConstraints = false
        failureStack.axis = .vertical
        failureStack.alignment = .fill
        failureStack.spacing = 10
        failureStack.setCustomSpacing(18, after: failureURLLabel)

        card.addSubview(failureStack)
        failureOverlayView.addSubview(card)

        NSLayoutConstraint.activate([
            iconContainer.widthAnchor.constraint(equalToConstant: 52),
            iconContainer.heightAnchor.constraint(equalToConstant: 52),

            failureIconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            failureIconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            failureIconView.widthAnchor.constraint(equalToConstant: 26),
            failureIconView.heightAnchor.constraint(equalToConstant: 26),

            failureButtons.heightAnchor.constraint(equalToConstant: 40),

            failureStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            failureStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            failureStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            failureStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),

            card.leadingAnchor.constraint(equalTo: failureOverlayView.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(equalTo: failureOverlayView.trailingAnchor, constant: -24),
            card.centerYAnchor.constraint(equalTo: failureOverlayView.centerYAnchor, constant: -30)
        ])
    }

    func formattedAddress(for url: URL?) -> String {
        guard let url = url else { return "" }
        let raw = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        if raw.isEmpty || raw == "about:blank" { return "" }
        return raw
    }

    func configureInterface() {
        let pageBackground = UIColor.systemBackground

        view.backgroundColor = pageBackground

        webContainer.translatesAutoresizingMaskIntoConstraints = false
        webContainer.backgroundColor = pageBackground

        homeView.translatesAutoresizingMaskIntoConstraints = false
        homeView.backgroundColor = pageBackground

        configureFailureView()

        statusBarBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        statusBarBackgroundView.alpha = 0
        statusBarBackgroundView.isUserInteractionEnabled = false

        editingDimmingView.translatesAutoresizingMaskIntoConstraints = false
        editingDimmingView.backgroundColor = UIColor.black.withAlphaComponent(0.2)
        editingDimmingView.alpha = 0
        editingDimmingView.isHidden = true

        let dimmingTap = UITapGestureRecognizer(
            target: self,
            action: #selector(dismissKeyboard)
        )
        editingDimmingView.addGestureRecognizer(dimmingTap)

        bottomPanel.translatesAutoresizingMaskIntoConstraints = false
        bottomPanel.backgroundColor = .clear
        bottomPanel.clipsToBounds = false

        let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        blurView.translatesAutoresizingMaskIntoConstraints = false
        bottomPanel.addSubview(blurView)

        addressContainer.translatesAutoresizingMaskIntoConstraints = false
        addressContainer.backgroundColor = .clear
        addressContainer.layer.shadowColor = UIColor.black.cgColor
        addressContainer.layer.shadowOpacity = 0.04
        addressContainer.layer.shadowRadius = 8
        addressContainer.layer.shadowOffset = CGSize(width: 0, height: 2)
        addressContainer.clipsToBounds = false

        addressContentView.translatesAutoresizingMaskIntoConstraints = false
        addressContentView.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.22, alpha: 1.0) : UIColor.white
        }
        addressContentView.layer.cornerRadius = 22
        addressContentView.layer.cornerCurve = .continuous
        addressContentView.clipsToBounds = true

        lockButton.translatesAutoresizingMaskIntoConstraints = false
        lockButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        lockButton.setImage(
            UIImage(
                systemName: "lock.fill",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 12,
                    weight: .medium
                )
            ),
            for: .normal
        )
        lockButton.hitTestInsets = UIEdgeInsets(top: -10, left: -10, bottom: -10, right: -10)
        lockButton.addTarget(
            self,
            action: #selector(showSiteDomainSettings),
            for: .touchUpInside
        )

        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.delegate = self
        addressField.placeholder = "搜索或输入网址"
        addressField.font = .systemFont(ofSize: 14.5, weight: .regular)
        addressField.textColor = .label
        addressField.textAlignment = .left
        addressField.keyboardType = .webSearch
        addressField.returnKeyType = .go
        addressField.autocapitalizationType = .none
        addressField.autocorrectionType = .no
        addressField.clearButtonMode = .never
        addressField.textContentType = .URL
        addressField.addTarget(
            self,
            action: #selector(addressFieldDidChange),
            for: .editingChanged
        )

        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        expandButton.setImage(
            UIImage(
                systemName: "arrow.up.left.and.arrow.down.right",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 11.5,
                    weight: .medium
                )
            ),
            for: .normal
        )
        expandButton.hitTestInsets = UIEdgeInsets(top: -8, left: -4, bottom: -8, right: -4)
        expandButton.addTarget(
            self,
            action: #selector(handleExpandAddress),
            for: .touchUpInside
        )

        reloadButton.translatesAutoresizingMaskIntoConstraints = false
        reloadButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        reloadButton.setImage(
            UIImage(
                systemName: "arrow.clockwise",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 13.5,
                    weight: .medium
                )
            ),
            for: .normal
        )
        reloadButton.hitTestInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)
        reloadButton.addTarget(
            self,
            action: #selector(handleAddressReload),
            for: .touchUpInside
        )

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        clearButton.setImage(
            UIImage(
                systemName: "xmark.circle.fill",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 15,
                    weight: .medium
                )
            ),
            for: .normal
        )
        clearButton.hitTestInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)
        clearButton.alpha = 0
        clearButton.isHidden = true
        clearButton.addTarget(
            self,
            action: #selector(clearAddressInput),
            for: .touchUpInside
        )

        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.progressTintColor = .systemBlue
        progressView.trackTintColor = .clear
        progressView.progress = 0
        progressView.alpha = 0
        progressView.clipsToBounds = true

        navigationStack.translatesAutoresizingMaskIntoConstraints = false
        navigationStack.axis = .horizontal
        navigationStack.alignment = .fill
        navigationStack.distribution = .fillEqually
        navigationStack.spacing = 2

        configureToolbarButton(
            backButton,
            imageName: "chevron.backward",
            action: #selector(goBack)
        )
        configureToolbarButton(
            forwardButton,
            imageName: "chevron.forward",
            action: #selector(goForward)
        )
        configureToolbarButton(
            moreButton,
            imageName: "line.3.horizontal",
            action: #selector(showMoreMenu)
        )
        configureToolbarButton(
            tabsButton,
            imageName: "square.on.square",
            pointSize: 16.2,
            action: #selector(showTabsManager)
        )
        configureToolbarButton(
            pluginButton,
            imageName: "puzzlepiece.extension",
            pointSize: 16.2,
            action: #selector(showPluginPanel)
        )

        let longPressMore = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleMoreButtonLongPress(_:))
        )
        longPressMore.minimumPressDuration = 0.45
        moreButton.addGestureRecognizer(longPressMore)

        navigationStack.addArrangedSubview(backButton)
        navigationStack.addArrangedSubview(forwardButton)
        navigationStack.addArrangedSubview(moreButton)
        navigationStack.addArrangedSubview(tabsButton)
        navigationStack.addArrangedSubview(pluginButton)

        addressContainer.addSubview(addressContentView)
        addressContentView.addSubview(lockButton)
        addressContentView.addSubview(addressField)
        addressContentView.addSubview(expandButton)
        addressContentView.addSubview(reloadButton)
        addressContentView.addSubview(clearButton)
        addressContentView.addSubview(progressView)

        bottomPanel.addSubview(addressContainer)
        bottomPanel.addSubview(navigationStack)

        view.addSubview(webContainer)
        view.addSubview(homeView)
        view.addSubview(failureOverlayView)
        view.addSubview(statusBarBackgroundView)
        view.addSubview(editingDimmingView)
        view.addSubview(bottomPanel)

        bottomPanelBottomConstraint = bottomPanel.bottomAnchor.constraint(
            equalTo: view.bottomAnchor
        )

        webTopSafeConstraint = webContainer.topAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor
        )
        webTopFullscreenConstraint = webContainer.topAnchor.constraint(
            equalTo: view.topAnchor
        )
        webBottomPanelConstraint = webContainer.bottomAnchor.constraint(
            equalTo: bottomPanel.topAnchor
        )
        webBottomFullscreenConstraint = webContainer.bottomAnchor.constraint(
            equalTo: view.bottomAnchor
        )

        webTopSafeConstraint?.isActive = true
        webBottomPanelConstraint?.isActive = true

        NSLayoutConstraint.activate([
            webContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            homeView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            homeView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            homeView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            homeView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),

            failureOverlayView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            failureOverlayView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            failureOverlayView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            failureOverlayView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),

            statusBarBackgroundView.topAnchor.constraint(equalTo: view.topAnchor),
            statusBarBackgroundView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBarBackgroundView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBarBackgroundView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),

            editingDimmingView.topAnchor.constraint(equalTo: view.topAnchor),
            editingDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            editingDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            editingDimmingView.bottomAnchor.constraint(equalTo: bottomPanel.topAnchor),

            bottomPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomPanelBottomConstraint!,

            blurView.topAnchor.constraint(equalTo: bottomPanel.topAnchor),
            blurView.leadingAnchor.constraint(equalTo: bottomPanel.leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: bottomPanel.trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomPanel.bottomAnchor),

            addressContainer.topAnchor.constraint(
                equalTo: bottomPanel.topAnchor,
                constant: 8
            ),
            addressContainer.leadingAnchor.constraint(
                equalTo: bottomPanel.leadingAnchor,
                constant: 14
            ),
            addressContainer.trailingAnchor.constraint(
                equalTo: bottomPanel.trailingAnchor,
                constant: -14
            ),
            addressContainer.heightAnchor.constraint(equalToConstant: 44),

            addressContentView.topAnchor.constraint(
                equalTo: addressContainer.topAnchor
            ),
            addressContentView.leadingAnchor.constraint(
                equalTo: addressContainer.leadingAnchor
            ),
            addressContentView.trailingAnchor.constraint(
                equalTo: addressContainer.trailingAnchor
            ),
            addressContentView.bottomAnchor.constraint(
                equalTo: addressContainer.bottomAnchor
            ),

            lockButton.leadingAnchor.constraint(
                equalTo: addressContentView.leadingAnchor,
                constant: 10
            ),
            lockButton.centerYAnchor.constraint(
                equalTo: addressContentView.centerYAnchor
            ),
            lockButton.widthAnchor.constraint(equalToConstant: 24),
            lockButton.heightAnchor.constraint(equalToConstant: 24),

            reloadButton.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor,
                constant: -10
            ),
            reloadButton.centerYAnchor.constraint(
                equalTo: addressContentView.centerYAnchor
            ),
            reloadButton.widthAnchor.constraint(equalToConstant: 24),
            reloadButton.heightAnchor.constraint(equalToConstant: 24),

            clearButton.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor,
                constant: -10
            ),
            clearButton.centerYAnchor.constraint(
                equalTo: addressContentView.centerYAnchor
            ),
            clearButton.widthAnchor.constraint(equalToConstant: 24),
            clearButton.heightAnchor.constraint(equalToConstant: 24),

            expandButton.trailingAnchor.constraint(
                equalTo: reloadButton.leadingAnchor,
                constant: -4
            ),
            expandButton.centerYAnchor.constraint(
                equalTo: addressContentView.centerYAnchor
            ),
            expandButton.widthAnchor.constraint(equalToConstant: 24),
            expandButton.heightAnchor.constraint(equalToConstant: 24),

            addressField.leadingAnchor.constraint(
                equalTo: lockButton.trailingAnchor,
                constant: 6
            ),
            addressField.trailingAnchor.constraint(
                equalTo: expandButton.leadingAnchor,
                constant: -6
            ),
            addressField.topAnchor.constraint(
                equalTo: addressContentView.topAnchor
            ),
            addressField.bottomAnchor.constraint(
                equalTo: addressContentView.bottomAnchor
            ),

            progressView.leadingAnchor.constraint(
                equalTo: addressContentView.leadingAnchor
            ),
            progressView.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor
            ),
            progressView.bottomAnchor.constraint(
                equalTo: addressContentView.bottomAnchor
            ),
            progressView.heightAnchor.constraint(equalToConstant: 2.5),

            navigationStack.topAnchor.constraint(
                equalTo: addressContainer.bottomAnchor,
                constant: 4
            ),
            navigationStack.leadingAnchor.constraint(
                equalTo: bottomPanel.leadingAnchor,
                constant: 12
            ),
            navigationStack.trailingAnchor.constraint(
                equalTo: bottomPanel.trailingAnchor,
                constant: -12
            ),
            navigationStack.bottomAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.bottomAnchor,
                constant: -2
            ),
            navigationStack.heightAnchor.constraint(equalToConstant: 40)
        ])
    }

    func configureAddressLongPressMenu() {
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleAddressLongPress(_:)))
        longPress.minimumPressDuration = 0.42
        addressContentView.addGestureRecognizer(longPress)
    }

    @objc func handleAddressLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        dismissKeyboard()
        dismissCalloutMenu()
        isShowingLongPressMenu = true

        let targetRect = addressContentView.convert(addressContentView.bounds, to: view)
        let menuWidth: CGFloat = 272
        let menuHeight: CGFloat = 51

        let isAbove = targetRect.minY > 120
        let arrowDir: CalloutBubbleBackgroundView.ArrowDirection = isAbove ? .down : .up
        let menuY: CGFloat = isAbove ? (targetRect.minY - menuHeight - 6) : (targetRect.maxY + 6)
        let minX: CGFloat = 16
        let maxX: CGFloat = view.bounds.width - menuWidth - 16
        let menuX: CGFloat = min(max(minX, targetRect.midX - menuWidth / 2), maxX)
        let arrowOffset = targetRect.midX - menuX

        let overlay = UIView(frame: view.bounds)
        overlay.backgroundColor = .clear

        let tapDismiss = UITapGestureRecognizer(target: self, action: #selector(dismissCalloutMenu))
        overlay.addGestureRecognizer(tapDismiss)

        let menuView = AddressCalloutMenuView(arrowDirection: arrowDir, arrowOffset: arrowOffset)
        menuView.frame = CGRect(x: menuX, y: menuY, width: menuWidth, height: menuHeight)

        menuView.onCopy = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutCopy()
            }
        }

        menuView.onPaste = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutPaste()
            }
        }

        menuView.onEdit = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutEdit()
            }
        }

        menuView.onPasteAndGo = { [weak self] in
            self?.dismissCalloutMenuAnimated(menuView, overlay: overlay) {
                self?.handleCalloutPasteAndGo()
            }
        }

        overlay.addSubview(menuView)
        view.addSubview(overlay)
        activeCalloutOverlay = overlay

        menuView.alpha = 0
        menuView.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)

        UIView.animate(withDuration: 0.18, delay: 0, options: .curveEaseOut) {
            menuView.alpha = 1
            menuView.transform = .identity
        }
    }

    @objc func dismissCalloutMenu() {
        guard let overlay = activeCalloutOverlay else {
            isShowingLongPressMenu = false
            return
        }
        if let menu = overlay.subviews.first(where: { $0 is AddressCalloutMenuView }) {
            dismissCalloutMenuAnimated(menu, overlay: overlay, completion: nil)
        } else {
            overlay.removeFromSuperview()
            activeCalloutOverlay = nil
            isShowingLongPressMenu = false
        }
    }

    func dismissCalloutMenuAnimated(_ menu: UIView, overlay: UIView, completion: (() -> Void)?) {
        UIView.animate(withDuration: 0.14, animations: {
            menu.alpha = 0
            menu.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
        }) { [weak self] _ in
            overlay.removeFromSuperview()
            self?.activeCalloutOverlay = nil
            self?.isShowingLongPressMenu = false
            completion?()
        }
    }

    func handleCalloutCopy() {
        let currentText: String
        if let text = addressField.text, !text.isEmpty {
            currentText = text
        } else if let url = activeTab.url {
            currentText = formattedAddress(for: url)
        } else {
            currentText = ""
        }
        if !currentText.isEmpty {
            UIPasteboard.general.string = currentText
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func handleCalloutPaste() {
        if let paste = UIPasteboard.general.string, !paste.isEmpty {
            addressField.text = paste
            addressField.becomeFirstResponder()
            updateAddressEditingAppearance()
        }
    }

    func handleCalloutEdit() {
        if let url = activeTab.url {
            addressField.text = formattedAddress(for: url)
        }
        addressField.becomeFirstResponder()
        addressField.selectAll(nil)
        updateAddressEditingAppearance()
    }

    func handleCalloutPasteAndGo() {
        guard let paste = UIPasteboard.general.string,
              let url = destinationURL(from: paste) else {
            return
        }
        load(url: url)
    }

    func showToastNotice(_ text: String) {
        currentToastView?.layer.removeAllAnimations()
        currentToastView?.removeFromSuperview()

        let toast = UIView()
        toast.translatesAutoresizingMaskIntoConstraints = false
        toast.backgroundColor = .white
        toast.layer.cornerRadius = 16
        toast.layer.cornerCurve = .continuous
        toast.layer.borderWidth = 0.5
        toast.layer.borderColor = UIColor(white: 0.88, alpha: 1.0).cgColor
        toast.layer.shadowColor = UIColor.black.cgColor
        toast.layer.shadowOpacity = 0.08
        toast.layer.shadowOffset = CGSize(width: 0, height: 3)
        toast.layer.shadowRadius = 8

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = text
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.numberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toast.addSubview(label)

        view.addSubview(toast)
        currentToastView = toast
        PerformanceDebugManager.shared.bringOverlayToFront(below: toast)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: toast.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -16),

            toast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toast.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            toast.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            toast.bottomAnchor.constraint(equalTo: bottomPanel.topAnchor, constant: -14)
        ])

        toast.alpha = 0
        UIView.animate(withDuration: 0.18) { toast.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak toast] in
            guard let toast = toast else { return }
            UIView.animate(withDuration: 0.2, animations: { toast.alpha = 0 }) { _ in
                toast.removeFromSuperview()
            }
        }
    }

    func configureToolbarButton(_ button: TouchButton, imageName: String, pointSize: CGFloat = 18, action: Selector?) {
        var configuration = UIButton.Configuration.plain()
        if imageName == "line.3.horizontal" {
            configuration.image = makeSpacedThreeLinesIcon()
        } else {
            configuration.image = UIImage(
                systemName: imageName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            )
        }
        configuration.baseForegroundColor = gentleToolbarIconColor
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)

        button.configuration = configuration
        button.backgroundColor = .clear
        button.clipsToBounds = false
        if let action = action {
            button.addTarget(self, action: action, for: .touchUpInside)
        }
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

    func createNewTab(loadURL url: URL?, sourceID: UUID? = nil, isUserInitiated: Bool = true) {
        let tab = TabItem(initialHost: url?.host)
        tab.sourceTabID = sourceID
        tab.delegate = self

        let targetIndex: Int
        if sourceID != nil {
            targetIndex = min(activeTabIndex + 1, tabs.count)
            tabs.insert(tab, at: targetIndex)
        } else {
            tabs.append(tab)
            targetIndex = tabs.count - 1
        }
        switchTab(to: targetIndex)

        if let url = url {
            load(url: url, isUserInitiated: isUserInitiated)
        } else {
            persistCurrentSession()
        }
    }

    func createNewTabInBackground(loadURL url: URL, sourceID: UUID? = nil) {
        let tab = TabItem(initialHost: url.host)
        tab.sourceTabID = sourceID
        tab.delegate = self
        tab.url = url
        tab.title = url.host ?? url.absoluteString
        if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
            AdBlockManager.shared.performWhenReady { [weak tab] in
                tab?.webView.load(URLRequest(url: url))
            }
        } else {
            tab.webView.load(URLRequest(url: url))
        }
        let insertIndex = min(activeTabIndex + 1, tabs.count)
        tabs.insert(tab, at: insertIndex)
        persistCurrentSession()
        showToastNotice("已在后台标签打开")
    }

    func captureActiveTabSnapshot(completion: (() -> Void)? = nil) {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex) else {
            completion?()
            return
        }
        let tab = activeTab
        if homeView.alpha > 0.5 || tab.isOnHome {
            view.layoutIfNeeded()
            if homeView.bounds.width > 0, homeView.bounds.height > 0 {
                let renderer = UIGraphicsImageRenderer(bounds: homeView.bounds)
                tab.snapshot = renderer.image { _ in
                    homeView.drawHierarchy(in: homeView.bounds, afterScreenUpdates: false)
                }
            } else {
                tab.snapshot = nil
            }
            completion?()
            return
        }
        if !failureOverlayView.isHidden || tab.isDisplayingFailurePage {
            view.layoutIfNeeded()
            if failureOverlayView.bounds.width > 0, failureOverlayView.bounds.height > 0 {
                let renderer = UIGraphicsImageRenderer(bounds: failureOverlayView.bounds)
                tab.snapshot = renderer.image { _ in
                    failureOverlayView.drawHierarchy(in: failureOverlayView.bounds, afterScreenUpdates: false)
                }
            } else {
                tab.snapshot = nil
            }
            completion?()
            return
        }
        if !tab.isLoading {
            tab.updateSnapshot(completion: completion)
        } else {
            completion?()
        }
    }

    func switchTab(to index: Int) {
        guard tabs.indices.contains(index) else {
            return
        }

        if tabs.indices.contains(activeTabIndex) {
            if activeTabIndex != index {
                captureActiveTabSnapshot()
            }
            tabs[activeTabIndex].webView.removeFromSuperview()
        }

        resetProgress()
        activeTabIndex = index

        let tab = activeTab
        tab.lastActiveTimestamp = Date().timeIntervalSince1970
        tab.webView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(tab.webView)

        NSLayoutConstraint.activate([
            tab.webView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            tab.webView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            tab.webView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            tab.webView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor)
        ])

        bindProgressObservation(to: tab.webView)

        if tab.isDisplayingFailurePage {
            showFailureUI(for: tab)
        } else if let url = tab.url {
            showBrowserUI()
            addressField.text = formattedAddress(for: url)
            if let host = url.host {
                FaviconLoader.shared.preloadFavicon(for: host)
            }
            applyAutoFullscreenIfNeeded(for: url)
        } else if tab.isAwaitingInitialPopupNavigation {
            showBrowserUI()
            addressField.text = ""
        } else {
            showHomeUI()
        }

        if let restoreURL = tab.consumePendingRestoreURL() {
            if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
                AdBlockManager.shared.performWhenReady { [weak tab] in
                    guard let tab = tab else { return }
                    tab.webView.load(URLRequest(url: restoreURL))
                }
            } else {
                tab.webView.load(URLRequest(url: restoreURL))
            }
        } else if homeView.alpha < 0.5 && !tab.isDisplayingFailurePage {
            reloadTerminatedTabIfNeeded(tab)
        }

        persistCurrentSession()
        updateUIState()
        updateAddressRightButtons()
        suspendExcessBackgroundTabsIfNeeded()
        PerformanceDebugManager.shared.handleActiveTabChanged()
    }

    func suspendExcessBackgroundTabsIfNeeded() {
        guard PerformanceBoostManager.shared.config.suspendBackgroundTabs else { return }
        let totalRAMBytes = ProcessInfo.processInfo.physicalMemory
        let maxLoadedWebTabs = totalRAMBytes <= 3_600_000_000 ? 2 : 3
        let activeId = activeTab.id

        let backgroundLoadedTabs = tabs.filter { tab in
            tab.id != activeId && tab.hasLoadedWebContent
        }.sorted { $0.lastActiveTimestamp < $1.lastActiveTimestamp }

        let activeCountsAsLoaded = (!activeTab.isOnHome && !activeTab.isDisplayingFailurePage) ? 1 : 0
        let allowedBackgroundCount = max(0, maxLoadedWebTabs - activeCountsAsLoaded)
        guard backgroundLoadedTabs.count > allowedBackgroundCount else { return }

        let excessCount = backgroundLoadedTabs.count - allowedBackgroundCount
        for tab in backgroundLoadedTabs.prefix(excessCount) {
            tab.suspendForBackgroundIdle()
            PerformanceDebugManager.shared.recordEvent(
                category: "memory",
                level: "info",
                message: "已休眠后台标签释放内存: \(PerformanceDebugSanitizer.sanitizeURLString(tab.url?.absoluteString))"
            )
        }
    }

    func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        resetProgress()

        let isClosingActiveTab = (index == activeTabIndex)
        let tab = tabs[index]
        tab.destroy()
        tabs.remove(at: index)

        if tabs.isEmpty {
            activeTabIndex = 0
            createNewTab(loadURL: nil)
            return
        }

        if isClosingActiveTab {
            if let sourceID = tab.sourceTabID,
               let sourceIndex = tabs.firstIndex(where: { $0.id == sourceID }) {
                switchTab(to: sourceIndex)
            } else {
                activeTabIndex = min(index, tabs.count - 1)
                switchTab(to: activeTabIndex)
            }
        } else {
            if index < activeTabIndex {
                activeTabIndex -= 1
            }
            updateUIState()
            persistCurrentSession()
            updateAddressRightButtons()
        }
    }

    func closeAllTabs() {
        resetProgress()
        for tab in tabs {
            tab.destroy()
        }
        tabs.removeAll()
        activeTabIndex = 0
        createNewTab(loadURL: nil)
    }

    func bindProgressObservation(to webView: WKWebView) {
        progressObservation?.invalidate()

        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] observedWebView, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      self.tabs.indices.contains(self.activeTabIndex),
                      observedWebView == self.activeTab.webView else {
                    return
                }

                if self.homeView.alpha > 0.5 || self.activeTab.isDisplayingFailurePage {
                    self.resetProgress()
                    self.updateAddressRightButtons()
                    return
                }

                let progress = Float(observedWebView.estimatedProgress)

                if observedWebView.isLoading {
                    if progress < 0.2 {
                        self.isCompletingProgress = false
                    }
                    if self.isCompletingProgress {
                        return
                    }
                    if self.progressView.alpha < 1 {
                        self.progressView.alpha = 1
                    }
                    let currentProgress = self.progressView.progress
                    if progress < currentProgress - 0.25 {
                        self.progressView.setProgress(progress, animated: false)
                    } else {
                        let nextProgress = max(currentProgress, progress)
                        if nextProgress >= 1.0 {
                            self.completeProgress()
                        } else {
                            self.progressView.setProgress(nextProgress, animated: true)
                        }
                    }
                } else {
                    self.completeProgress()
                }

                self.updateAddressRightButtons()
            }
        }
    }

    func applyAutoFullscreenIfNeeded(for url: URL?) {
        guard !activeTab.hasTriggeredAutoFullscreen else { return }
        guard let host = url?.host, !host.isEmpty else { return }
        if DomainSettingsStore.shared.getBool(domain: host, setting: "autoFullscreen", defaultVal: false) {
            activeTab.hasTriggeredAutoFullscreen = true
            if !isFullscreen {
                setFullscreen(true)
            }
        }
    }

    func load(url: URL, isUserInitiated: Bool = true) {
        activeTab.lastActiveTimestamp = Date().timeIntervalSince1970
        activeTab.prepareForExplicitLoad(url: url, isUserInitiated: isUserInitiated)
        showBrowserUI()

        addressField.text = formattedAddress(for: url)

        resetProgress()
        progressView.alpha = 1
        progressView.setProgress(0.08, animated: false)

        if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
            AdBlockManager.shared.performWhenReady { [weak self] in
                guard let self = self, self.activeTab.url == url else { return }
                self.activeTab.webView.load(URLRequest(url: url))
            }
        } else {
            activeTab.webView.load(URLRequest(url: url))
        }

        applyAutoFullscreenIfNeeded(for: url)

        if let host = url.host {
            FaviconLoader.shared.preloadFavicon(for: host)
        }

        persistCurrentSession()
        updateAddressRightButtons()
        suspendExcessBackgroundTabsIfNeeded()
    }

    func showHomeUI() {
        if isFullscreen {
            setFullscreen(false)
        }
        activeTab.navigateToHome()
        homeView.alpha = 1
        webContainer.alpha = 0
        failureOverlayView.isHidden = true
        addressField.text = ""
        addressField.resignFirstResponder()
        homeSearchField.text = ""
        homeSearchField.resignFirstResponder()
        resetProgress()
        updateUIState()
        persistCurrentSession()
        updateAddressRightButtons()
    }

    func showBrowserUI() {
        homeView.alpha = 0
        webContainer.alpha = 1
        failureOverlayView.isHidden = true
        homeSearchField.resignFirstResponder()
        updateUIState()
        updateAddressRightButtons()
    }

    func isServerCertificateError(_ error: Error?) -> Bool {
        guard let nsError = error as NSError?, nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot:
            return true
        default:
            return false
        }
    }

    func showFailureUI(for tab: TabItem) {
        homeView.alpha = 0
        webContainer.alpha = 1
        failureOverlayView.isHidden = false
        let targetURL = tab.failedURL ?? tab.url
        failureURLLabel.text = targetURL?.absoluteString.removingPercentEncoding ?? targetURL?.absoluteString ?? ""
        let isCertErr = isServerCertificateError(tab.failureError)
        if isCertErr {
            failureTitleLabel.text = "非私人连接"
            failureIconView.image = UIImage(
                systemName: "lock.trianglebadge.exclamationmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
            )
            failureContinueButton.isHidden = false
            failureReasonLabel.text = "此网站的安全证书无效或不受信任，无法确认连接的安全性。"
        } else {
            failureTitleLabel.text = "无法打开网页"
            failureIconView.image = UIImage(
                systemName: "wifi.exclamationmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
            )
            failureContinueButton.isHidden = true
            failureReasonLabel.text = (tab.failureError as NSError?)?.localizedDescription ?? "请检查网络连接或网址后重试。"
        }
        addressField.text = formattedAddress(for: targetURL)
        resetProgress()
        updateUIState()
        updateAddressRightButtons()
    }

    func updateStatusBarBackgroundAppearance() {
        let isHome = homeView.alpha > 0.5
        let hideStatusBar = isFullscreen && (fullscreenMode == .full)
        statusBarBackgroundView.alpha = (isHome || hideStatusBar) ? 0 : 1
    }

    func updateUIState() {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex) else {
            return
        }

        let isHome = homeView.alpha > 0.5
        updateStatusBarBackgroundAppearance()

        backButton.isEnabled = !isHome
        forwardButton.isEnabled = isHome ? activeTab.canNavigateForwardFromHome : activeTab.webView.canGoForward
        moreButton.isEnabled = true
    }

    func updateAddressRightButtons() {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex) else {
            reloadButton.isHidden = true
            reloadButton.alpha = 0
            clearButton.isHidden = true
            clearButton.alpha = 0
            expandButton.isHidden = true
            expandButton.alpha = 0
            return
        }

        let currentTab = tabs[activeTabIndex]
        let isEditing = addressField.isFirstResponder
        let isHome = homeView.alpha > 0.5
        let hasText = !(addressField.text?.isEmpty ?? true)

        let showExpand = !isHome || isEditing || hasText
        expandButton.isHidden = !showExpand
        expandButton.alpha = showExpand ? 1 : 0

        if isEditing {
            reloadButton.isHidden = true
            reloadButton.alpha = 0
            let showClear = hasText
            clearButton.isHidden = !showClear
            clearButton.alpha = showClear ? 1 : 0
        } else {
            clearButton.isHidden = true
            clearButton.alpha = 0
            let showReload = !isHome && (currentTab.url != nil || currentTab.isDisplayingFailurePage)
            reloadButton.isHidden = !showReload
            reloadButton.alpha = showReload ? 1 : 0
            let iconName = currentTab.isLoading ? "xmark" : "arrow.clockwise"
            reloadButton.setImage(
                UIImage(
                    systemName: iconName,
                    withConfiguration: UIImage.SymbolConfiguration(
                        pointSize: 13.5,
                        weight: .medium
                    )
                ),
                for: .normal
            )
        }
    }

    @objc func handleExpandAddress() {
        dismissKeyboard()
        let currentText: String
        if let text = addressField.text, !text.isEmpty {
            currentText = text
        } else if let url = activeTab.url {
            currentText = formattedAddress(for: url)
        } else {
            currentText = ""
        }
        let editor = ExpandedURLEditorViewController(initialURL: currentText) { [weak self] newURLString in
            guard let self = self, let url = self.destinationURL(from: newURLString) else { return }
            self.load(url: url)
        }
        let nav = UINavigationController(rootViewController: editor)
        if #available(iOS 16.0, *) {
            if let presentation = nav.sheetPresentationController {
                presentation.detents = [.custom { _ in 240 }]
                presentation.prefersGrabberVisible = true
                presentation.preferredCornerRadius = 24
            }
        } else if #available(iOS 15.0, *) {
            if let presentation = nav.sheetPresentationController {
                presentation.detents = [.medium()]
                presentation.prefersGrabberVisible = true
                presentation.preferredCornerRadius = 24
            }
        }
        present(nav, animated: true)
    }

    @objc func handleAddressReload() {
        if activeTab.isDisplayingFailurePage {
            handleFailureReload()
        } else if activeTab.isLoading {
            activeTab.stopLoading()
            resetProgress()
            updateAddressRightButtons()
        } else {
            activeTab.reloadFromTop()
        }
    }

    private func isIPv4Host(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        for part in parts {
            guard let num = Int(part), num >= 0 && num <= 255 else { return false }
        }
        return true
    }

    func destinationURL(from input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        SearchHistoryStore.shared.addHistory(value)

        let httpScheme = "http:" + String(repeating: "/", count: 2)
        let httpsScheme = "https:" + String(repeating: "/", count: 2)

        if value.hasPrefix(httpScheme) || value.hasPrefix(httpsScheme) {
            if let url = URL(string: value) {
                return url
            }
            let decoded = value.removingPercentEncoding ?? value
            if let encoded = decoded.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: encoded) {
                return url
            }
            return nil
        }

        let lower = value.lowercased()
        let hostPart = lower.components(separatedBy: "/").first?.components(separatedBy: ":").first ?? ""
        let isHttpByDefault = isIPv4Host(hostPart) ||
            hostPart == "localhost" ||
            hostPart.hasSuffix(".local") ||
            hostPart == "::1" ||
            hostPart == "[::1]"
        let hasDot = value.contains(".") && !value.contains(" ")
        let hasPort = value.contains(":") && !value.contains(" ")

        if isHttpByDefault || hasDot || hasPort {
            let scheme = isHttpByDefault ? httpScheme : httpsScheme
            let prefixed = scheme + value
            if let url = URL(string: prefixed) {
                return url
            }
            let decoded = prefixed.removingPercentEncoding ?? prefixed
            if let encoded = decoded.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: encoded) {
                return url
            }
        }

        return SearchEngineStore.shared.currentEngine.searchURL(query: value)
    }

    func setFullscreen(_ enabled: Bool) {
        dismissKeyboard()

        isFullscreen = enabled
        fullscreenExitGesture?.isEnabled = enabled
        bottomPanel.isHidden = enabled

        let hideStatusBar = enabled && (fullscreenMode == .full)
        webTopSafeConstraint?.isActive = !hideStatusBar
        webTopFullscreenConstraint?.isActive = hideStatusBar
        webBottomPanelConstraint?.isActive = !enabled
        webBottomFullscreenConstraint?.isActive = enabled
        updateStatusBarBackgroundAppearance()

        UIView.animate(withDuration: 0.2) {
            self.view.layoutIfNeeded()
        }

        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        updateUIState()
    }

    func updateAddressEditingAppearance() {
        updateAddressRightButtons()
    }

    func tabDidRedirect(_ tab: TabItem, to url: URL) {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex), tab.id == activeTab.id else { return }
        if !addressField.isFirstResponder {
            addressField.text = formattedAddress(for: url)
        }
        isCompletingProgress = false
        progressView.layer.removeAllAnimations()
        progressView.alpha = 1
        progressView.setProgress(0.12, animated: false)
        updateUIState()
        updateAddressRightButtons()
    }

    func tabRequestNewTab(url: URL, inBackground: Bool) {
        if inBackground {
            createNewTabInBackground(loadURL: url, sourceID: activeTab.id)
        } else {
            createNewTab(loadURL: url, sourceID: activeTab.id, isUserInitiated: false)
        }
    }

    func tabRequestCreatePopupTab(_ tab: TabItem, configuration: WKWebViewConfiguration, navigationAction: WKNavigationAction) -> WKWebView? {
        tab.lastActiveTimestamp = Date().timeIntervalSince1970
        let initialURL = navigationAction.request.url
        let initialHost = initialURL?.host ?? tab.url?.host
        let popupTab = TabItem(configuration: configuration, initialHost: initialHost, isPopup: true)
        popupTab.sourceTabID = tab.id
        popupTab.delegate = self
        if let initialURL = initialURL,
           !initialURL.absoluteString.isEmpty,
           initialURL.absoluteString != "about:blank" {
            popupTab.url = initialURL
            popupTab.title = initialURL.host ?? "新标签页"
        }

        let insertIndex = min(activeTabIndex + 1, tabs.count)
        tabs.insert(popupTab, at: insertIndex)
        switchTab(to: insertIndex)

        return popupTab.webView
    }

    func tabRequestCloseTab(_ tab: TabItem) {
        if let index = tabs.firstIndex(where: { $0.id == tab.id }) {
            closeTab(at: index)
        }
    }

    func tabRequestCustomContextMenu(title: String, url: URL?, imageURLString: String?) {
        guard url != nil || (imageURLString != nil && !(imageURLString?.isEmpty ?? true)) else { return }

        dismissKeyboard()
        ensureBottomPanelPosition()

        let alertTitle: String
        if !title.isEmpty {
            alertTitle = title
        } else if let host = url?.host {
            alertTitle = host
        } else if let url = url {
            alertTitle = url.absoluteString
        } else {
            alertTitle = "图片选项"
        }

        let alert = UIAlertController(title: alertTitle, message: nil, preferredStyle: .actionSheet)

        if let url = url {
            alert.addAction(UIAlertAction(title: "新标签打开", style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.createNewTab(loadURL: url, sourceID: self.activeTab.id)
            })
            alert.addAction(UIAlertAction(title: "后台打开", style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.createNewTabInBackground(loadURL: url, sourceID: self.activeTab.id)
            })
            alert.addAction(UIAlertAction(title: "拷贝链接", style: .default) { [weak self] _ in
                UIPasteboard.general.string = url.absoluteString
                self?.showToastNotice("已拷贝链接")
            })
        }

        if let imgStr = imageURLString, !imgStr.isEmpty {
            alert.addAction(UIAlertAction(title: "保存图片到相册", style: .default) { [weak self] _ in
                self?.activeTab.saveImageToPhotos(from: imgStr)
            })
            alert.addAction(UIAlertAction(title: "拷贝图片链接", style: .default) { [weak self] _ in
                UIPasteboard.general.string = imgStr
                self?.showToastNotice("已拷贝图片链接")
            })
        }

        alert.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }

        safePresentAlert(alert)
    }

    func tabRequestShowToast(_ message: String) {
        showToastNotice(message)
    }

    func tabRequestGoBack(_ tab: TabItem) {
        goBack()
    }

    func tabRequestAlert(_ tab: TabItem, message: String, completionHandler: @escaping () -> Void) {
        var handled = false
        let callOnce: () -> Void = {
            guard !handled else { return }
            handled = true
            completionHandler()
        }

        let host = tab.url?.host ?? tab.webView.url?.host ?? "提示"
        let alert = UIAlertController(title: host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in
            callOnce()
        })

        safePresentJSAlert(alert) {
            callOnce()
        }
    }

    func tabRequestConfirm(_ tab: TabItem, message: String, completionHandler: @escaping (Bool) -> Void) {
        var handled = false
        let callOnce: (Bool) -> Void = { result in
            guard !handled else { return }
            handled = true
            completionHandler(result)
        }

        let host = tab.url?.host ?? tab.webView.url?.host ?? "提示"
        let alert = UIAlertController(title: host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            callOnce(true)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            callOnce(false)
        })

        safePresentJSAlert(alert) {
            callOnce(false)
        }
    }

    func tabRequestPrompt(_ tab: TabItem, prompt: String, defaultText: String?, completionHandler: @escaping (String?) -> Void) {
        var handled = false
        let callOnce: (String?) -> Void = { result in
            guard !handled else { return }
            handled = true
            completionHandler(result)
        }

        let host = tab.url?.host ?? tab.webView.url?.host ?? "提示"
        let alert = UIAlertController(title: host, message: prompt, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = defaultText
        }
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            callOnce(alert.textFields?.first?.text)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            callOnce(nil)
        })

        safePresentJSAlert(alert) {
            callOnce(nil)
        }
    }

    func safePresentJSAlert(_ alert: UIViewController, retries: Int = 10, fallback: @escaping () -> Void) {
        guard view.window != nil, retries > 0 else {
            fallback()
            return
        }
        var topController: UIViewController = self
        while let presented = topController.presentedViewController, !presented.isBeingDismissed {
            topController = presented
        }
        if topController.isBeingPresented || topController is UIAlertController {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.safePresentJSAlert(alert, retries: retries - 1, fallback: fallback)
            }
            return
        }
        topController.present(alert, animated: true, completion: nil)
    }

    func tabProcessTerminated(_ tab: TabItem) {
        guard !tabs.isEmpty else { return }

        let isAppActive = UIApplication.shared.applicationState == .active
        let isCurrentTab = (tab.id == activeTab.id)
        let isShowingWeb = homeView.alpha < 0.5 && !tab.isDisplayingFailurePage

        if isAppActive && isCurrentTab && isShowingWeb {
            if tab.shouldAttemptTerminationReload() {
                reloadTerminatedTab(tab)
            }
        }
    }

    func reloadTerminatedTabIfNeeded(_ tab: TabItem) {
        guard !tab.isDisplayingFailurePage, !tab.isAwaitingInitialPopupNavigation else { return }

        let isTerminated = tab.needsReloadAfterTermination ||
            (tab.url != nil && tab.webView.url == nil && !tab.isLoading)

        guard isTerminated else { return }
        guard tab.shouldAttemptTerminationReload() else { return }

        reloadTerminatedTab(tab)
    }

    func reloadTerminatedTab(_ tab: TabItem) {
        tab.needsReloadAfterTermination = false
        guard let targetURL = tab.url ?? tab.webView.url ?? tab.previousURL,
              targetURL.absoluteString != "about:blank" else {
            return
        }

        tab.url = targetURL
        if tab.id == activeTab.id {
            showBrowserUI()
            addressField.text = formattedAddress(for: targetURL)
            resetProgress()
            progressView.alpha = 1
            progressView.setProgress(0.08, animated: false)
        }

        if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
            AdBlockManager.shared.performWhenReady { [weak tab] in
                guard let tab = tab else { return }
                tab.reloadFromTop()
            }
        } else {
            tab.reloadFromTop()
        }
    }

    func tabDidUpdate(_ tab: TabItem) {
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex), tab.id == activeTab.id else {
            persistCurrentSession()
            return
        }

        if tab.isDisplayingFailurePage {
            showFailureUI(for: tab)
            return
        }

        if tab.isOnHome {
            if homeView.alpha < 0.5 {
                showHomeUI()
                return
            }
            updateUIState()
            updateAddressRightButtons()
            persistCurrentSession()
            return
        }

        if homeView.alpha > 0.5 {
            showBrowserUI()
        }

        failureOverlayView.isHidden = true
        if let url = tab.url {
            if !addressField.isFirstResponder {
                addressField.text = formattedAddress(for: url)
                if let host = url.host {
                    FaviconLoader.shared.preloadFavicon(for: host)
                }
            }
            if tab.lastAutoFullscreenCheckedURL != url {
                tab.lastAutoFullscreenCheckedURL = url
                applyAutoFullscreenIfNeeded(for: url)
            }
        }

        if !tab.isLoading {
            completeProgress()

            if !tab.isDisplayingFailurePage,
               let url = tab.url,
               url.absoluteString != "about:blank" {
                BrowserHistoryStore.shared.record(
                    url: url,
                    title: tab.title
                )
            }
        }

        updateUIState()
        updateAddressRightButtons()
        persistCurrentSession()
    }

    func tabDidFail(_ tab: TabItem, error: Error) {
        guard !tabs.isEmpty, tab.id == activeTab.id else {
            return
        }

        showFailureUI(for: tab)
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        if textField == addressField {
            if let url = activeTab.url {
                textField.text = formattedAddress(for: url)
            }

            navigationStack.isHidden = true
            updateAddressEditingAppearance()

            editingDimmingView.isHidden = false
            UIView.animate(withDuration: 0.2) {
                self.editingDimmingView.alpha = 1
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak textField] in
                textField?.selectAll(nil)
            }
        } else if textField == homeSearchField {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak textField] in
                textField?.selectAll(nil)
            }
        }
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        if textField == addressField {
            if let url = activeTab.url {
                textField.text = formattedAddress(for: url)
            } else if textField.text?.isEmpty == true {
                textField.text = ""
            }

            navigationStack.isHidden = false
            updateAddressEditingAppearance()

            bottomPanelBottomConstraint?.constant = 0
            UIView.animate(withDuration: 0.2, animations: {
                self.view.layoutIfNeeded()
                self.editingDimmingView.alpha = 0
            }) { _ in
                self.editingDimmingView.isHidden = true
            }
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard let text = textField.text, let url = destinationURL(from: text) else {
            return true
        }

        textField.resignFirstResponder()
        load(url: url)

        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer == fullscreenExitGesture {
            return isFullscreen
        }
        if gestureRecognizer == keyboardDismissTapGesture {
            if PerformanceDebugManager.shared.isTouchInDebugUI(touch) {
                return false
            }
            guard addressField.isFirstResponder || homeSearchField.isFirstResponder else {
                return false
            }
            if touch.view?.isDescendant(of: bottomPanel) == true ||
               touch.view?.isDescendant(of: homeSearchContainer) == true ||
               touch.view?.isDescendant(of: webContainer) == true {
                return false
            }
            return true
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer == fullscreenExitGesture {
            return true
        }
        if gestureRecognizer == keyboardDismissTapGesture {
            return true
        }
        return false
    }

    @objc func addressFieldDidChange() {
        updateAddressEditingAppearance()
    }

    @objc func clearAddressInput() {
        addressField.text = ""
        addressField.becomeFirstResponder()
        updateAddressEditingAppearance()
    }

    @objc func dismissKeyboard() {
        view.endEditing(true)
    }

    @objc func keyboardWillChangeFrame(_ notification: Notification) {
        if isShowingLongPressMenu {
            return
        }

        guard !isFullscreen,
              let userInfo = notification.userInfo,
              let keyboardFrame = userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let duration = userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval else {
            return
        }

        let frameInView = view.convert(keyboardFrame, from: nil)
        let overlap = max(0, view.bounds.maxY - frameInView.minY)
        let curve = userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16)

        if addressField.isFirstResponder && overlap > 0 {
            bottomPanelBottomConstraint?.constant = -overlap
            UIView.animate(withDuration: duration, delay: 0, options: options) {
                self.view.layoutIfNeeded()
            }
        } else if homeSearchField.isFirstResponder {
            if bottomPanelBottomConstraint?.constant != 0 {
                bottomPanelBottomConstraint?.constant = 0
            }
            let insets = UIEdgeInsets(top: 0, left: 0, bottom: overlap, right: 0)
            homeScrollView.contentInset = insets
            homeScrollView.scrollIndicatorInsets = insets
            let searchFrame = homeSearchContainer.convert(homeSearchContainer.bounds, to: homeScrollView)
            homeScrollView.scrollRectToVisible(searchFrame.insetBy(dx: 0, dy: -20), animated: true)
        } else {
            if bottomPanelBottomConstraint?.constant != 0 {
                bottomPanelBottomConstraint?.constant = 0
                UIView.animate(withDuration: duration, delay: 0, options: options) {
                    self.view.layoutIfNeeded()
                }
            }
        }
    }

    @objc func keyboardWillHide(_ notification: Notification) {
        homeScrollView.contentInset = .zero
        homeScrollView.scrollIndicatorInsets = .zero

        guard let userInfo = notification.userInfo,
              let duration = userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval else {
            bottomPanelBottomConstraint?.constant = 0
            view.layoutIfNeeded()
            return
        }

        let curve = userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
        let options = UIView.AnimationOptions(rawValue: curve << 16)

        bottomPanelBottomConstraint?.constant = 0

        UIView.animate(withDuration: duration, delay: 0, options: options) {
            self.view.layoutIfNeeded()
        }
    }

    @objc func handleFullscreenExitGesture(_ gesture: UILongPressGestureRecognizer) {
        guard isFullscreen, gesture.state == .began else {
            return
        }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        setFullscreen(false)
    }

    @objc func handleFailureReload() {
        guard activeTab.failedURL != nil else { return }
        activeTab.isDisplayingFailurePage = false
        failureOverlayView.isHidden = true
        activeTab.reloadFromTop()
        updateUIState()
        updateAddressRightButtons()
    }

    @objc func handleFailureContinue() {
        guard let targetURL = activeTab.failedURL ?? activeTab.url,
              let host = targetURL.host?.lowercased() else {
            return
        }
        let alert = UIAlertController(
            title: "访问非私人连接",
            message: "该网站的证书不受信任，继续访问可能存在安全风险。是否确定继续访问？",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "继续访问", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            CertificateTrustStore.shared.trustHost(host)
            self.activeTab.isDisplayingFailurePage = false
            self.failureOverlayView.isHidden = true
            self.activeTab.webView.load(URLRequest(url: targetURL))
            self.updateUIState()
            self.updateAddressRightButtons()
        })
        safePresentAlert(alert)
    }

    @objc func goBack() {
        if activeTab.isDisplayingFailurePage {
            let originURL = activeTab.failureOriginURL
            let sourceID = activeTab.sourceTabID

            if activeTab.canWebViewGoBack {
                activeTab.clearFailureState()
                failureOverlayView.isHidden = true
                activeTab.webView.goBack()
                updateUIState()
                return
            }

            if let originURL = originURL {
                activeTab.clearFailureState()
                failureOverlayView.isHidden = true
                load(url: originURL)
                return
            }

            if let sourceID = sourceID,
               tabs.contains(where: { $0.id == sourceID }) {
                activeTab.clearFailureState()
                failureOverlayView.isHidden = true
                let closingIndex = activeTabIndex
                closeTab(at: closingIndex)
                return
            }

            showHomeUI()
            return
        }

        if activeTab.canWebViewGoBack {
            activeTab.webView.goBack()
        } else if let sourceID = activeTab.sourceTabID, tabs.contains(where: { $0.id == sourceID }) {
            let closingIndex = activeTabIndex
            closeTab(at: closingIndex)
        } else {
            showHomeUI()
        }
    }

    @objc func goForward() {
        if homeView.alpha > 0.5 || activeTab.isOnHome {
            let result = activeTab.prepareForwardNavigationFromHome()
            switch result {
            case .none:
                updateUIState()
                updateAddressRightButtons()
            case .restoredImmediately(let targetURL):
                showBrowserUI()
                addressField.text = formattedAddress(for: targetURL)
                resetProgress()
                applyAutoFullscreenIfNeeded(for: targetURL)
                if let host = targetURL.host {
                    FaviconLoader.shared.preloadFavicon(for: host)
                }
                persistCurrentSession()
                updateUIState()
                updateAddressRightButtons()
            case .needsLoad(let targetURL):
                showBrowserUI()
                addressField.text = formattedAddress(for: targetURL)
                resetProgress()
                progressView.alpha = 1
                progressView.setProgress(0.08, animated: false)
                if AdBlockManager.shared.isEnabled && !AdBlockManager.shared.isReady {
                    AdBlockManager.shared.performWhenReady { [weak self] in
                        guard let self = self, self.activeTab.url == targetURL else { return }
                        self.activeTab.webView.load(URLRequest(url: targetURL))
                    }
                } else {
                    activeTab.webView.load(URLRequest(url: targetURL))
                }
                applyAutoFullscreenIfNeeded(for: targetURL)
                if let host = targetURL.host {
                    FaviconLoader.shared.preloadFavicon(for: host)
                }
                persistCurrentSession()
                updateUIState()
                updateAddressRightButtons()
            }
            return
        }
        activeTab.webView.goForward()
    }

    @objc func showSiteDomainSettings() {
        if addressField.isFirstResponder {
            addressField.resignFirstResponder()
        }
        guard let host = (activeTab.url?.host ?? activeTab.failedURL?.host) else { return }

        let settingsVC = DomainSettingsViewController(domain: host) { [weak self] in
            guard let self = self else { return }
            AdBlockManager.shared.applyRules(to: self.activeTab.webView, targetHost: host)
            let targetURL = self.activeTab.failedURL ?? self.activeTab.url ?? self.activeTab.webView.url
            if let targetURL = targetURL, targetURL.absoluteString != "about:blank" {
                self.activeTab.isDisplayingFailurePage = false
                self.failureOverlayView.isHidden = true
                self.activeTab.reloadFromTop()
            } else {
                self.activeTab.reloadUserScripts()
            }
        }
        settingsVC.onFullscreenChanged = { [weak self] isEnabled in
            self?.setFullscreen(isEnabled)
        }
        settingsVC.onExtractText = { [weak self] in
            self?.extractPageText()
        }

        let nav = UINavigationController(rootViewController: settingsVC)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
    }
}
