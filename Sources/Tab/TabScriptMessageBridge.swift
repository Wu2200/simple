import UIKit
import WebKit

private final class SafeGMURLSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let scheme = request.url?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

extension TabItem: WKScriptMessageHandler {
    private static let safeGMURLSessionDelegate = SafeGMURLSessionDelegate()
    private static let gmURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30.0
        return URLSession(configuration: config, delegate: safeGMURLSessionDelegate, delegateQueue: nil)
    }()

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "DebugBridge" {
            PerformanceDebugManager.shared.handleWebDebugMessage(message.body)
            return
        }

        if message.name == "ResourceBridge" {
            PerformanceDebugManager.shared.incrementCounter("resourceBridge")
            guard let body = message.body as? [String: Any],
                  let mainHost = body["main"] as? String,
                  let resources = body["resources"] as? [String] else { return }
            SiteResourceHistoryStore.shared.recordResources(subDomains: resources, forMainDomain: mainHost)
            return
        }

        if message.name == "HistoryBridge" {
            PerformanceDebugManager.shared.incrementCounter("historyBridge")
            guard message.frameInfo.isMainFrame else { return }
            guard let body = message.body as? [String: Any],
                  let urlStr = body["url"] as? String,
                  let newURL = URL(string: urlStr) else { return }

            if let currentHost = webView.url?.host?.lowercased(),
               let newHost = newURL.host?.lowercased(),
               currentHost != newHost {
                return
            }

            let newTitle = body["title"] as? String
            handleURLChange(newURL, explicitTitle: newTitle)
            return
        }

        if message.name == "ContextMenuBridge",
           let body = message.body as? [String: Any] {
            let linkStr = body["link"] as? String
            let title = body["title"] as? String ?? ""
            let imgStr = body["image"] as? String
            let linkURL = linkStr.flatMap { URL(string: $0) }
            delegate?.tabRequestCustomContextMenu(title: title, url: linkURL, imageURLString: imgStr)
            return
        }

        if message.name == "DownloadBridge",
           let body = message.body as? [String: Any] {
            if let dataUrl = body["dataUrl"] as? String {
                let filename = (body["filename"] as? String) ?? "downloaded_file"
                handleBlobDataURL(dataUrl, filename: filename)
            } else if let urlStr = body["url"] as? String,
                      let targetURL = URL(string: urlStr),
                      let scheme = targetURL.scheme?.lowercased(),
                      (scheme == "http" || scheme == "https"),
                      targetURL.host != nil {
                let rawFilename = (body["filename"] as? String) ?? ""
                let normalized = rawFilename
                    .replacingOccurrences(of: "\\", with: "/")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lastComponent = (normalized as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                let preferredFilename = (lastComponent.isEmpty || lastComponent == "." || lastComponent == "..") ? nil : lastComponent

                var request = URLRequest(url: targetURL)
                if let referer = webView.url?.absoluteString,
                   !referer.isEmpty,
                   referer != "about:blank" {
                    request.setValue(referer, forHTTPHeaderField: "Referer")
                }
                webView.startDownload(using: request) { download in
                    DownloadCoordinator.shared.attachDownload(download, preferredFilename: preferredFilename)
                }
            }
            return
        }

        if message.name == "PlayerBridge",
           let body = message.body as? [String: Any],
           let playerAction = body["action"] as? String {
            if playerAction == "frameMedia" {
                guard !message.frameInfo.isMainFrame else { return }
                let mainHost = webView.url?.host ?? url?.host
                guard CustomPlayerSettings.shared.shouldEnable(forHost: mainHost) else { return }
                let origin = message.frameInfo.securityOrigin
                let originKey = "\(origin.`protocol`)://\(origin.host):\(origin.port)"
                let frameURL = message.frameInfo.request.url
                let frameURLString = frameURL?.absoluteString ?? ""
                let frameKey = frameURLString.isEmpty ? originKey : "\(originKey)|\(frameURLString)"
                let fallbackPageURL = (!frameURLString.isEmpty && frameURLString != "about:blank")
                    ? frameURL
                    : (webView.url ?? url)
                let fallbackTitle = webView.title ?? title
                let ua = webView.customUserAgent ?? UserAgentStore.shared.getSelectedUA()
                var entries: [CustomPlayerExternalMediaStore.Entry] = []
                if let rawItems = body["items"] as? [[String: Any]] {
                    for entry in rawItems {
                        if let item = CustomPlayerMediaItem.parse(
                            from: entry,
                            fallbackPageURL: fallbackPageURL,
                            fallbackTitle: fallbackTitle,
                            userAgent: ua
                        ) {
                            let intrinsicW = CGFloat(max(0, (entry["videoWidth"] as? NSNumber)?.doubleValue ?? 0))
                            let intrinsicH = CGFloat(max(0, (entry["videoHeight"] as? NSNumber)?.doubleValue ?? 0))
                            if CustomPlayerMediaItem.shouldFilterFromSniffing(
                                url: item.url,
                                isAudio: item.isAudioOnly,
                                videoWidth: intrinsicW,
                                videoHeight: intrinsicH
                            ) {
                                continue
                            }
                            let isPlaying = (entry["isPlaying"] as? Bool) ?? false
                            entries.append(CustomPlayerExternalMediaStore.Entry(item: item, isPlaying: isPlaying))
                        }
                    }
                }
                if externalFrameMedia.update(frameKey: frameKey, entries: entries) {
                    syncExternalFrameMediaToMainFrame()
                }
                return
            }
            if playerAction == "openExternal" {
                let isManual = (body["manual"] as? Bool) ?? false
                if !openExternalFrameMedia(manual: isManual) {
                    delegate?.tabRequestShowToast("当前页面未检测到可播放资源")
                }
                return
            }
            if playerAction == "blobFallback" {
                let isManual = (body["manual"] as? Bool) ?? false
                if openExternalFrameMedia(manual: isManual) {
                    return
                }
                delegate?.tabRequestShowToast("检测到 MSE/加密视频流，暂不支持脱离网页播放")
                return
            }
            if playerAction == "noMedia" {
                delegate?.tabRequestShowToast("当前页面未检测到可播放资源")
                return
            }
            if playerAction == "saveButtonPos" {
                if let x = (body["x"] as? NSNumber)?.doubleValue,
                   let y = (body["y"] as? NSNumber)?.doubleValue {
                    CustomPlayerSettings.shared.saveFloatingButtonPosition(x: x, y: y)
                }
                return
            }
            if playerAction == "open" {
                let isManual = (body["manual"] as? Bool) ?? false
                let allowFiltered = (body["allowFiltered"] as? Bool) ?? false
                let mainHost = webView.url?.host ?? url?.host
                if !isManual && !CustomPlayerSettings.shared.shouldEnable(forHost: mainHost) {
                    return
                }
                let frameURL = message.frameInfo.request.url
                let fallbackPageURL = (frameURL?.absoluteString.isEmpty == false && frameURL?.absoluteString != "about:blank")
                    ? frameURL
                    : (webView.url ?? url)
                let fallbackTitle = webView.title ?? title
                let ua = webView.customUserAgent ?? UserAgentStore.shared.getSelectedUA()
                guard let itemDict = body["item"] as? [String: Any],
                      var primaryItem = CustomPlayerMediaItem.parse(
                          from: itemDict,
                          fallbackPageURL: fallbackPageURL,
                          fallbackTitle: fallbackTitle,
                          userAgent: ua
                      ) else {
                    delegate?.tabRequestShowToast("无法解析视频地址")
                    return
                }
                let primaryIntrinsicW = CGFloat(max(0, (itemDict["videoWidth"] as? NSNumber)?.doubleValue ?? 0))
                let primaryIntrinsicH = CGFloat(max(0, (itemDict["videoHeight"] as? NSNumber)?.doubleValue ?? 0))
                let primaryFiltered = !allowFiltered && CustomPlayerMediaItem.shouldFilterFromSniffing(
                    url: primaryItem.url,
                    isAudio: primaryItem.isAudioOnly,
                    videoWidth: primaryIntrinsicW,
                    videoHeight: primaryIntrinsicH
                )
                var parsedCandidates: [CustomPlayerMediaItem] = []
                if let rawList = body["candidates"] as? [[String: Any]] {
                    for entry in rawList {
                        if let candidate = CustomPlayerMediaItem.parse(
                            from: entry,
                            fallbackPageURL: fallbackPageURL,
                            fallbackTitle: fallbackTitle,
                            userAgent: ua
                        ) {
                            let intrinsicW = CGFloat(max(0, (entry["videoWidth"] as? NSNumber)?.doubleValue ?? 0))
                            let intrinsicH = CGFloat(max(0, (entry["videoHeight"] as? NSNumber)?.doubleValue ?? 0))
                            if (!allowFiltered || candidate.url != primaryItem.url) && CustomPlayerMediaItem.shouldFilterFromSniffing(
                                url: candidate.url,
                                isAudio: candidate.isAudioOnly,
                                videoWidth: intrinsicW,
                                videoHeight: intrinsicH
                            ) {
                                continue
                            }
                            if !parsedCandidates.contains(where: { $0.url == candidate.url }) {
                                parsedCandidates.append(candidate)
                            }
                        }
                    }
                }
                parsedCandidates = externalFrameMedia.mergedCandidates(with: parsedCandidates)
                if primaryFiltered {
                    if let replacement = parsedCandidates.first {
                        primaryItem = replacement
                    } else {
                        delegate?.tabRequestShowToast("当前页面未检测到符合条件的视频")
                        return
                    }
                }
                if parsedCandidates.isEmpty {
                    parsedCandidates = [primaryItem]
                }
                delegate?.tabRequestOpenCustomPlayer(self, item: primaryItem, candidates: parsedCandidates)
                return
            }
            return
        }

        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }

        if action == "goBackAction" {
            delegate?.tabRequestGoBack(self)
        } else if action == "registerMenuCommand", let cmdId = body["id"] as? Int, let caption = body["caption"] as? String {
            let scriptId = (body["scriptId"] as? String) ?? ""
            registeredCommands.removeAll { $0.cmdId == cmdId || ($0.scriptId == scriptId && $0.caption == caption) }
            registeredCommands.append(RegisteredMenuCommand(scriptId: scriptId, cmdId: cmdId, caption: caption))
        } else if action == "unregisterMenuCommand", let cmdId = body["id"] as? Int {
            registeredCommands.removeAll { $0.cmdId == cmdId }
        } else if action == "setValue", let scriptId = body["scriptId"] as? String, let name = body["name"] as? String, let value = body["value"] {
            ScriptDataStore.shared.setValue(scriptId: scriptId, name: name, value: value)
        } else if action == "deleteValue", let scriptId = body["scriptId"] as? String, let name = body["name"] as? String {
            ScriptDataStore.shared.deleteValue(scriptId: scriptId, name: name)
        } else if action == "cookie_list", let reqId = body["id"] as? String, let details = body["details"] as? [String: Any] {
            handleCookieList(requestID: reqId, details: details, message: message)
        } else if action == "cookie_delete", let reqId = body["id"] as? String, let details = body["details"] as? [String: Any] {
            handleCookieDelete(requestID: reqId, details: details, message: message)
        } else if action == "cookie_set", let reqId = body["id"] as? String, let details = body["details"] as? [String: Any] {
            handleCookieSet(requestID: reqId, details: details, message: message)
        } else if action == "xhr_abort", let reqId = body["id"] as? String {
            guard (body["bridgeToken"] as? String) == gmBridgeToken else { return }
            if let task = activeGMXHRTasks.removeValue(forKey: reqId) {
                task.cancel()
            }
        } else if action == "xhr", let reqId = body["id"] as? String {
            if let permErr = xhrPermissionError(body: body, message: message) {
                respondToXhrError(requestID: reqId, errorText: permErr)
                return
            }
            guard let urlString = body["url"] as? String,
                  let targetURL = URL(string: urlString),
                  let targetScheme = targetURL.scheme?.lowercased(),
                  targetScheme == "http" || targetScheme == "https" else {
                respondToXhrError(requestID: reqId, errorText: "Invalid or unsupported URL scheme")
                return
            }

            let method = (body["method"] as? String) ?? "GET"
            let responseType = ((body["responseType"] as? String) ?? "").lowercased()
            let isAnonymous = (body["anonymous"] as? Bool) ?? false
            var request = URLRequest(url: targetURL)
            request.httpMethod = method

            let rawTimeout = (body["timeout"] as? NSNumber)?.doubleValue ?? 0
            if rawTimeout > 0 {
                request.timeoutInterval = min(max(rawTimeout / 1000.0, 1.0), 120.0)
            } else {
                request.timeoutInterval = 30.0
            }

            var hasExplicitCookieHeader = false
            if let headers = body["headers"] as? [String: Any] {
                for (k, v) in headers {
                    if k.lowercased() == "cookie" {
                        hasExplicitCookieHeader = true
                    }
                    request.setValue("\(v)", forHTTPHeaderField: k)
                }
            }

            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue(webView.customUserAgent ?? UserAgentStore.shared.getSelectedUA(), forHTTPHeaderField: "User-Agent")
            }

            if let dataString = body["data"] as? String {
                request.httpBody = dataString.data(using: .utf8)
            }

            let startRequest: (URLRequest) -> Void = { [weak self] finalRequest in
                guard let self = self, !self.isDestroyed else { return }
                let task = Self.gmURLSession.dataTask(with: finalRequest) { [weak self] data, response, error in
                    DispatchQueue.main.async {
                        self?.activeGMXHRTasks.removeValue(forKey: reqId)
                        if let error = error {
                            let nsErr = error as NSError
                            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                                return
                            }
                            let isTimeout = (nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut)
                            self?.respondToXhrError(requestID: reqId, errorText: error.localizedDescription, isTimeout: isTimeout)
                            return
                        }

                        let httpResp = response as? HTTPURLResponse
                        let statusCode = httpResp?.statusCode ?? 200
                        let responseText: String
                        if let data = data {
                            responseText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                        } else {
                            responseText = ""
                        }

                        var headerLines: [String] = []
                        if let allHeaders = httpResp?.allHeaderFields {
                            for (k, v) in allHeaders {
                                headerLines.append("\(k): \(v)")
                            }
                        }
                        let headersString = headerLines.joined(separator: "\r\n")
                        let finalUrlString = response?.url?.absoluteString ?? urlString
                        let needsBinary = (responseType == "arraybuffer" || responseType == "blob")
                        let base64String = (needsBinary ? data?.base64EncodedString() : nil) ?? ""

                        let callArgs: [Any] = [reqId, statusCode, responseText, headersString, finalUrlString, base64String]
                        let argsData = (try? JSONSerialization.data(withJSONObject: callArgs, options: [])) ?? Data()
                        let argsJSON = String(data: argsData, encoding: .utf8) ?? "[]"

                        self?.webView.evaluateJavaScript("if (typeof window.__gm_handleXhrResponse === 'function') { window.__gm_handleXhrResponse.apply(null, \(argsJSON)); }", completionHandler: nil)
                    }
                }
                self.activeGMXHRTasks[reqId] = task
                task.resume()
            }

            let cookiePerm = UserScriptStore.shared.cookiePermission
            let pageHost = (message.frameInfo.request.url?.host ?? webView.url?.host)?.lowercased() ?? ""
            let targetHost = targetURL.host?.lowercased() ?? ""
            let shouldAttachCookies: Bool
            if isAnonymous || hasExplicitCookieHeader || cookiePerm == .disabled {
                shouldAttachCookies = false
            } else if cookiePerm == .allDomains {
                shouldAttachCookies = true
            } else {
                shouldAttachCookies = !pageHost.isEmpty && (targetHost == pageHost || cookieDomain(pageHost, matches: targetHost) || cookieDomain(targetHost, matches: pageHost))
            }

            if shouldAttachCookies {
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                    guard let self = self else { return }
                    let matching = cookies.filter { self.cookieMatchesURL($0, url: targetURL) }
                    var reqWithCookies = request
                    if !matching.isEmpty {
                        let header = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                        reqWithCookies.setValue(header, forHTTPHeaderField: "Cookie")
                    }
                    DispatchQueue.main.async {
                        startRequest(reqWithCookies)
                    }
                }
            } else {
                startRequest(request)
            }
        }
    }

    private func respondToXhrError(requestID: String, errorText: String, isTimeout: Bool = false) {
        let errArgs: [Any] = [requestID, errorText, isTimeout]
        let errData = (try? JSONSerialization.data(withJSONObject: errArgs, options: [])) ?? Data()
        let errJSON = String(data: errData, encoding: .utf8) ?? "[]"
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("if (typeof window.__gm_handleXhrError === 'function') { window.__gm_handleXhrError.apply(null, \(errJSON)); }", completionHandler: nil)
        }
    }

    private func xhrPermissionError(body: [String: Any], message: WKScriptMessage) -> String? {
        guard (body["bridgeToken"] as? String) == gmBridgeToken else {
            return "Unauthorized GM_xmlhttpRequest token"
        }
        guard let scriptId = body["scriptId"] as? String,
              let script = UserScriptStore.shared.loadScripts().first(where: { $0.id == scriptId && $0.isEnabled }) else {
            return "GM_xmlhttpRequest requires an enabled userscript"
        }
        let frameURLString: String
        if let frameURL = message.frameInfo.request.url?.absoluteString, !frameURL.isEmpty, frameURL != "about:blank" {
            frameURLString = frameURL
        } else if message.frameInfo.isMainFrame, let pageURLString = webView.url?.absoluteString {
            frameURLString = pageURLString
        } else {
            return "GM_xmlhttpRequest origin could not be verified"
        }

        guard UserScriptStore.shared.isScriptMatching(script: script, urlString: frameURLString) else {
            return "GM_xmlhttpRequest is not authorized for this page"
        }
        return nil
    }

    private func cookiePermissionError(details: [String: Any], message: WKScriptMessage) -> String? {
        guard (details["__bridgeToken"] as? String) == gmBridgeToken else {
            return "Unauthorized GM_cookie token"
        }
        guard message.frameInfo.isMainFrame else {
            return "GM_cookie is only available to the main frame"
        }
        let permission = UserScriptStore.shared.cookiePermission
        guard permission != .disabled else {
            return "GM_cookie permission is disabled in UserScript settings"
        }
        guard let scriptId = details["__simpleScriptId"] as? String,
              let script = UserScriptStore.shared.loadScripts().first(where: { $0.id == scriptId && $0.isEnabled }),
              let pageURL = webView.url,
              UserScriptStore.shared.isScriptMatching(script: script, urlString: pageURL.absoluteString) else {
            return "GM_cookie request is not associated with an enabled userscript on this page"
        }

        let pageHost = pageURL.host?.lowercased() ?? ""
        if let rawURL = details["url"] as? String {
            guard let targetURL = URL(string: rawURL),
                  let targetScheme = targetURL.scheme?.lowercased(),
                  ["http", "https"].contains(targetScheme),
                  let targetHost = targetURL.host?.lowercased() else {
                return "Invalid cookie URL"
            }
            if permission == .sameDomain && targetHost != pageHost {
                return "GM_cookie is restricted to the current domain"
            }
        } else if permission == .sameDomain,
                  let requestedDomain = details["domain"] as? String,
                  !cookieDomain(requestedDomain, matches: pageHost) {
            return "GM_cookie is restricted to the current domain"
        }
        return nil
    }

    private func cookieDomain(_ cookieDomain: String, matches host: String) -> Bool {
        let domain = cookieDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
    }

    private func cookieMatchesURL(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased(), cookieDomain(cookie.domain, matches: host) else { return false }
        if cookie.isSecure && url.scheme?.lowercased() != "https" { return false }
        if let expires = cookie.expiresDate, expires <= Date() { return false }
        let requestPath = url.path.isEmpty ? "/" : url.path
        let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
        guard requestPath.hasPrefix(cookiePath) else { return false }
        if !cookiePath.hasSuffix("/") && requestPath.count > cookiePath.count {
            let boundary = requestPath.index(requestPath.startIndex, offsetBy: cookiePath.count)
            if requestPath[boundary] != "/" { return false }
        }
        return true
    }

    private func cookieDictionary(_ cookie: HTTPCookie) -> [String: Any] {
        return [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "expirationDate": cookie.expiresDate?.timeIntervalSince1970 ?? -1,
            "httpOnly": cookie.isHTTPOnly,
            "secure": cookie.isSecure,
            "sameSite": "unspecified"
        ]
    }

    private func respondToCookieList(requestID: String, cookies: [[String: Any]]?, error: String?) {
        let args: [Any] = [requestID, (cookies as Any?) ?? NSNull(), (error as Any?) ?? NSNull()]
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.fragmentsAllowed])) ?? Data("[]".utf8)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("if (typeof window.__handleCookieListResponse === 'function') { window.__handleCookieListResponse.apply(null, \(json)); }", completionHandler: nil)
        }
    }

    private func respondToCookieOperation(requestID: String, error: String?) {
        let args: [Any] = [requestID, (error as Any?) ?? NSNull()]
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.fragmentsAllowed])) ?? Data("[]".utf8)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript("if (typeof window.__handleCookieOpResponse === 'function') { window.__handleCookieOpResponse.apply(null, \(json)); }", completionHandler: nil)
        }
    }

    private func matchesCookieDetails(_ cookie: HTTPCookie, details: [String: Any], pageHost: String, permission: GMCookiePermission) -> Bool {
        if let name = details["name"] as? String, cookie.name != name { return false }
        if let domain = details["domain"] as? String {
            let requested = domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            if cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() != requested { return false }
        }
        if let path = details["path"] as? String, cookie.path != path { return false }
        if let rawURL = details["url"] as? String {
            guard let targetURL = URL(string: rawURL),
                  ["http", "https"].contains(targetURL.scheme?.lowercased() ?? ""),
                  permission == .allDomains || targetURL.host?.lowercased() == pageHost else { return false }
            return cookieMatchesURL(cookie, url: targetURL)
        }
        if permission == .sameDomain {
            return cookieDomain(cookie.domain, matches: pageHost)
        }
        return true
    }

    private func handleCookieList(requestID: String, details: [String: Any], message: WKScriptMessage) {
        if let error = cookiePermissionError(details: details, message: message) {
            respondToCookieList(requestID: requestID, cookies: nil, error: error)
            return
        }
        let permission = UserScriptStore.shared.cookiePermission
        let pageHost = webView.url?.host?.lowercased() ?? ""
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self = self else { return }
            let result = cookies.filter {
                self.matchesCookieDetails($0, details: details, pageHost: pageHost, permission: permission)
            }.map(self.cookieDictionary)
            self.respondToCookieList(requestID: requestID, cookies: result, error: nil)
        }
    }

    private func handleCookieDelete(requestID: String, details: [String: Any], message: WKScriptMessage) {
        if let error = cookiePermissionError(details: details, message: message) {
            respondToCookieOperation(requestID: requestID, error: error)
            return
        }
        guard details["name"] is String else {
            respondToCookieOperation(requestID: requestID, error: "A cookie name is required for deletion")
            return
        }
        let permission = UserScriptStore.shared.cookiePermission
        let pageHost = webView.url?.host?.lowercased() ?? ""
        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { [weak self] cookies in
            guard let self = self else { return }
            let matches = cookies.filter {
                self.matchesCookieDetails($0, details: details, pageHost: pageHost, permission: permission)
            }
            let group = DispatchGroup()
            for cookie in matches {
                group.enter()
                store.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main) {
                self.respondToCookieOperation(requestID: requestID, error: nil)
            }
        }
    }

    private func handleCookieSet(requestID: String, details: [String: Any], message: WKScriptMessage) {
        if let error = cookiePermissionError(details: details, message: message) {
            respondToCookieOperation(requestID: requestID, error: error)
            return
        }
        guard let name = details["name"] as? String, !name.isEmpty,
              let value = details["value"] as? String,
              let pageURL = webView.url,
              let pageHost = pageURL.host?.lowercased() else {
            respondToCookieOperation(requestID: requestID, error: "Cookie name, value and current page are required")
            return
        }
        let targetURL = (details["url"] as? String).flatMap(URL.init(string:)) ?? pageURL
        guard let targetHost = targetURL.host?.lowercased(),
              ["http", "https"].contains(targetURL.scheme?.lowercased() ?? "") else {
            respondToCookieOperation(requestID: requestID, error: "A valid HTTP(S) cookie URL is required")
            return
        }
        let permission = UserScriptStore.shared.cookiePermission
        if permission == .sameDomain && targetHost != pageHost {
            respondToCookieOperation(requestID: requestID, error: "GM_cookie is restricted to the current domain")
            return
        }
        let domain = (details["domain"] as? String ?? targetHost).lowercased()
        guard cookieDomain(domain, matches: targetHost) else {
            respondToCookieOperation(requestID: requestID, error: "Cookie domain does not match the target URL")
            return
        }
        let path = (details["path"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/"
        var properties: [HTTPCookiePropertyKey: Any] = [
            .domain: domain,
            .path: path,
            .name: name,
            .value: value
        ]
        if details["secure"] as? Bool == true { properties[.secure] = "TRUE" }
        if let expiry = details["expirationDate"] as? NSNumber, expiry.doubleValue > 0 {
            properties[.expires] = Date(timeIntervalSince1970: expiry.doubleValue)
        }
        guard let cookie = HTTPCookie(properties: properties) else {
            respondToCookieOperation(requestID: requestID, error: "Invalid cookie properties")
            return
        }
        webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { [weak self] in
            self?.respondToCookieOperation(requestID: requestID, error: nil)
        }
    }

    private func handleBlobDataURL(_ dataUrlString: String, filename: String) {
        guard let commaIndex = dataUrlString.firstIndex(of: ",") else { return }
        let base64Part = String(dataUrlString[dataUrlString.index(after: commaIndex)...])
        guard let data = Data(base64Encoded: base64Part, options: .ignoreUnknownCharacters) else { return }

        let destDir = DownloadCoordinator.getDownloadsDirectory()
        var cleanName = (filename as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty { cleanName = "download_\(Int(Date().timeIntervalSince1970))" }

        let fm = FileManager.default
        var targetURL = destDir.appendingPathComponent(cleanName)
        var counter = 1
        let nameWithoutExt = (cleanName as NSString).deletingPathExtension
        let ext = (cleanName as NSString).pathExtension

        while fm.fileExists(atPath: targetURL.path) {
            let newName = ext.isEmpty ? "\(nameWithoutExt)_\(counter)" : "\(nameWithoutExt)_\(counter).\(ext)"
            targetURL = destDir.appendingPathComponent(newName)
            counter += 1
        }

        do {
            try data.write(to: targetURL)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("PromptBlobExportNotification"),
                    object: targetURL,
                    userInfo: [
                        "filename": targetURL.lastPathComponent,
                        "fileSize": data.count
                    ]
                )
            }
        } catch {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("DownloadFailedNotification"),
                    object: filename,
                    userInfo: ["error": error.localizedDescription]
                )
            }
        }
    }
}
