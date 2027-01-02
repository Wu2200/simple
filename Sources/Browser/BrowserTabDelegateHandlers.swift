import UIKit
import WebKit

extension BrowserViewController {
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

        let copyableText = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !copyableText.isEmpty {
            alert.addAction(UIAlertAction(title: "拷贝文字", style: .default) { [weak self] _ in
                UIPasteboard.general.string = copyableText
                self?.showToastNotice("已拷贝文字")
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

    func tabDidReplaceWebView(_ tab: TabItem, oldWebView: WKWebView) {
        oldWebView.removeFromSuperview()
        guard !tabs.isEmpty, tabs.indices.contains(activeTabIndex), tab.id == activeTab.id else {
            return
        }
        mountWebView(tab.webView)
        bindProgressObservation(to: tab.webView)
        resetProgress()
        progressView.alpha = 1
        progressView.setProgress(0.08, animated: false)
        updateUIState()
        updateAddressRightButtons()
    }

    private func showTerminationLimitFailure(for tab: TabItem) {
        tab.isLoading = false
        tab.needsReloadAfterTermination = false
        tab.hideReloadCover()
        tab.isDisplayingFailurePage = true
        tab.failedURL = tab.url ?? tab.webView.url ?? tab.previousURL
        tab.failureError = NSError(
            domain: WKError.errorDomain,
            code: WKError.Code.webContentProcessTerminated.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "网页进程多次异常终止，已停止自动重载，请点击重新加载重试。"]
        )
        if !tabs.isEmpty, tabs.indices.contains(activeTabIndex), tab.id == activeTab.id {
            showFailureUI(for: tab)
        }
    }

    func tabProcessTerminated(_ tab: TabItem) {
        guard !tabs.isEmpty else { return }

        let isAppActive = UIApplication.shared.applicationState == .active
        let isCurrentTab = (tab.id == activeTab.id)
        let isShowingWeb = homeView.alpha < 0.5 && !tab.isDisplayingFailurePage

        if isAppActive && isCurrentTab && isShowingWeb {
            if tab.shouldAttemptTerminationReload() {
                reloadTerminatedTab(tab)
            } else {
                showTerminationLimitFailure(for: tab)
            }
        }
    }

    func reloadTerminatedTabIfNeeded(_ tab: TabItem) {
        guard !tab.isDisplayingFailurePage,
              !tab.isAwaitingInitialPopupNavigation,
              !tab.isAwaitingAdBlockReadyLoad,
              !tab.hasPendingRestoreURL else {
            return
        }

        let isTerminated = tab.needsReloadAfterTermination ||
            (tab.url != nil && tab.webView.url == nil && !tab.isLoading)

        guard isTerminated else {
            tab.probeAndRecoverIfBlankOrTerminated()
            return
        }
        guard tab.shouldAttemptTerminationReload() else {
            showTerminationLimitFailure(for: tab)
            return
        }

        reloadTerminatedTab(tab)
    }

    func reloadTerminatedTab(_ tab: TabItem) {
        guard let targetURL = tab.url ?? tab.webView.url ?? tab.previousURL,
              targetURL.absoluteString != "about:blank" else {
            tab.needsReloadAfterTermination = false
            return
        }

        PerformanceDebugManager.shared.recordEvent(
            category: "webkit",
            level: "warn",
            message: "恢复重载标签页: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
        )

        tab.url = targetURL
        if tab.id == activeTab.id {
            showBrowserUI()
            addressField.text = formattedAddress(for: targetURL)
            resetProgress()
            progressView.alpha = 1
            progressView.setProgress(0.08, animated: false)
        }

        tab.reloadFromTop(checkLiveness: true, forceFreshRequest: true, resetTerminationCount: false)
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

    func tabRequestOpenCustomPlayer(_ tab: TabItem, item: CustomPlayerMediaItem, candidates: [CustomPlayerMediaItem]) {
        guard !tabs.isEmpty, tab.id == activeTab.id else {
            return
        }
        if item.isAudioOnly {
            presentCustomAudioPlayer(tab: tab, item: item, candidates: candidates)
        } else {
            presentCustomVideoPlayer(tab: tab, item: item, candidates: candidates)
        }
    }

    private func makeCookieHeaderProvider(for tab: TabItem) -> (URL, @escaping (String?) -> Void) -> Void {
        let cookieStore = tab.webView.configuration.websiteDataStore.httpCookieStore
        return { targetURL, completion in
            cookieStore.getAllCookies { cookies in
                let host = targetURL.host?.lowercased() ?? ""
                let isSecure = targetURL.scheme?.lowercased() == "https"
                let path = targetURL.path.isEmpty ? "/" : targetURL.path
                let now = Date()
                let matching = cookies.filter { cookie in
                    let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                    guard !domain.isEmpty, (host == domain || host.hasSuffix("." + domain)) else { return false }
                    if cookie.isSecure && !isSecure { return false }
                    if let exp = cookie.expiresDate, exp <= now { return false }
                    return path.hasPrefix(cookie.path.isEmpty ? "/" : cookie.path)
                }
                let header = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                completion(header.isEmpty ? nil : header)
            }
        }
    }

    func presentDownloadedMedia(item: CustomPlayerMediaItem, subtitleURL: URL? = nil) {
        if item.isAudioOnly {
            presentCustomAudioPlayer(tab: activeTab, item: item, candidates: [item], presentSheet: true, animateMiniBar: true)
        } else {
            presentCustomVideoPlayer(tab: activeTab, item: item, candidates: [item], initialSubtitleURL: subtitleURL)
        }
    }

    func presentCustomVideoPlayer(tab: TabItem, item: CustomPlayerMediaItem, candidates: [CustomPlayerMediaItem], initialSubtitleURL: URL? = nil) {
        if let existing = activeVideoPlayerVC,
           existing.canReuse(for: tab.id, url: item.url) {
            existing.mergeCandidates(candidates)
            if let subtitleURL = initialSubtitleURL {
                existing.loadExternalSubtitle(from: subtitleURL)
            }
            if let presented = presentedViewController {
                presented.dismiss(animated: false) {
                    existing.revealForRepeatedOpen()
                }
            } else {
                existing.revealForRepeatedOpen()
            }
            return
        }

        if AudioPlaybackManager.shared.currentItem != nil {
            AudioPlaybackManager.shared.stop()
        }

        let attachPlayer: () -> Void = { [weak self, weak tab] in
            guard let self = self, let tab = tab else { return }
            if let existing = self.activeVideoPlayerVC {
                existing.removeFromParentHierarchyForReplacement()
                self.activeVideoPlayerVC = nil
            }

            let playerVC = CustomVideoPlayerViewController(
                item: item,
                candidates: candidates,
                ownerTabID: tab.id,
                initialSubtitleURL: initialSubtitleURL,
                cookieHeaderProvider: self.makeCookieHeaderProvider(for: tab)
            )
            let originTabURL = item.isLocalPlaybackURL ? nil : tab.url
            playerVC.onCloseSyncTime = { [weak tab] time in
                guard let tab = tab,
                      !tab.isOnHome,
                      !tab.isDisplayingFailurePage,
                      let originTabURL = originTabURL,
                      tab.url == originTabURL else { return }
                tab.syncCustomPlayerTime(time)
            }
            playerVC.onDidClose = { [weak self, weak playerVC] in
                guard let self = self else { return }
                if self.activeVideoPlayerVC === playerVC {
                    self.activeVideoPlayerVC = nil
                }
                self.setNeedsStatusBarAppearanceUpdate()
                self.setNeedsUpdateOfHomeIndicatorAutoHidden()
                if #available(iOS 16.0, *) {
                    self.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
                }
            }
            playerVC.onSwitchToAudioMode = { [weak self, weak playerVC] audioItem, list in
                guard let self = self else { return }
                if self.activeVideoPlayerVC === playerVC {
                    self.activeVideoPlayerVC = nil
                }
                self.setNeedsStatusBarAppearanceUpdate()
                self.setNeedsUpdateOfHomeIndicatorAutoHidden()
                if #available(iOS 16.0, *) {
                    self.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
                }
                guard !self.tabs.isEmpty else { return }
                self.presentCustomAudioPlayer(tab: self.activeTab, item: audioItem, candidates: list, animateMiniBar: true)
            }

            self.addChild(playerVC)
            playerVC.view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(playerVC.view)
            NSLayoutConstraint.activate([
                playerVC.view.topAnchor.constraint(equalTo: self.view.topAnchor),
                playerVC.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
                playerVC.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
                playerVC.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor)
            ])
            playerVC.didMove(toParent: self)
            self.activeVideoPlayerVC = playerVC
            playerVC.playAppearAnimation()
        }

        if let presented = presentedViewController {
            presented.dismiss(animated: false) {
                attachPlayer()
            }
        } else {
            attachPlayer()
        }
    }

    func presentCustomAudioPlayer(tab: TabItem, item: CustomPlayerMediaItem, candidates: [CustomPlayerMediaItem], presentSheet: Bool = false, animateMiniBar: Bool = false) {
        let mgr = AudioPlaybackManager.shared
        if mgr.canReuse(for: tab.id, url: item.url) {
            mgr.mergeCandidates(candidates, for: tab.id)
            miniAudioBar.setActiveTabID(tab.id)
            if presentSheet {
                presentCurrentAudioPlayerSheet(sourceTab: tab)
            } else {
                showToastNotice(mgr.isPlaying ? "已在播放当前音频" : "当前音频已暂停")
            }
            return
        }
        mgr.onCloseSyncTime = { [weak tab] time in
            tab?.syncCustomPlayerTime(time)
        }
        miniAudioBar.setActiveTabID(tab.id)
        mgr.play(
            item: item,
            candidates: candidates,
            ownerTabID: tab.id,
            cookieHeaderProvider: makeCookieHeaderProvider(for: tab)
        )
        if animateMiniBar {
            miniAudioBar.playAppearAnimation()
        }
        if presentSheet {
            presentCurrentAudioPlayerSheet(sourceTab: tab)
        }
    }

    func presentCurrentAudioPlayerSheet(sourceTab: TabItem? = nil) {
        if presentedViewController is CustomAudioPlayerViewController {
            return
        }
        let mgr = AudioPlaybackManager.shared
        guard mgr.currentItem != nil else {
            return
        }
        let ownerTab = mgr.ownerTabID.flatMap { id in tabs.first(where: { $0.id == id }) }
        let targetTab = sourceTab ?? ownerTab ?? activeTab
        let audioVC = CustomAudioPlayerViewController()
        audioVC.onSwitchToVideoMode = { [weak self, weak targetTab] videoItem, list in
            guard let self = self, let targetTab = targetTab else { return }
            self.presentCustomVideoPlayer(tab: targetTab, item: videoItem, candidates: list)
        }
        if let presented = presentedViewController {
            presented.dismiss(animated: false) { [weak self] in
                self?.present(audioVC, animated: true)
            }
        } else {
            present(audioVC, animated: true)
        }
    }
}
