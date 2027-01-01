import UIKit
import WebKit

extension TabItem: WKNavigationDelegate, WKUIDelegate {
    private func requestNewTabIfNeeded(url: URL) {
        let now = Date().timeIntervalSince1970
        if lastNewTabRequestedURL == url && (now - lastNewTabRequestedTime) < 1.0 {
            return
        }
        lastNewTabRequestedURL = url
        lastNewTabRequestedTime = now
        delegate?.tabRequestNewTab(url: url, inBackground: false)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let targetURL = navigationAction.request.url {
            if Self.isUserScriptURL(targetURL) {
                NotificationCenter.default.post(
                    name: NSNotification.Name("InstallUserScriptNotification"),
                    object: targetURL
                )
                return nil
            }
            let scheme = targetURL.scheme?.lowercased() ?? ""
            if ["http", "https"].contains(scheme),
               (navigationAction.shouldPerformDownload || Self.isDirectDownloadURL(targetURL)) {
                webView.startDownload(using: navigationAction.request) { download in
                    DownloadCoordinator.shared.attachDownload(download)
                }
                return nil
            }
        }
        if let popupWebView = delegate?.tabRequestCreatePopupTab(self, configuration: configuration, navigationAction: navigationAction) {
            return popupWebView
        }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        delegate?.tabRequestCloseTab(self)
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host.lowercased()
            if CertificateTrustStore.shared.isHostTrusted(host) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
    ) {
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView,
        contextMenuForElement elementInfo: WKContextMenuElementInfo,
        willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating
    ) {
    }

    @available(iOS 15.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        var handled = false
        let callOnce: (WKPermissionDecision) -> Void = { decision in
            guard !handled else { return }
            handled = true
            decisionHandler(decision)
        }

        let mediaDescription: String
        switch type {
        case .camera:
            mediaDescription = "相机"
        case .microphone:
            mediaDescription = "麦克风"
        case .cameraAndMicrophone:
            mediaDescription = "相机和麦克风"
        @unknown default:
            mediaDescription = "媒体设备"
        }

        let host = origin.host.isEmpty ? (webView.url?.host ?? "当前网页") : origin.host
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let rootVC = self.webView.window?.rootViewController else {
                callOnce(.deny)
                return
            }
            var topController: UIViewController = rootVC
            while let presented = topController.presentedViewController, !presented.isBeingDismissed {
                topController = presented
            }
            if topController.isBeingPresented || topController is UIAlertController {
                callOnce(.deny)
                return
            }
            let alert = UIAlertController(
                title: "媒体设备访问权限",
                message: "“\(host)”请求使用您的\(mediaDescription)",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "拒绝", style: .cancel) { _ in
                callOnce(.deny)
            })
            alert.addAction(UIAlertAction(title: "允许", style: .default) { _ in
                callOnce(.grant)
            })
            topController.present(alert, animated: true)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        if let delegate = delegate {
            delegate.tabRequestAlert(self, message: message, completionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        if let delegate = delegate {
            delegate.tabRequestConfirm(self, message: message, completionHandler: completionHandler)
        } else {
            completionHandler(false)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        if let delegate = delegate {
            delegate.tabRequestPrompt(self, prompt: prompt, defaultText: defaultText, completionHandler: completionHandler)
        } else {
            completionHandler(nil)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        markReloadLivenessNavigationStarted()
        let wasOnHome = isOnHome
        let activeTarget = navigationActionURL ?? webView.url
        let isRealWebNavigation: Bool
        if let target = activeTarget,
           ["http", "https"].contains(target.scheme?.lowercased() ?? "") {
            isRealWebNavigation = true
        } else {
            isRealWebNavigation = false
        }
        if isRealWebNavigation {
            isAwaitingInitialPopupNavigation = false
        }
        if wasOnHome || isSuspendingToBlank {
            isLoading = false
            return
        }
        isLoading = true
        needsReloadAfterTermination = false
        if !isLoadingFailureDocument {
            isDisplayingFailurePage = false
        }
        hasInjectedScriptsForCurrentPage = false
        injectedRuntimeScriptIDs.removeAll()
        registeredCommands.removeAll()
        externalFrameMedia.clear()
        if let target = activeTarget, isRealWebNavigation {
            if url == nil {
                url = target
                title = target.host ?? target.absoluteString
            }
            syncAdBlockStateIfNeeded(forHost: target.host)
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "info",
                message: "开始加载: \(PerformanceDebugSanitizer.sanitizeURLString(target.absoluteString))"
            )
        }
        ensureCoreScripts()
        userScrolledDuringLoading = false
        syncBackForwardGestureState()
        delegate?.tabDidUpdate(self)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !isOnHome, !isSuspendingToBlank else { return }
        if let redirectURL = webView.url, !redirectURL.absoluteString.contains("about:blank") {
            navigationActionURL = redirectURL
            let scheme = redirectURL.scheme?.lowercased() ?? ""
            if ["http", "https"].contains(scheme) {
                syncAdBlockStateIfNeeded(forHost: redirectURL.host)
            }
            if previousURL != redirectURL {
                previousURL = url
            }
            url = redirectURL
            title = redirectURL.host ?? "正在跳转…"
            if let host = redirectURL.host {
                DomainRelationStore.shared.recordPrimaryDomain(host)
            }
            delegate?.tabDidRedirect(self, to: redirectURL)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        markReloadLivenessNavigationStarted()
        let currentWebURL = webView.url
        let isBlankDoc = (currentWebURL == nil || currentWebURL?.absoluteString == "about:blank")
        if !isBlankDoc {
            isAwaitingInitialPopupNavigation = false
            isExplicitUserLoad = false
        }
        if isOnHome || isSuspendingToBlank {
            return
        }
        if Self.shouldIgnoreBlankDocumentCallback(
            currentWebURL: currentWebURL,
            tabURL: url,
            isOnHome: isOnHome,
            isDisplayingFailurePage: isDisplayingFailurePage
        ) {
            return
        }
        hideReloadCover()
        if !isBlankDoc {
            hasCommittedCurrentPage = true
            AudioPlaybackManager.shared.clearSessionHistory(for: id)
        }
        if !isDisplayingFailurePage, let currentURL = currentWebURL, !currentURL.absoluteString.contains("about:blank") {
            if previousURL != currentURL {
                previousURL = url
            }
            url = currentURL
            title = webView.title ?? url?.host ?? "新标签页"
            if let host = currentURL.host {
                DomainRelationStore.shared.recordPrimaryDomain(host)
            }
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "info",
                message: "已提交文档: \(PerformanceDebugSanitizer.sanitizeURLString(currentURL.absoluteString))"
            )
        }
        ensureCoreScripts()
        ensureCosmeticRulesAppliedOnCurrentPage()
        applyDesktopViewAdaptationIfNeeded()
        injectInlineVideoHelper()
        if !hasInjectedScriptsForCurrentPage {
            hasInjectedScriptsForCurrentPage = true
            injectAndRunUserScripts()
        }
        syncBackForwardGestureState()
        delegate?.tabDidUpdate(self)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        markReloadLivenessNavigationStarted()
        let currentWebURL = webView.url
        let isBlankDoc = (currentWebURL == nil || currentWebURL?.absoluteString == "about:blank")
        if !isBlankDoc {
            isAwaitingInitialPopupNavigation = false
            isExplicitUserLoad = false
        }
        if isSuspendingToBlank {
            if webView.url?.absoluteString == "about:blank" {
                isSuspendingToBlank = false
                isLoading = false
                return
            }
            isSuspendingToBlank = false
        }
        if isOnHome {
            isLoading = false
            return
        }
        if Self.shouldIgnoreBlankDocumentCallback(
            currentWebURL: currentWebURL,
            tabURL: url,
            isOnHome: isOnHome,
            isDisplayingFailurePage: isDisplayingFailurePage
        ) {
            return
        }
        hideReloadCover()
        isLoading = false
        if !isBlankDoc {
            hasCommittedCurrentPage = true
        }
        if !isDisplayingFailurePage, let currentURL = webView.url, !currentURL.absoluteString.contains("about:blank") {
            url = currentURL
            title = webView.title ?? url?.host ?? "新标签页"
            if let host = currentURL.host {
                DomainRelationStore.shared.recordPrimaryDomain(host)
            }
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "info",
                message: "加载完成: \(PerformanceDebugSanitizer.sanitizeURLString(currentURL.absoluteString))"
            )
        }
        injectAndRunUserScripts()
        ensureCosmeticRulesAppliedOnCurrentPage()
        if !externalFrameMedia.isEmpty {
            syncExternalFrameMediaToMainFrame()
        }
        extractHighResFaviconIfNeeded()

        if userScrolledDuringLoading {
            let currentOffset = webView.scrollView.contentOffset
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.userScrolledDuringLoading else { return }
                if self.webView.scrollView.contentOffset != currentOffset && !self.webView.scrollView.isDragging {
                    self.webView.scrollView.setContentOffset(currentOffset, animated: false)
                }
            }
        }

        syncBackForwardGestureState()
        delegate?.tabDidUpdate(self)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        cancelReloadLivenessWatchdog()
        cancelBlankRecoveryProbe()
        cancelPendingAdBlockLoad()
        PerformanceDebugManager.shared.recordWebProcessTermination(url: url ?? webView.url)
        hideReloadCover()
        isLoading = false
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = false
        hasCommittedCurrentPage = false
        needsReloadAfterTermination = true
        delegate?.tabProcessTerminated(self)
    }

    static func isContentBlockerNavigationError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "WebKitErrorDomain" && nsError.code == 104
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        let nsError = error as NSError
        let isCancelled = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
        let failedTarget = PerformanceDebugSanitizer.sanitizeURLString((navigationActionURL ?? webView.url ?? url)?.absoluteString)
        if !isOnHome && !isSuspendingToBlank {
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: isCancelled ? "info" : "error",
                message: "预加载失败(\(nsError.domain):\(nsError.code)): \(failedTarget) \(nsError.localizedDescription)"
            )
        }
        if isCancelled && (webView.isLoading || isAwaitingAdBlockReadyLoad) {
            return
        }
        markReloadLivenessNavigationStarted()
        let wasOnHome = isOnHome
        let wasExplicitUserLoad = isExplicitUserLoad
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = false
        hideReloadCover()
        isLoading = false
        if wasOnHome || isSuspendingToBlank {
            return
        }
        if Self.isContentBlockerNavigationError(error) {
            let blockedURL = navigationActionURL ?? webView.url
            let blockedText = PerformanceDebugSanitizer.sanitizeURLString(blockedURL?.absoluteString)
            if !hasCommittedCurrentPage && sourceTabID != nil && !wasExplicitUserLoad {
                guard !isClosingBlockedPopup else { return }
                isClosingBlockedPopup = true
                PerformanceDebugManager.shared.recordEvent(
                    category: "adblock",
                    level: "info",
                    message: "已拦截广告弹窗: \(blockedText)"
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    let currentDelegate = self.delegate
                    currentDelegate?.tabRequestCloseTab(self)
                    currentDelegate?.tabRequestShowToast("已拦截广告弹窗")
                }
                return
            }
            if hasCommittedCurrentPage && !wasExplicitUserLoad {
                navigationActionURL = nil
                if let committedURL = webView.url,
                   !committedURL.absoluteString.isEmpty,
                   committedURL.absoluteString != "about:blank" {
                    url = committedURL
                    if let committedTitle = webView.title, !committedTitle.isEmpty {
                        title = committedTitle
                    } else {
                        title = committedURL.host ?? title
                    }
                    syncAdBlockStateIfNeeded(forHost: committedURL.host)
                }
                PerformanceDebugManager.shared.recordEvent(
                    category: "adblock",
                    level: "info",
                    message: "已拦截广告跳转: \(blockedText)"
                )
                if webView.window != nil {
                    delegate?.tabRequestShowToast("已拦截广告跳转")
                }
                delegate?.tabDidUpdate(self)
                return
            }
        }
        if shouldIgnoreNavigationError(error) {
            delegate?.tabDidUpdate(self)
            return
        }
        isDisplayingFailurePage = true
        failedURL = navigationActionURL ?? webView.url
        failureError = error
        delegate?.tabDidFail(self, error: error)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        let nsError = error as NSError
        let isCancelled = (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
        let failedTarget = PerformanceDebugSanitizer.sanitizeURLString((navigationActionURL ?? webView.url ?? url)?.absoluteString)
        if !isOnHome && !isSuspendingToBlank {
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: isCancelled ? "info" : "error",
                message: "页面加载失败(\(nsError.domain):\(nsError.code)): \(failedTarget) \(nsError.localizedDescription)"
            )
        }
        if isCancelled && (webView.isLoading || isAwaitingAdBlockReadyLoad) {
            return
        }
        markReloadLivenessNavigationStarted()
        let wasOnHome = isOnHome
        isAwaitingInitialPopupNavigation = false
        isExplicitUserLoad = false
        hideReloadCover()
        isLoading = false
        if wasOnHome || isSuspendingToBlank {
            return
        }
        if shouldIgnoreNavigationError(error) {
            delegate?.tabDidUpdate(self)
            return
        }
        isDisplayingFailurePage = true
        failedURL = navigationActionURL ?? webView.url
        failureError = error
        delegate?.tabDidFail(self, error: error)
    }

    private func closeUncommittedTabIfNeeded() {
        guard shouldAutoCloseUncommittedDownloadTab, !isClosingDownloadTab else { return }
        isClosingDownloadTab = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.tabRequestCloseTab(self)
        }
    }

    private func handleCreatedDownload(_ download: WKDownload) {
        DownloadCoordinator.shared.attachDownload(download)
        closeUncommittedTabIfNeeded()
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        handleCreatedDownload(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        handleCreatedDownload(download)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard let targetURL = navigationAction.request.url else {
            decisionHandler(.cancel, preferences)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true,
           isOnHome,
           !isSuspendingToBlank,
           targetURL.absoluteString != "about:blank" {
            decisionHandler(.cancel, preferences)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true {
            navigationActionURL = targetURL
            let targetScheme = targetURL.scheme?.lowercased() ?? ""
            if ["http", "https"].contains(targetScheme) {
                syncAdBlockStateIfNeeded(forHost: targetURL.host)
            }
            if let host = targetURL.host {
                DomainRelationStore.shared.recordPrimaryDomain(host)
            }
        } else if let subHost = targetURL.host, let parentHost = url?.host {
            SiteResourceHistoryStore.shared.recordResources(subDomains: [subHost], forMainDomain: parentHost)
        }

        let selectedItem = UserAgentStore.shared.getSelectedItem()
        let isDesktopMode = selectedItem.category == .desktop || selectedItem.id == "default_mac"
        preferences.preferredContentMode = isDesktopMode ? .desktop : .mobile

        let scheme = targetURL.scheme?.lowercased() ?? ""

        if ["http", "https"].contains(scheme),
           navigationAction.targetFrame?.isMainFrame == true,
           targetURL != url {
            failureOriginURL = url
        }

        if Self.isUserScriptURL(targetURL) {
            decisionHandler(.cancel, preferences)
            if navigationAction.targetFrame?.isMainFrame == true {
                hideReloadCover()
                if !webView.isLoading && !isAwaitingAdBlockReadyLoad {
                    isLoading = false
                    delegate?.tabDidUpdate(self)
                }
            }
            NotificationCenter.default.post(
                name: NSNotification.Name("InstallUserScriptNotification"),
                object: targetURL
            )
            closeUncommittedTabIfNeeded()
            return
        }

        if navigationAction.shouldPerformDownload || Self.isDirectDownloadURL(targetURL) {
            if navigationAction.targetFrame?.isMainFrame == true {
                hideReloadCover()
                if !webView.isLoading && !isAwaitingAdBlockReadyLoad {
                    isLoading = false
                    delegate?.tabDidUpdate(self)
                }
                PerformanceDebugManager.shared.recordEvent(
                    category: "nav",
                    level: "info",
                    message: "主框架转为下载: \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
                )
            }
            decisionHandler(.download, preferences)
            return
        }

        if ["http", "https", "about", "data", "blob", "javascript"].contains(scheme) {
            if navigationAction.targetFrame == nil {
                decisionHandler(.cancel, preferences)
                if ["http", "https"].contains(scheme) {
                    requestNewTabIfNeeded(url: targetURL)
                }
                return
            }

            decisionHandler(.allow, preferences)
            return
        }

        decisionHandler(.cancel, preferences)
        if navigationAction.targetFrame?.isMainFrame == true {
            hideReloadCover()
            if !webView.isLoading && !isAwaitingAdBlockReadyLoad {
                isLoading = false
                delegate?.tabDidUpdate(self)
            }
            PerformanceDebugManager.shared.recordEvent(
                category: "nav",
                level: "info",
                message: "取消非HTTP导航(\(scheme)): \(PerformanceDebugSanitizer.sanitizeURLString(targetURL.absoluteString))"
            )
        }

        if scheme == "intent", let fallbackURL = fallbackURL(from: targetURL) {
            webView.load(URLRequest(url: fallbackURL))
            return
        }

        UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let httpResponse = navigationResponse.response as? HTTPURLResponse {
            let disposition = (httpResponse.allHeaderFields["Content-Disposition"] as? String ?? httpResponse.allHeaderFields["content-disposition"] as? String ?? "").lowercased()
            if disposition.contains("attachment") || !navigationResponse.canShowMIMEType {
                if navigationResponse.isForMainFrame {
                    hideReloadCover()
                    if !webView.isLoading && !isAwaitingAdBlockReadyLoad {
                        isLoading = false
                        delegate?.tabDidUpdate(self)
                    }
                    PerformanceDebugManager.shared.recordEvent(
                        category: "nav",
                        level: "info",
                        message: "响应转为下载(HTTP \(httpResponse.statusCode)): \(PerformanceDebugSanitizer.sanitizeURLString(httpResponse.url?.absoluteString))"
                    )
                }
                decisionHandler(.download)
                return
            }
        }

        decisionHandler(.allow)
    }

    private func shouldIgnoreNavigationError(_ error: Error) -> Bool {
        let nsError = error as NSError

        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }

        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return true
        }

        if nsError.domain == WKError.errorDomain {
            if nsError.code == WKError.Code.webContentProcessTerminated.rawValue {
                needsReloadAfterTermination = true
                return true
            }
        }

        return false
    }

    private func fallbackURL(from intentURL: URL) -> URL? {
        let value = intentURL.absoluteString

        guard let range = value.range(of: "S.browser_fallback_url=") else {
            return nil
        }

        let content = String(value[range.upperBound...])
        let encoded = content.components(separatedBy: ";").first ?? content
        let decoded = encoded.removingPercentEncoding ?? encoded

        return URL(string: decoded)
    }
}
