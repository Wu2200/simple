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
        tab.loadRequestWhenAdBlockReady(URLRequest(url: url), showCover: false)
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

    func mountWebView(_ webView: WKWebView) {
        webView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            webView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor)
        ])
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

        if isAddressExpanded {
            collapseExpandedAddress(animated: false, restoreURL: false, resignFocus: true)
        }
        resetProgress()
        activeTabIndex = index

        let tab = activeTab
        miniAudioBar.setActiveTabID(tab.id)
        mountWebView(tab.webView)
        lastSentFloatingButtonBottomInset = -1
        syncFloatingPlayerButtonInset(force: true)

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
            progressView.alpha = 1
            progressView.setProgress(0.08, animated: false)
            tab.loadRequestWhenAdBlockReady(URLRequest(url: restoreURL), showCover: true)
        } else if homeView.alpha < 0.5 && !tab.isDisplayingFailurePage {
            reloadTerminatedTabIfNeeded(tab)
        }

        persistCurrentSession()
        updateUIState()
        updateAddressRightButtons()
        PerformanceDebugManager.shared.handleActiveTabChanged()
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
        activeTab.prepareForExplicitLoad(url: url, isUserInitiated: isUserInitiated)
        showBrowserUI()

        addressField.text = formattedAddress(for: url)

        resetProgress()
        progressView.alpha = 1
        progressView.setProgress(0.08, animated: false)

        let targetTab = activeTab
        targetTab.loadRequestWhenAdBlockReady(URLRequest(url: url), showCover: false)

        applyAutoFullscreenIfNeeded(for: url)

        if let host = url.host {
            FaviconLoader.shared.preloadFavicon(for: host)
        }

        persistCurrentSession()
        updateAddressRightButtons()
    }

    func showHomeUI() {
        if isFullscreen {
            setFullscreen(false)
        }
        if isAddressExpanded {
            collapseExpandedAddress(animated: false, restoreURL: true, resignFocus: true)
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
            scanButton.isHidden = true
            scanButton.alpha = 0
            expandButton.isHidden = true
            expandButton.alpha = 0
            return
        }

        let currentTab = tabs[activeTabIndex]
        let isEditing = addressField.isFirstResponder || expandedAddressTextView.isFirstResponder || isAddressExpanded
        let isHome = homeView.alpha > 0.5
        let currentText = isAddressExpanded ? (expandedAddressTextView.text ?? "") : (addressField.text ?? "")
        let hasText = !currentText.isEmpty

        let showExpand = isAddressExpanded || !isHome || isEditing || hasText
        expandButton.isHidden = !showExpand
        expandButton.alpha = showExpand ? 1 : 0
        let expandIconName = isAddressExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        expandButton.setImage(
            UIImage(
                systemName: expandIconName,
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 11.5,
                    weight: .medium
                )
            ),
            for: .normal
        )

        if isEditing {
            reloadButton.isHidden = true
            reloadButton.alpha = 0
            let showClear = hasText
            clearButton.isHidden = !showClear
            clearButton.alpha = showClear ? 1 : 0
            let showScan = !hasText
            scanButton.isHidden = !showScan
            scanButton.alpha = showScan ? 1 : 0
        } else {
            clearButton.isHidden = true
            clearButton.alpha = 0
            let showReload = !isHome && (currentTab.url != nil || currentTab.isDisplayingFailurePage)
            reloadButton.isHidden = !showReload
            reloadButton.alpha = showReload ? 1 : 0
            let showScan = isHome && !showReload
            scanButton.isHidden = !showScan
            scanButton.alpha = showScan ? 1 : 0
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

    @objc func handleScanQRCode() {
        dismissKeyboard()
        let scanner = QRScannerViewController()
        scanner.modalPresentationStyle = .fullScreen
        scanner.onScanned = { [weak self] raw in
            guard let self = self else { return }
            if let url = self.destinationURL(from: raw) {
                self.load(url: url)
            } else {
                self.showToastNotice("未能识别有效链接")
            }
        }
        present(scanner, animated: true)
    }

    static func expandedAddressBarHeight(
        fittedTextHeight: CGFloat,
        lineHeight: CGFloat,
        verticalPadding: CGFloat = 8,
        minHeight: CGFloat = 76,
        maxLines: Int = 6
    ) -> CGFloat {
        let textInsetTotal: CGFloat = 14
        let maxHeight = ceil(lineHeight * CGFloat(maxLines)) + textInsetTotal + verticalPadding
        return min(max(minHeight, ceil(fittedTextHeight) + verticalPadding), maxHeight)
    }

    func computeExpandedAddressHeight() -> CGFloat {
        let textViewWidth = expandedAddressTextView.bounds.width
        let safe = view.safeAreaInsets
        let fallbackWidth = max(160, view.bounds.width - safe.left - safe.right - 28 - 10 - 24 - 6 - 6 - 24 - 4 - 24 - 10)
        let measureWidth = textViewWidth > 40 ? textViewWidth : fallbackWidth
        let fitted = expandedAddressTextView.sizeThatFits(
            CGSize(width: measureWidth, height: .greatestFiniteMagnitude)
        )
        let lineHeight = expandedAddressTextView.font?.lineHeight ?? 17.3
        return Self.expandedAddressBarHeight(
            fittedTextHeight: fitted.height,
            lineHeight: lineHeight
        )
    }

    func updateExpandedAddressHeight(animated: Bool) {
        guard isAddressExpanded else { return }
        let targetHeight = computeExpandedAddressHeight()
        if abs((addressContainerHeightConstraint?.constant ?? 44) - targetHeight) < 0.5 {
            return
        }
        addressContainerHeightConstraint?.constant = targetHeight
        if animated {
            UIView.animate(
                withDuration: 0.2,
                delay: 0,
                usingSpringWithDamping: 0.9,
                initialSpringVelocity: 0.2,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
            ) {
                self.view.layoutIfNeeded()
            }
        } else {
            view.layoutIfNeeded()
        }
    }

    func expandAddressBar() {
        guard !isAddressExpanded else { return }
        dismissCalloutMenu()
        hideAddressSuggestions(animated: false)

        let currentText: String
        if let text = addressField.text, !text.isEmpty {
            currentText = text
        } else if let url = activeTab.url {
            currentText = formattedAddress(for: url)
        } else {
            currentText = ""
        }

        isTransitioningAddressExpansion = true
        isAddressExpanded = true

        expandedAddressTextView.text = currentText
        expandedAddressTextView.isHidden = false
        expandedAddressTextView.alpha = 0
        navigationStack.isHidden = true
        editingDimmingView.isHidden = false
        updateAddressRightButtons()

        let targetHeight = computeExpandedAddressHeight()
        expandedAddressTextView.becomeFirstResponder()
        expandedAddressTextView.selectedRange = NSRange(location: 0, length: 0)
        expandedAddressTextView.setContentOffset(.zero, animated: false)

        addressContainerHeightConstraint?.constant = targetHeight
        UIView.animate(
            withDuration: 0.28,
            delay: 0,
            usingSpringWithDamping: 0.88,
            initialSpringVelocity: 0.2,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
            animations: {
                self.addressContentView.layer.cornerRadius = 18
                self.addressField.alpha = 0
                self.expandedAddressTextView.alpha = 1
                self.editingDimmingView.alpha = 1
                self.view.layoutIfNeeded()
            },
            completion: { [weak self] _ in
                guard let self = self else { return }
                if self.isAddressExpanded {
                    self.addressField.isHidden = true
                }
                self.isTransitioningAddressExpansion = false
                self.updateExpandedAddressHeight(animated: false)
                self.updateAddressRightButtons()
            }
        )
    }

    func collapseExpandedAddress(animated: Bool, restoreURL: Bool, resignFocus: Bool) {
        guard isAddressExpanded || !expandedAddressTextView.isHidden else { return }

        let editedText = expandedAddressTextView.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        isTransitioningAddressExpansion = true
        isAddressExpanded = false

        if restoreURL {
            if let url = activeTab.url {
                addressField.text = formattedAddress(for: url)
            } else {
                addressField.text = ""
            }
        } else {
            addressField.text = editedText
        }

        if resignFocus && expandedAddressTextView.isFirstResponder {
            expandedAddressTextView.resignFirstResponder()
        }

        addressField.isHidden = false
        addressField.alpha = 0
        navigationStack.isHidden = false
        bottomPanelBottomConstraint?.constant = 0
        addressContainerHeightConstraint?.constant = 44
        updateAddressRightButtons()

        let finalize = { [weak self] in
            guard let self = self else { return }
            if !self.isAddressExpanded {
                self.expandedAddressTextView.isHidden = true
                self.expandedAddressTextView.setContentOffset(.zero, animated: false)
                self.editingDimmingView.isHidden = true
                self.addressField.alpha = 1
                self.addressContentView.layer.cornerRadius = 22
            }
            self.isTransitioningAddressExpansion = false
            self.updateAddressRightButtons()
        }

        if animated {
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                usingSpringWithDamping: 0.9,
                initialSpringVelocity: 0.15,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                animations: {
                    self.addressContentView.layer.cornerRadius = 22
                    self.addressField.alpha = 1
                    self.expandedAddressTextView.alpha = 0
                    self.editingDimmingView.alpha = 0
                    self.view.layoutIfNeeded()
                },
                completion: { _ in finalize() }
            )
        } else {
            self.addressContentView.layer.cornerRadius = 22
            self.addressField.alpha = 1
            self.expandedAddressTextView.alpha = 0
            self.editingDimmingView.alpha = 0
            view.layoutIfNeeded()
            finalize()
        }
    }

    @objc func handleExpandAddress() {
        if isAddressExpanded {
            collapseExpandedAddress(animated: true, restoreURL: false, resignFocus: true)
        } else {
            expandAddressBar()
        }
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

        return SearchEngineStore.shared.searchURL(query: value)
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
        activeTab.reloadFromTop(forceFreshRequest: true)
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
                let targetTab = activeTab
                targetTab.loadRequestWhenAdBlockReady(URLRequest(url: targetURL), showCover: false)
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
        if addressField.isFirstResponder || expandedAddressTextView.isFirstResponder {
            dismissKeyboard()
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
