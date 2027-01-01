import UIKit
import WebKit

extension TabItem {
    private static let coreHistoryScriptSource = """
    (function() {
        if (window !== window.top) return;
        if (window.__simple_history_hooked__) return;
        window.__simple_history_hooked__ = true;

        var lastSentHref = '';
        var lastSentTitle = '';
        function notifyUrlChange() {
            try {
                if (window !== window.top) return;
                var href = window.location.href || '';
                var title = document.title || '';
                if (href === lastSentHref && title === lastSentTitle) return;
                lastSentHref = href;
                lastSentTitle = title;
                window.webkit.messageHandlers.HistoryBridge.postMessage({
                    url: href,
                    title: title
                });
            } catch(e) {}
        }

        function scheduleNotify() {
            notifyUrlChange();
            setTimeout(notifyUrlChange, 50);
            setTimeout(notifyUrlChange, 200);
        }

        if (window.History && window.History.prototype) {
            var protoPush = window.History.prototype.pushState;
            if (protoPush) {
                window.History.prototype.pushState = function() {
                    var ret = protoPush.apply(this, arguments);
                    scheduleNotify();
                    return ret;
                };
            }
            var protoReplace = window.History.prototype.replaceState;
            if (protoReplace) {
                window.History.prototype.replaceState = function() {
                    var ret = protoReplace.apply(this, arguments);
                    scheduleNotify();
                    return ret;
                };
            }
        }

        if (window.history) {
            var origPush = window.history.pushState;
            if (origPush && (!window.History || window.history.pushState !== window.History.prototype.pushState)) {
                window.history.pushState = function() {
                    var ret = origPush.apply(this, arguments);
                    scheduleNotify();
                    return ret;
                };
            }
            var origReplace = window.history.replaceState;
            if (origReplace && (!window.History || window.history.replaceState !== window.History.prototype.replaceState)) {
                window.history.replaceState = function() {
                    var ret = origReplace.apply(this, arguments);
                    scheduleNotify();
                    return ret;
                };
            }
        }

        window.addEventListener('popstate', scheduleNotify, true);
        window.addEventListener('hashchange', scheduleNotify, true);
        document.addEventListener('turbo:load', scheduleNotify, true);
        document.addEventListener('turbo:render', scheduleNotify, true);
        document.addEventListener('turbolinks:load', scheduleNotify, true);
        document.addEventListener('pjax:end', scheduleNotify, true);
    })();
    """

    private static let coreResourceScriptSource = """
    (function() {
        if (window.__simple_resource_tracker__) return;
        window.__simple_resource_tracker__ = true;

        var reported = {};
        var pending = [];
        var flushTimer = null;

        function flushHosts() {
            flushTimer = null;
            if (pending.length === 0) return;
            var batch = pending;
            pending = [];
            try {
                window.webkit.messageHandlers.ResourceBridge.postMessage({
                    main: window.location.hostname,
                    resources: batch
                });
            } catch(e) {}
        }

        function queueHost(urlStr) {
            if (!urlStr) return;
            try {
                var h = new URL(urlStr, window.location.href).hostname;
                if (h && !reported[h]) {
                    reported[h] = true;
                    pending.push(h);
                }
            } catch(e) {}
        }

        function scheduleFlush() {
            if (pending.length > 0 && !flushTimer) {
                flushTimer = setTimeout(flushHosts, 600);
            }
        }

        function scanPerformanceEntries(entries) {
            if (!entries || entries.length === 0) return;
            for (var i = 0; i < entries.length; i++) {
                queueHost(entries[i].name);
            }
            scheduleFlush();
        }

        function scanDomResources() {
            try {
                var nodes = document.querySelectorAll('script[src], link[href], img[src], video[src], audio[src], iframe[src], source[src]');
                for (var j = 0; j < nodes.length; j++) {
                    queueHost(nodes[j].src || nodes[j].href);
                }
                scheduleFlush();
            } catch(e) {}
        }

        function initialScan() {
            try {
                scanPerformanceEntries(performance.getEntriesByType('resource'));
            } catch(e) {}
            scanDomResources();
        }

        if (window.PerformanceObserver) {
            try {
                var observer = new PerformanceObserver(function(list) {
                    scanPerformanceEntries(list.getEntries());
                });
                observer.observe({ entryTypes: ['resource'] });
            } catch(e) {}
        }

        document.addEventListener('DOMContentLoaded', initialScan, { once: true });
        window.addEventListener('load', initialScan, { once: true });
    })();
    """

    private static func makeCoreGMPolyfillScriptSource(bridgeToken: String) -> String {
        let tokenData = (try? JSONSerialization.data(withJSONObject: [bridgeToken], options: [])) ?? Data("[\"\"]".utf8)
        let tokenArrayJSON = String(data: tokenData, encoding: .utf8) ?? "[\"\"]"
        let tokenLiteral = String(tokenArrayJSON.dropFirst().dropLast())

        return """
        (function() {
            if (window.__gm_polyfilled__) return;
            window.__gm_polyfilled__ = true;
            window.unsafeWindow = window;

            var __expectedBridgeToken = \(tokenLiteral);
            var __gmHandler = (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.GM) ? window.webkit.messageHandlers.GM : null;
            var __menuCommands = {};
            var __xhrCallbacks = {};
            var __cookieCallbacks = {};

            function postGMMessage(payload) {
                try {
                    if (__gmHandler) {
                        __gmHandler.postMessage(payload);
                        return true;
                    }
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.GM) {
                        window.webkit.messageHandlers.GM.postMessage(payload);
                        return true;
                    }
                } catch(e) {}
                return false;
            }

            window.__gm_invokeMenuCommand = function(id) {
                var fn = __menuCommands[id];
                if (typeof fn === 'function') { fn(); }
            };

            window.__handleCookieListResponse = function(id, cookies, error) {
                var cb = __cookieCallbacks[id];
                if (!cb) return;
                delete __cookieCallbacks[id];
                cb(cookies, error);
            };
            window.__gm_handleCookieListResponse = window.__handleCookieListResponse;

            window.__handleCookieOpResponse = function(id, error) {
                var cb = __cookieCallbacks[id];
                if (!cb) return;
                delete __cookieCallbacks[id];
                cb(error);
            };
            window.__gm_handleCookieOpResponse = window.__handleCookieOpResponse;

            window.__handleXhrResponse = function(id, status, text, headers, finalUrl, base64Data) {
                var opts = __xhrCallbacks[id];
                if (!opts) return;
                delete __xhrCallbacks[id];
                var responseVal = text;
                if (opts.responseType === 'json') {
                    try {
                        responseVal = JSON.parse(text);
                    } catch(e) {
                        responseVal = null;
                    }
                } else if ((opts.responseType === 'arraybuffer' || opts.responseType === 'blob') && base64Data) {
                    try {
                        var binStr = atob(base64Data);
                        var len = binStr.length;
                        var bytes = new Uint8Array(len);
                        for (var i = 0; i < len; i++) {
                            bytes[i] = binStr.charCodeAt(i);
                        }
                        responseVal = opts.responseType === 'blob' ? new Blob([bytes]) : bytes.buffer;
                    } catch(e) {}
                }
                var res = {
                    status: status,
                    statusText: (status >= 200 && status < 300) ? 'OK' : 'Error',
                    responseText: text,
                    response: responseVal,
                    responseHeaders: headers || '',
                    readyState: 4,
                    finalUrl: finalUrl || opts.url
                };
                if (opts.onreadystatechange) opts.onreadystatechange(res);
                if (opts.onload) opts.onload(res);
            };
            window.__gm_handleXhrResponse = window.__handleXhrResponse;

            window.__handleXhrError = function(id, errorText) {
                var opts = __xhrCallbacks[id];
                if (!opts) return;
                delete __xhrCallbacks[id];
                var res = {
                    status: 0,
                    statusText: errorText,
                    responseText: errorText,
                    response: null,
                    responseHeaders: '',
                    readyState: 4
                };
                if (opts.onerror) opts.onerror(res);
            };
            window.__gm_handleXhrError = window.__handleXhrError;

            var bridge = {
                postValue: function(token, payload) {
                    if (token !== __expectedBridgeToken || !payload) return;
                    postGMMessage(payload);
                },
                registerMenu: function(token, scriptId, caption, commandFunc) {
                    if (token !== __expectedBridgeToken) return -1;
                    var id = Math.floor(Math.random() * 1000000);
                    __menuCommands[id] = commandFunc;
                    postGMMessage({
                        action: 'registerMenuCommand',
                        id: id,
                        scriptId: scriptId,
                        caption: caption
                    });
                    return id;
                },
                unregisterMenu: function(token, id) {
                    if (token !== __expectedBridgeToken) return;
                    delete __menuCommands[id];
                    postGMMessage({
                        action: 'unregisterMenuCommand',
                        id: id
                    });
                },
                cookieOp: function(token, scriptId, actionName, details, callback) {
                    if (token !== __expectedBridgeToken) {
                        if (typeof callback === 'function') {
                            if (actionName === 'cookie_list') callback(null, 'Unauthorized');
                            else callback('Unauthorized');
                        }
                        return;
                    }
                    var id = 'ck_' + Math.random().toString(36).substr(2, 9);
                    if (typeof callback === 'function') {
                        __cookieCallbacks[id] = callback;
                    }
                    var payloadDetails = Object.assign({}, details || {}, {
                        __simpleScriptId: scriptId,
                        __bridgeToken: token
                    });
                    if (!postGMMessage({
                        action: actionName,
                        id: id,
                        details: payloadDetails
                    })) {
                        delete __cookieCallbacks[id];
                        if (typeof callback === 'function') {
                            if (actionName === 'cookie_list') callback(null, 'Bridge unavailable');
                            else callback('Bridge unavailable');
                        }
                    }
                },
                xhr: function(token, scriptId, opts) {
                    if (token !== __expectedBridgeToken || !opts) {
                        if (opts && opts.onerror) opts.onerror({ status: 0, statusText: 'Unauthorized', responseText: 'Unauthorized', response: null, responseHeaders: '', readyState: 4 });
                        return;
                    }
                    var id = 'xhr_' + Math.random().toString(36).substr(2, 9);
                    __xhrCallbacks[id] = opts;
                    if (!postGMMessage({
                        action: 'xhr',
                        id: id,
                        scriptId: scriptId,
                        bridgeToken: token,
                        method: opts.method || 'GET',
                        url: opts.url,
                        headers: opts.headers || {},
                        data: opts.data || null,
                        responseType: opts.responseType || '',
                        timeout: opts.timeout || 0
                    })) {
                        delete __xhrCallbacks[id];
                        if (opts.onerror) opts.onerror({ status: 0, statusText: 'Bridge unavailable', responseText: 'Bridge unavailable', response: null, responseHeaders: '', readyState: 4 });
                    }
                }
            };

            try {
                Object.defineProperty(window, '__simple_gm_bridge__', {
                    value: bridge,
                    enumerable: false,
                    configurable: false,
                    writable: false
                });
            } catch(e) {
                window.__simple_gm_bridge__ = bridge;
            }
        })();
        """
    }

    private static let coreDownloadScriptSource = """
    (function() {
        if (window.__simple_download_hooked__) return;
        window.__simple_download_hooked__ = true;

        function sendBlobData(url, filename) {
            if (!url) return;
            if (url.startsWith('data:')) {
                try {
                    window.webkit.messageHandlers.DownloadBridge.postMessage({
                        filename: filename || 'file',
                        dataUrl: url
                    });
                } catch(e) {}
                return;
            }
            if (url.startsWith('blob:')) {
                fetch(url).then(function(res) {
                    return res.blob();
                }).then(function(blob) {
                    var reader = new FileReader();
                    reader.onloadend = function() {
                        try {
                            window.webkit.messageHandlers.DownloadBridge.postMessage({
                                filename: filename || 'file',
                                dataUrl: reader.result
                            });
                        } catch(e) {}
                    };
                    reader.readAsDataURL(blob);
                }).catch(function(err) {});
                return;
            }
        }

        var origClick = HTMLAnchorElement.prototype.click;
        HTMLAnchorElement.prototype.click = function() {
            var href = this.href || '';
            var dl = this.getAttribute('download');
            if (dl !== null || href.startsWith('blob:') || href.startsWith('data:')) {
                var name = dl || this.download || 'downloaded_file';
                sendBlobData(href, name);
                return;
            }
            return origClick.apply(this, arguments);
        };

        document.addEventListener('click', function(e) {
            var el = e.target;
            while (el && el.tagName !== 'A') {
                el = el.parentElement;
            }
            if (!el) return;
            var href = el.href || el.getAttribute('href') || '';
            var dl = el.getAttribute('download');
            if (dl !== null || href.startsWith('blob:') || href.startsWith('data:')) {
                e.preventDefault();
                e.stopPropagation();
                var name = dl || el.download || 'downloaded_file';
                sendBlobData(href, name);
            }
        }, true);

        var origOpen = window.open;
        window.open = function(url) {
            if (typeof url === 'string' && (url.startsWith('blob:') || url.startsWith('data:'))) {
                sendBlobData(url, 'downloaded_file');
                return null;
            }
            return origOpen.apply(this, arguments);
        };
    })();
    """

    static let coreContextMenuScriptSource = """
    (function() {
        if (window.__simple_custom_callout_injected__) return;
        window.__simple_custom_callout_injected__ = true;

        var style = document.createElement('style');
        style.id = '__simple_text_select_style__';
        style.type = 'text/css';
        style.innerHTML =
            'html, body { -webkit-user-select: text !important; user-select: text !important; -webkit-touch-callout: default; }' +
            'p, div, span, h1, h2, h3, h4, h5, h6, li, td, th, dd, dt, blockquote, pre, code, article, section, main, label, em, strong, b, i, u, small, time { -webkit-user-select: text !important; user-select: text !important; -webkit-touch-callout: default !important; }' +
            'a[href], a[href] *, img, video { -webkit-touch-callout: none !important; -webkit-user-select: none !important; user-select: none !important; }' +
            'button, button *, [role="button"], [role="button"] *, #__simple_custom_player_btn__, #__simple_custom_player_btn__ * { -webkit-user-select: none !important; user-select: none !important; }';
        (document.head || document.documentElement).appendChild(style);

        window.addEventListener('selectstart', function(e) {
            var t = e.target;
            if (!t) return;
            var tag = (t.tagName || '').toUpperCase();
            if (t.isContentEditable || tag === 'INPUT' || tag === 'TEXTAREA') return;
            if (typeof t.closest === 'function' && t.closest('a[href], img, video, button, [role="button"], canvas, svg, [draggable="true"], #__simple_custom_player_btn__')) {
                return;
            }
            e.stopImmediatePropagation();
        }, true);

        var timer = null;
        var resetTimer = null;
        var startX = 0;
        var startY = 0;
        var longPressed = false;

        function clearTimer() {
            if (timer) {
                clearTimeout(timer);
                timer = null;
            }
        }

        function clearResetTimer() {
            if (resetTimer) {
                clearTimeout(resetTimer);
                resetTimer = null;
            }
        }

        function clearSelection() {
            if (window.getSelection) {
                var sel = window.getSelection();
                if (sel && sel.removeAllRanges) {
                    sel.removeAllRanges();
                }
            }
        }

        function extractContext(el) {
            var link = null;
            var img = null;
            var imgEl = null;
            var cur = el;
            var depth = 0;
            while (cur && depth < 10 && cur !== document.body && cur !== document.documentElement) {
                var tag = (cur.tagName || '').toUpperCase();
                if (!link && tag === 'A' && cur.href) {
                    link = cur;
                }
                if (!img) {
                    if (tag === 'IMG' && (cur.currentSrc || cur.src)) {
                        img = cur.currentSrc || cur.src;
                        imgEl = cur;
                    } else if (tag === 'VIDEO' && cur.poster) {
                        img = cur.poster;
                    }
                }
                cur = cur.parentElement;
                depth++;
            }
            if (!img && link) {
                var innerImg = link.querySelector('img');
                if (innerImg && (innerImg.currentSrc || innerImg.src)) {
                    img = innerImg.currentSrc || innerImg.src;
                    imgEl = innerImg;
                }
            }
            var linkText = '';
            if (link) {
                linkText = (link.innerText || link.textContent || '')
                    .replace(/[ \\t]+/g, ' ')
                    .replace(/\\n{3,}/g, '\\n\\n')
                    .trim();
                if (!linkText) {
                    linkText = (link.getAttribute('aria-label') || link.getAttribute('title') || '').trim();
                }
                if (!linkText && imgEl) {
                    linkText = (imgEl.getAttribute('alt') || imgEl.getAttribute('title') || '').trim();
                }
            }
            return {
                linkHref: link ? link.href : '',
                linkText: linkText,
                imgSrc: img || ''
            };
        }

        window.addEventListener('contextmenu', function(e) {
            var target = e.target;
            if (!target) return;
            var tag = (target.tagName || '').toUpperCase();
            if (target.isContentEditable || tag === 'INPUT' || tag === 'TEXTAREA') {
                return;
            }
            var info = extractContext(target);
            if (info.linkHref || info.imgSrc) {
                e.preventDefault();
            }
        }, true);

        window.addEventListener('touchstart', function(e) {
            clearResetTimer();
            longPressed = false;

            if (!e.touches || e.touches.length !== 1) {
                clearTimer();
                return;
            }
            var target = e.target;
            if (!target) return;
            var tag = (target.tagName || '').toUpperCase();
            if (target.isContentEditable || tag === 'INPUT' || tag === 'TEXTAREA') {
                clearTimer();
                return;
            }

            var info = extractContext(target);
            if (!info.linkHref && !info.imgSrc) {
                clearTimer();
                return;
            }

            var touch = e.touches[0];
            startX = touch.clientX;
            startY = touch.clientY;
            clearTimer();

            timer = setTimeout(function() {
                longPressed = true;
                clearSelection();
                try {
                    window.webkit.messageHandlers.ContextMenuBridge.postMessage({
                        link: info.linkHref,
                        title: info.linkText,
                        image: info.imgSrc
                    });
                } catch(err) {}
            }, 520);
        }, { capture: true, passive: true });

        window.addEventListener('touchmove', function(e) {
            if (!timer) return;
            if (e.touches && e.touches.length > 0) {
                var touch = e.touches[0];
                var dx = Math.abs(touch.clientX - startX);
                var dy = Math.abs(touch.clientY - startY);
                if (dx > 10 || dy > 10) {
                    clearTimer();
                }
            }
        }, { capture: true, passive: true });

        window.addEventListener('touchend', function(e) {
            clearTimer();
            if (longPressed) {
                e.preventDefault();
                e.stopPropagation();
                clearResetTimer();
                resetTimer = setTimeout(function() {
                    longPressed = false;
                }, 300);
            }
        }, { capture: true, passive: false });

        window.addEventListener('touchcancel', function(e) {
            clearTimer();
            clearResetTimer();
            longPressed = false;
        }, { capture: true, passive: true });

        window.addEventListener('blur', function() {
            clearTimer();
            clearResetTimer();
            longPressed = false;
        }, true);

        window.addEventListener('scroll', function() {
            clearTimer();
        }, true);

        document.addEventListener('visibilitychange', function() {
            if (document.hidden) {
                clearTimer();
                clearResetTimer();
                longPressed = false;
            }
        }, true);

        window.addEventListener('click', function(e) {
            if (longPressed) {
                e.preventDefault();
                e.stopPropagation();
                clearResetTimer();
                longPressed = false;
            }
        }, true);
    })();
    """

    private static let cachedCoreHistoryScript = WKUserScript(
        source: coreHistoryScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )
    private static let cachedCoreResourceScript = WKUserScript(
        source: coreResourceScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )
    private static let cachedCoreDownloadScript = WKUserScript(
        source: coreDownloadScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )
    private static let cachedCoreContextMenuScript = WKUserScript(
        source: coreContextMenuScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )
    private static let cachedStaticBaseScriptsBytes: Int = (
        coreHistoryScriptSource.utf8.count +
        coreResourceScriptSource.utf8.count +
        coreDownloadScriptSource.utf8.count +
        coreContextMenuScriptSource.utf8.count
    )

    @objc func handleAdBlockRulesAppliedNotification(_ notification: Notification) {
        guard let targetWebView = notification.object as? WKWebView, targetWebView == self.webView else { return }
        guard !isDormantRestoreTab else { return }
        let host = (notification.userInfo?["host"] as? String) ?? navigationActionURL?.host ?? url?.host ?? webView.url?.host
        lastAppliedAdBlockActive = AdBlockManager.shared.shouldBlock(for: host)
        rebuildUserContentScripts(forHost: host, force: false)
        if !isOnHome && !isDisplayingFailurePage && hasCommittedCurrentPage {
            ensureCosmeticRulesAppliedOnCurrentPage()
        }
    }

    @objc func handleUserScriptsUpdatedNotification(_ notification: Notification) {
        if Thread.isMainThread {
            rebuildUserContentScripts(force: true)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.rebuildUserContentScripts(force: true)
            }
        }
    }

    @objc func handleDebugModeToggledNotification(_ notification: Notification) {
        let enabled = PerformanceDebugManager.shared.isEnabled
        if Thread.isMainThread {
            applyDebugMonitoringState(enabled: enabled)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyDebugMonitoringState(enabled: enabled)
            }
        }
    }

    @objc func handleCustomPlayerSettingsUpdatedNotification(_ notification: Notification) {
        let apply = { [weak self] in
            guard let self = self else { return }
            self.rebuildUserContentScripts(force: false)
            guard !self.isOnHome, !self.isDisplayingFailurePage,
                  let currentURL = self.webView.url,
                  currentURL.absoluteString != "about:blank" else {
                return
            }
            let playerEnabled = CustomPlayerSettings.shared.shouldEnable(forHost: currentURL.host)
            let intercept = playerEnabled && CustomPlayerSettings.shared.interceptFullscreen
            let showBtn = playerEnabled && CustomPlayerSettings.shared.showFloatingButton
            let js = CustomPlayerScript.makeUserScriptSource(
                interceptFullscreen: intercept,
                showFloatingButton: showBtn,
                floatingButtonPosition: CustomPlayerSettings.shared.floatingButtonNormalizedPosition
            )
            self.webView.evaluateJavaScript(js, completionHandler: nil)
            if !self.externalFrameMedia.isEmpty {
                self.syncExternalFrameMediaToMainFrame()
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func syncExternalFrameMediaToMainFrame() {
        guard !isOnHome, !isDisplayingFailurePage,
              let currentURL = webView.url,
              currentURL.absoluteString != "about:blank" else {
            return
        }
        let js = CustomPlayerScript.makeExternalMediaSyncScriptSource(
            summaryJSON: externalFrameMedia.summaryJSONString()
        )
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    @discardableResult
    func openExternalFrameMedia(manual: Bool) -> Bool {
        let mainHost = webView.url?.host ?? url?.host
        if !manual && !CustomPlayerSettings.shared.shouldEnable(forHost: mainHost) {
            return false
        }
        guard let preferred = externalFrameMedia.preferredItem() else {
            return false
        }
        let candidates = externalFrameMedia.allItems()
        delegate?.tabRequestOpenCustomPlayer(self, item: preferred, candidates: candidates.isEmpty ? [preferred] : candidates)
        return true
    }

    func scanAndOpenCustomPlayer() {
        guard !isOnHome, !isDisplayingFailurePage,
              let currentURL = webView.url,
              currentURL.absoluteString != "about:blank" else {
            delegate?.tabRequestShowToast("请先打开包含视频的网页")
            return
        }
        webView.evaluateJavaScript(CustomPlayerScript.manualScanScriptSource) { [weak self] result, _ in
            guard let self = self else { return }
            let status = result as? String ?? "none"
            if status == "none" || status == "blob" {
                if self.openExternalFrameMedia(manual: true) {
                    return
                }
                if status == "none" {
                    self.delegate?.tabRequestShowToast("当前页面未检测到可播放视频")
                }
            } else if status == "error" {
                self.delegate?.tabRequestShowToast("视频检测失败，请重试")
            }
        }
    }

    func syncCustomPlayerTime(_ seconds: TimeInterval) {
        let js = CustomPlayerScript.makeSyncTimeScriptSource(time: seconds)
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func applyDebugMonitoringState(enabled: Bool) {
        guard !isDormantRestoreTab else { return }
        rebuildUserContentScripts(force: false)
        guard !isOnHome, !isDisplayingFailurePage, let currentURL = webView.url, currentURL.absoluteString != "about:blank" else {
            return
        }
        if enabled {
            webView.evaluateJavaScript(PerformanceDebugManager.probeScriptSource, completionHandler: nil)
        } else {
            webView.evaluateJavaScript("if (window.__simple_debug_probe__) { window.__simple_debug_probe__.stop(); }", completionHandler: nil)
        }
    }

    func syncAdBlockStateIfNeeded(forHost host: String?) {
        let shouldBlock = AdBlockManager.shared.shouldBlock(for: host)
        if lastAppliedAdBlockActive != shouldBlock {
            lastAppliedAdBlockActive = shouldBlock
            AdBlockManager.shared.applyRules(to: webView, targetHost: host)
        } else {
            rebuildUserContentScripts(forHost: host, force: false)
        }
    }

    func ensureCoreScripts() {
        rebuildUserContentScripts(force: false)
    }

    private func computeScriptsSignature(
        host: String?,
        allowUserScripts: Bool,
        activeDocStartScripts: [UserScript]
    ) -> String {
        let normalizedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let adBlockActive = AdBlockManager.shared.shouldBlock(for: host)
        let adBlockGen = AdBlockManager.shared.currentCosmeticGeneration()
        let debugOn = PerformanceDebugManager.shared.isEnabled
        let playerOn = CustomPlayerSettings.shared.shouldEnable(forHost: host)
        let playerIntercept = CustomPlayerSettings.shared.interceptFullscreen
        let playerButton = CustomPlayerSettings.shared.showFloatingButton
        let dsSig = allowUserScripts
            ? activeDocStartScripts.map { "\($0.id):\($0.code.utf8.count):\($0.matchPattern.utf8.count)" }.joined(separator: ",")
            : "off"
        return "\(normalizedHost)|ab:\(adBlockActive ? 1 : 0):\(adBlockGen):\(isAwaitingInitialPopupNavigation ? 1 : 0)|dbg:\(debugOn ? 1 : 0)|ply:\(playerOn ? 1 : 0):\(playerIntercept ? 1 : 0):\(playerButton ? 1 : 0)|ds:\(dsSig)"
    }

    func rebuildUserContentScripts(forHost explicitHost: String? = nil, force: Bool = false) {
        let effectiveHost = explicitHost ?? navigationActionURL?.host ?? url?.host ?? webView.url?.host
        let allowUserScripts = Self.shouldAllowUserScripts(forHost: effectiveHost)
        let activeDocStartScripts: [UserScript]
        if allowUserScripts {
            activeDocStartScripts = UserScriptStore.shared.loadScripts().filter { script in
                guard script.isEnabled else { return false }
                let runAt = script.runAt?.lowercased() ?? ""
                return runAt == "document-start"
            }
        } else {
            activeDocStartScripts = []
        }

        let signature = computeScriptsSignature(
            host: effectiveHost,
            allowUserScripts: allowUserScripts,
            activeDocStartScripts: activeDocStartScripts
        )
        if !force && installedScriptsSignature == signature {
            return
        }

        PerformanceDebugManager.shared.incrementCounter("rebuildScripts")
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()

        var totalCount = 0
        var totalChars = 0

        controller.addUserScript(Self.cachedCoreHistoryScript)
        controller.addUserScript(Self.cachedCoreResourceScript)
        let gmSource = Self.makeCoreGMPolyfillScriptSource(bridgeToken: gmBridgeToken)
        controller.addUserScript(WKUserScript(
            source: gmSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        controller.addUserScript(Self.cachedCoreDownloadScript)
        controller.addUserScript(Self.cachedCoreContextMenuScript)
        totalCount += 5
        totalChars += Self.cachedStaticBaseScriptsBytes + gmSource.utf8.count

        if PerformanceDebugManager.shared.isEnabled {
            controller.addUserScript(PerformanceDebugManager.makeProbeUserScript())
            totalCount += 1
            totalChars += PerformanceDebugManager.probeScriptSource.utf8.count
        }

        if CustomPlayerSettings.shared.shouldEnable(forHost: effectiveHost) {
            let playerSource = CustomPlayerScript.makeUserScriptSource(
                interceptFullscreen: CustomPlayerSettings.shared.interceptFullscreen,
                showFloatingButton: CustomPlayerSettings.shared.showFloatingButton,
                floatingButtonPosition: CustomPlayerSettings.shared.floatingButtonNormalizedPosition
            )
            controller.addUserScript(WKUserScript(
                source: playerSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
            totalCount += 1
            totalChars += playerSource.utf8.count
        }

        let cosmeticResult = AdBlockManager.shared.activeCosmeticScriptsWithByteCount(
            for: effectiveHost,
            includeGeneric: true,
            allowEmptyHostGeneric: true
        )
        for script in cosmeticResult.scripts {
            controller.addUserScript(script)
            totalCount += 1
        }
        totalChars += cosmeticResult.totalUTF8Bytes

        for script in activeDocStartScripts {
            let tag = "__userscript_ds_\(script.id)__"
            let wrapped = wrapUserScriptForInjection(script: script, identifierTag: tag)
            let userScript = WKUserScript(
                source: wrapped,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
            controller.addUserScript(userScript)
            totalCount += 1
            totalChars += wrapped.utf8.count
        }

        cachedUserScriptCount = totalCount
        cachedUserScriptChars = totalChars
        installedScriptsSignature = signature
    }

    private func javascriptStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let json = String(data: data, encoding: .utf8),
              json.count >= 2 else { return "\"\"" }
        return String(json.dropFirst().dropLast())
    }

    private func wrapUserScriptForInjection(script: UserScript, identifierTag: String) -> String {
        let valuesJSON = ScriptDataStore.shared.getAllValuesJSON(scriptId: script.id)
        let scriptIdLiteral = javascriptStringLiteral(script.id)
        let bridgeTokenLiteral = javascriptStringLiteral(gmBridgeToken)
        let scriptNameLiteral = javascriptStringLiteral(script.name)
        let scriptVersionLiteral = javascriptStringLiteral(script.version ?? "1.0")
        let runAtMode = (script.runAt ?? "document-idle").lowercased()
        let runAtLiteral = javascriptStringLiteral(runAtMode)
        let escapedCode = script.code
        let effectiveMatchPattern = UserScriptStore.shared.resolvedMatchPattern(for: script)
        let isAllUrls = effectiveMatchPattern == "*" || effectiveMatchPattern == "<all_urls>"
        let matchCheckJS: String
        if isAllUrls {
            matchCheckJS = "true"
        } else {
            let rawParts = effectiveMatchPattern.components(separatedBy: CharacterSet(charactersIn: ",\n;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let partsData = (try? JSONSerialization.data(withJSONObject: rawParts, options: [])) ?? Data()
            let partsJSON = String(data: partsData, encoding: .utf8) ?? "[]"
            matchCheckJS = """
            (function() {
                var currentUrl = window.location.href;
                var currentHost = window.location.hostname.toLowerCase();
                var currentPath = window.location.pathname.toLowerCase();
                var currentSearch = (window.location.search || '').toLowerCase();
                var currentHash = (window.location.hash || '').toLowerCase();
                var patterns = \(partsJSON);
                function matchHost(h, pat) {
                    if (pat === '*' || pat === '<all_urls>') return true;
                    var schemeIdx = pat.indexOf('://');
                    if (schemeIdx !== -1) pat = pat.substring(schemeIdx + 3);
                    if (pat.indexOf('/') !== -1) pat = pat.split('/')[0];
                    pat = pat.trim().toLowerCase();
                    if (pat === '*') return true;
                    if (!pat) return false;
                    if (pat.indexOf('*.') === 0) {
                        var s = pat.substring(2);
                        return h === s || h.endsWith('.' + s);
                    }
                    if (pat.indexOf('*') === 0) {
                        var s = pat.substring(1);
                        return h.endsWith(s);
                    }
                    return h === pat || h.endsWith('.' + pat);
                }
                function matchUrl(u, rawPat) {
                    var pat = rawPat.trim().toLowerCase();
                    if (pat === '*' || pat === '<all_urls>') return true;
                    var schemeIdx = pat.indexOf('://');
                    if (schemeIdx !== -1) pat = pat.substring(schemeIdx + 3);
                    var patHost = pat;
                    var patPath = null;
                    var slashIdx = pat.indexOf('/');
                    if (slashIdx !== -1) {
                        patHost = pat.substring(0, slashIdx);
                        patPath = pat.substring(slashIdx);
                    }
                    if (!matchHost(currentHost, patHost)) return false;
                    if (!patPath || patPath === '/*' || patPath === '/') return true;
                    var targetPath = currentPath;
                    if (patPath.indexOf('?') !== -1) targetPath += currentSearch;
                    if (patPath.indexOf('#') !== -1) targetPath += currentHash;
                    var regStr = '^' + patPath.replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&').replace(/\\*/g, '.*') + '$';
                    try {
                        return new RegExp(regStr).test(targetPath);
                    } catch(e) {
                        return true;
                    }
                }
                var excludes = patterns.filter(function(p){ return p.indexOf('!') === 0; }).map(function(p){ return p.substring(1); });
                for (var i = 0; i < excludes.length; i++) {
                    if (matchUrl(currentUrl, excludes[i])) return false;
                }
                var includes = patterns.filter(function(p){ return p.indexOf('!') !== 0; });
                if (includes.length === 0) return true;
                for (var j = 0; j < includes.length; j++) {
                    if (matchUrl(currentUrl, includes[j])) return true;
                }
                return false;
            })()
            """
        }

        return """
        // \(identifierTag)
        (function() {
            var __simpleMatched = false;
            try {
                __simpleMatched = (\(matchCheckJS));
            } catch(e) {
                return;
            }
            if (!__simpleMatched) return;
            var __execScript = function(scriptId, bridgeToken, scriptName, scriptVersion, initialValues) {
                var values = initialValues || {};
                var bridge = window.__simple_gm_bridge__;
                var GM_info = {
                    scriptHandler: 'Tampermonkey',
                    version: '5.0.0',
                    script: { name: scriptName, version: scriptVersion }
                };
                var GM_addStyle = function(css) {
                    var style = document.createElement('style');
                    style.type = 'text/css';
                    style.appendChild(document.createTextNode(css));
                    (document.head || document.documentElement).appendChild(style);
                    return style;
                };
                var GM_log = function() {};
                var GM_openInTab = function(url) {
                    window.open(url, '_blank');
                };
                var GM_setClipboard = function(text) {
                    if (navigator.clipboard && navigator.clipboard.writeText) {
                        navigator.clipboard.writeText(String(text || ''));
                    }
                };
                var GM_notification = function() {};
                var GM_setValue = function(name, val) {
                    values[name] = val;
                    if (bridge) {
                        bridge.postValue(bridgeToken, {
                            action: 'setValue',
                            scriptId: scriptId,
                            name: name,
                            value: val
                        });
                    }
                };
                var GM_getValue = function(name, defaultValue) {
                    return (name in values) ? values[name] : defaultValue;
                };
                var GM_deleteValue = function(name) {
                    delete values[name];
                    if (bridge) {
                        bridge.postValue(bridgeToken, {
                            action: 'deleteValue',
                            scriptId: scriptId,
                            name: name
                        });
                    }
                };
                var GM_listValues = function() {
                    return Object.keys(values);
                };
                var GM_registerMenuCommand = function(caption, commandFunc) {
                    if (bridge) {
                        return bridge.registerMenu(bridgeToken, scriptId, caption, commandFunc);
                    }
                    return -1;
                };
                var GM_unregisterMenuCommand = function(id) {
                    if (bridge) {
                        bridge.unregisterMenu(bridgeToken, id);
                    }
                };
                var GM_cookie = bridge ? {
                    list: function(details, callback) {
                        return bridge.cookieOp(bridgeToken, scriptId, 'cookie_list', details, callback);
                    },
                    delete: function(details, callback) {
                        return bridge.cookieOp(bridgeToken, scriptId, 'cookie_delete', details, callback);
                    },
                    set: function(details, callback) {
                        return bridge.cookieOp(bridgeToken, scriptId, 'cookie_set', details, callback);
                    }
                } : undefined;
                var GM_xmlhttpRequest = function(opts) {
                    if (bridge) {
                        bridge.xhr(bridgeToken, scriptId, opts);
                    } else if (opts && opts.onerror) {
                        opts.onerror({ status: 0, statusText: 'Bridge unavailable', responseText: 'Bridge unavailable', response: null, responseHeaders: '', readyState: 4 });
                    }
                };
                var GM = {
                    info: GM_info,
                    cookie: GM_cookie,
                    getValue: function(k, d) { return Promise.resolve(GM_getValue(k, d)); },
                    setValue: function(k, v) { GM_setValue(k, v); return Promise.resolve(); },
                    deleteValue: function(k) { GM_deleteValue(k); return Promise.resolve(); },
                    listValues: function() { return Promise.resolve(GM_listValues()); },
                    xmlHttpRequest: function(opts) {
                        return new Promise(function(resolve, reject) {
                            var origOnload = opts.onload;
                            var origOnerror = opts.onerror;
                            opts.onload = function(res) {
                                if (origOnload) origOnload(res);
                                resolve(res);
                            };
                            opts.onerror = function(error) {
                                if (origOnerror) origOnerror(error);
                                reject(error);
                            };
                            GM_xmlhttpRequest(opts);
                        });
                    },
                    addStyle: GM_addStyle,
                    openInTab: GM_openInTab,
                    setClipboard: GM_setClipboard,
                    notification: GM_notification,
                    registerMenuCommand: function(c, f) { return Promise.resolve(GM_registerMenuCommand(c, f)); }
                };

                try {
                    \(escapedCode)
                } catch(e) {
                    try {
                        if (window.__simple_debug_probe__ && window.__simple_debug_probe__.active &&
                            window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.DebugBridge) {
                            var __sbErrMsg = (e && e.message) ? e.message : String(e);
                            window.webkit.messageHandlers.DebugBridge.postMessage({
                                kind: 'userscript',
                                level: 'error',
                                message: '[' + scriptName + '] ' + __sbErrMsg
                            });
                        }
                    } catch(_) {}
                }
            };

            var __runAt = \(runAtLiteral);
            var __ran = false;
            function __invokeOnce() {
                if (__ran) return;
                __ran = true;
                __execScript(\(scriptIdLiteral), \(bridgeTokenLiteral), \(scriptNameLiteral), \(scriptVersionLiteral), \(valuesJSON));
            }
            if (__runAt === 'document-start') {
                __invokeOnce();
            } else if (__runAt === 'document-body') {
                if (document.body) {
                    __invokeOnce();
                } else {
                    var __bodyObs = new MutationObserver(function() {
                        if (document.body) {
                            __bodyObs.disconnect();
                            __invokeOnce();
                        }
                    });
                    __bodyObs.observe(document.documentElement || document, { childList: true, subtree: true });
                    document.addEventListener('DOMContentLoaded', function() {
                        __bodyObs.disconnect();
                        __invokeOnce();
                    }, { once: true });
                }
            } else if (__runAt === 'document-end') {
                if (document.readyState !== 'loading') {
                    __invokeOnce();
                } else {
                    document.addEventListener('DOMContentLoaded', __invokeOnce, { once: true });
                }
            } else {
                if (document.readyState === 'complete') {
                    __invokeOnce();
                } else if (document.readyState === 'interactive') {
                    setTimeout(__invokeOnce, 0);
                } else {
                    document.addEventListener('DOMContentLoaded', function() {
                        setTimeout(__invokeOnce, 0);
                    }, { once: true });
                }
            }
        })();
        """
    }

    func applyDesktopViewAdaptationIfNeeded() {
        let selectedItem = UserAgentStore.shared.getSelectedItem()
        let isDesktop = selectedItem.category == .desktop || selectedItem.id == "default_mac"
        guard isDesktop else { return }

        let js = """
        (function() {
            try {
                var meta = document.querySelector('meta[name="viewport"]');
                if (!meta) {
                    meta = document.createElement('meta');
                    meta.name = 'viewport';
                    (document.head || document.documentElement).appendChild(meta);
                }
                var screenW = window.screen.width || 390;
                var targetW = 1024;
                var scale = (screenW / targetW).toFixed(2);
                meta.content = 'width=' + targetW + ', initial-scale=' + scale + ', minimum-scale=0.1, maximum-scale=5.0, user-scalable=yes';

                var styleId = '__desktop_overflow_fix__';
                if (!document.getElementById(styleId)) {
                    var style = document.createElement('style');
                    style.id = styleId;
                    style.type = 'text/css';
                    style.innerHTML = `
                        html { overflow-x: auto !important; }
                        body { max-width: 100% !important; overflow-x: auto !important; }
                        video, iframe, object, embed { max-width: 100% !important; }
                        .player-container, #player, .video-player, .html5-video-player { max-width: 100% !important; }
                    `;
                    (document.head || document.documentElement).appendChild(style);
                }
            } catch(e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func injectInlineVideoHelper() {
        let js = """
        (function() {
            try {
                if (window.__inline_video_helper_injected__) return;
                window.__inline_video_helper_injected__ = true;

                function fixInlineVideo(v) {
                    if (!v || v.__sb_inline_fixed__) return;
                    v.__sb_inline_fixed__ = true;
                    v.setAttribute('playsinline', 'true');
                    v.setAttribute('webkit-playsinline', 'true');
                    v.playsInline = true;
                    if (v.webkitSupportsPresentationMode && typeof v.webkitSetPresentationMode === 'function') {
                        if (v.webkitPresentationMode === 'fullscreen') {
                            v.webkitSetPresentationMode('inline');
                        }
                    }
                }

                var liveVideos = document.getElementsByTagName('video');
                var scheduled = false;
                function scanLiveVideos() {
                    scheduled = false;
                    var len = liveVideos.length;
                    for (var i = 0; i < len; i++) {
                        fixInlineVideo(liveVideos[i]);
                    }
                }

                scanLiveVideos();

                var observer = new MutationObserver(function() {
                    if (liveVideos.length === 0 || scheduled) return;
                    scheduled = true;
                    setTimeout(scanLiveVideos, 120);
                });

                var root = document.documentElement || document.body;
                if (root) {
                    observer.observe(root, {
                        childList: true,
                        subtree: true
                    });
                }
            } catch(e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func extractHighResFaviconIfNeeded() {
        guard let currentHost = url?.host, !currentHost.isEmpty else { return }

        let js = """
        (function() {
            try {
                var links = document.querySelectorAll("link[rel*='icon'], link[rel*='apple-touch-icon']");
                var bestHref = null;
                var bestScore = -1;

                for (var i = 0; i < links.length; i++) {
                    var el = links[i];
                    var rel = (el.getAttribute('rel') || '').toLowerCase();
                    var href = el.href;
                    if (!href) continue;

                    var score = 0;
                    if (rel.indexOf('apple-touch-icon') !== -1) {
                        score += 1000;
                    }
                    var sizes = el.getAttribute('sizes') || '';
                    var match = sizes.match(/(\\d+)x(\\d+)/i);
                    if (match) {
                        score += parseInt(match[1], 10);
                    } else if (rel.indexOf('icon') !== -1) {
                        score += 50;
                    }

                    if (score > bestScore) {
                        bestScore = score;
                        bestHref = href;
                    }
                }
                if (!bestHref) {
                    bestHref = window.location.origin + '/favicon.ico';
                }
                return bestHref;
            } catch(e) {
                return window.location.origin + '/favicon.ico';
            }
        })();
        """

        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self else { return }
            let httpsScheme = "https:" + String(repeating: "/", count: 2)
            let iconURLString = (result as? String) ?? "\(httpsScheme)\(currentHost)/favicon.ico"
            guard let iconURL = URL(string: iconURLString) else { return }

            var req = URLRequest(url: iconURL, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 4.0)
            req.setValue(self.webView.customUserAgent ?? UserAgentStore.shared.getSelectedUA(), forHTTPHeaderField: "User-Agent")

            URLSession.shared.dataTask(with: req) { data, response, _ in
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let data = data, data.count > 100,
                   let img = UIImage(data: data), img.size.width >= 16 {
                    FaviconLoader.shared.saveHighResIcon(data: data, for: currentHost)
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: NSNotification.Name("FaviconUpdatedNotification"), object: currentHost)
                    }
                }
            }.resume()
        }
    }

    func injectAndRunUserScripts() {
        applyDesktopViewAdaptationIfNeeded()
        injectInlineVideoHelper()

        let currentUrlStr = url?.absoluteString ?? webView.url?.absoluteString ?? ""
        guard !currentUrlStr.isEmpty, currentUrlStr != "about:blank" else { return }

        let currentHost = url?.host ?? webView.url?.host
        guard Self.shouldAllowUserScripts(forHost: currentHost) else { return }

        let candidates = UserScriptStore.shared.loadScripts().filter {
            ($0.runAt?.lowercased() ?? "document-idle") != "document-start"
        }
        var matchingScripts: [UserScript] = []
        for script in candidates {
            guard script.isEnabled, !injectedRuntimeScriptIDs.contains(script.id) else {
                continue
            }
            if UserScriptStore.shared.isScriptMatching(script: script, urlString: currentUrlStr) {
                matchingScripts.append(script)
            }
        }

        guard !matchingScripts.isEmpty else { return }

        let polyfillJS = Self.makeCoreGMPolyfillScriptSource(bridgeToken: gmBridgeToken)
        webView.evaluateJavaScript(polyfillJS, completionHandler: nil)

        for script in matchingScripts {
            injectedRuntimeScriptIDs.insert(script.id)
            let wrappedJS = wrapUserScriptForInjection(script: script, identifierTag: "__userscript_rt_\(script.id)__")
            webView.evaluateJavaScript(wrappedJS, completionHandler: nil)
        }
    }

    func ensureCosmeticRulesAppliedOnCurrentPage() {
        guard !isOnHome, !isDisplayingFailurePage, !isDormantRestoreTab else { return }
        guard let currentURL = webView.url ?? url,
              let scheme = currentURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = currentURL.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return
        }
        guard AdBlockManager.shared.shouldBlock(for: host) else { return }

        let targetWebView = webView
        let checkJS = """
        (function() {
            var h = (location.hostname || '').toLowerCase();
            if (!h) return 'skip';
            var c = window.__sb_ab_core__;
            if (!c) return 'need_all';
            if (typeof c.ensureStyleAttached === 'function') c.ensureStyleAttached();
            if (!c.styleElement || !c.styleElement.isConnected) return 'need_all';
            if (window.__sb_ab_host_rules_host__ !== h) return 'need_host';
            return 'ok';
        })();
        """

        targetWebView.evaluateJavaScript(checkJS) { [weak self, weak targetWebView] result, _ in
            guard let self = self,
                  let targetWebView = targetWebView,
                  self.webView === targetWebView,
                  !self.isOnHome,
                  !self.isDisplayingFailurePage,
                  let status = result as? String else {
                return
            }
            guard status == "need_all" || status == "need_host" else { return }
            let liveHost = (targetWebView.url?.host ?? host).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !liveHost.isEmpty, AdBlockManager.shared.shouldBlock(for: liveHost) else { return }

            if status == "need_all" {
                if let scriptSource = AdBlockManager.shared.runtimeCosmeticScriptSource(for: liveHost, includeGeneric: true) {
                    PerformanceDebugManager.shared.recordEvent(
                        category: "adblock",
                        level: "info",
                        message: "补注全量样式拦截规则: \(liveHost)"
                    )
                    targetWebView.evaluateJavaScript(scriptSource, completionHandler: nil)
                }
            } else {
                if let hostSource = AdBlockManager.shared.runtimeCosmeticScriptSource(for: liveHost, includeGeneric: false) {
                    PerformanceDebugManager.shared.recordEvent(
                        category: "adblock",
                        level: "info",
                        message: "补注站点样式拦截规则: \(liveHost)"
                    )
                    targetWebView.evaluateJavaScript(hostSource, completionHandler: nil)
                } else {
                    let hostLiteral = self.javascriptStringLiteral(liveHost)
                    targetWebView.evaluateJavaScript("window.__sb_ab_host_rules_host__ = \(hostLiteral);", completionHandler: nil)
                }
            }
        }
    }

    func reloadUserScripts() {
        hasInjectedScriptsForCurrentPage = false
        injectedRuntimeScriptIDs.removeAll()
        registeredCommands.removeAll()
        externalFrameMedia.clear()
        rebuildUserContentScripts(force: true)
        webView.reload()
    }
}
