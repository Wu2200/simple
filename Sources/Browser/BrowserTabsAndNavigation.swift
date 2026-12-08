import UIKit
import WebKit

extension BrowserViewController {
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
