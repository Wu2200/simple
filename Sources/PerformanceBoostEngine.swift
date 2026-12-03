import UIKit
import WebKit

struct PerformanceBoostConfig: Codable, Equatable {
    var isGlobalEnabled: Bool
    var alwaysApplyCompatibilityPolyfills: Bool
    var throttleFramesAndTimers: Bool
    var blockTelemetryRequests: Bool
    var skipGenericAdBlockCSS: Bool
    var pauseUserScriptsOnBoostedSites: Bool
    var suspendBackgroundTabs: Bool

    static func defaultConfig() -> PerformanceBoostConfig {
        PerformanceBoostConfig(
            isGlobalEnabled: false,
            alwaysApplyCompatibilityPolyfills: true,
            throttleFramesAndTimers: true,
            blockTelemetryRequests: true,
            skipGenericAdBlockCSS: true,
            pauseUserScriptsOnBoostedSites: false,
            suspendBackgroundTabs: true
        )
    }

    init(
        isGlobalEnabled: Bool,
        alwaysApplyCompatibilityPolyfills: Bool,
        throttleFramesAndTimers: Bool,
        blockTelemetryRequests: Bool,
        skipGenericAdBlockCSS: Bool,
        pauseUserScriptsOnBoostedSites: Bool,
        suspendBackgroundTabs: Bool = true
    ) {
        self.isGlobalEnabled = isGlobalEnabled
        self.alwaysApplyCompatibilityPolyfills = alwaysApplyCompatibilityPolyfills
        self.throttleFramesAndTimers = throttleFramesAndTimers
        self.blockTelemetryRequests = blockTelemetryRequests
        self.skipGenericAdBlockCSS = skipGenericAdBlockCSS
        self.pauseUserScriptsOnBoostedSites = pauseUserScriptsOnBoostedSites
        self.suspendBackgroundTabs = suspendBackgroundTabs
    }

    init(from decoder: Decoder) throws {
        let defaults = Self.defaultConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isGlobalEnabled = try c.decodeIfPresent(Bool.self, forKey: .isGlobalEnabled) ?? defaults.isGlobalEnabled
        self.alwaysApplyCompatibilityPolyfills = try c.decodeIfPresent(Bool.self, forKey: .alwaysApplyCompatibilityPolyfills) ?? defaults.alwaysApplyCompatibilityPolyfills
        self.throttleFramesAndTimers = try c.decodeIfPresent(Bool.self, forKey: .throttleFramesAndTimers) ?? defaults.throttleFramesAndTimers
        self.blockTelemetryRequests = try c.decodeIfPresent(Bool.self, forKey: .blockTelemetryRequests) ?? defaults.blockTelemetryRequests
        self.skipGenericAdBlockCSS = try c.decodeIfPresent(Bool.self, forKey: .skipGenericAdBlockCSS) ?? defaults.skipGenericAdBlockCSS
        self.pauseUserScriptsOnBoostedSites = try c.decodeIfPresent(Bool.self, forKey: .pauseUserScriptsOnBoostedSites) ?? defaults.pauseUserScriptsOnBoostedSites
        self.suspendBackgroundTabs = try c.decodeIfPresent(Bool.self, forKey: .suspendBackgroundTabs) ?? defaults.suspendBackgroundTabs
    }
}

final class PerformanceBoostManager {
    static let shared = PerformanceBoostManager()
    static let didUpdateNotification = NSNotification.Name("PerformanceBoostManagerDidUpdateNotification")
    static let domainSettingKey = "performanceBoost"

    private let configKey = "simple_perf_boost_config_v1"
    private let stateLock = NSLock()
    private var cachedConfig: PerformanceBoostConfig
    private var cachedBoostScriptSignature: String?
    private var cachedBoostScript: WKUserScript?

    private static let cachedCompatibilityScript: WKUserScript = {
        WKUserScript(
            source: compatibilityPolyfillScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(PerformanceBoostConfig.self, from: data) {
            cachedConfig = decoded
        } else {
            cachedConfig = PerformanceBoostConfig.defaultConfig()
        }
    }

    var config: PerformanceBoostConfig {
        get {
            stateLock.lock()
            let value = cachedConfig
            stateLock.unlock()
            return value
        }
        set {
            stateLock.lock()
            cachedConfig = newValue
            cachedBoostScriptSignature = nil
            cachedBoostScript = nil
            stateLock.unlock()
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: configKey)
            }
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
        }
    }

    var isGlobalEnabled: Bool {
        get { config.isGlobalEnabled }
        set {
            var updated = config
            updated.isGlobalEnabled = newValue
            config = updated
        }
    }

    func normalizedHost(_ host: String?) -> String? {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    func isEnabled(forHost host: String?) -> Bool {
        if let cleanHost = normalizedHost(host) {
            if let explicit = DomainSettingsStore.shared.optionalBool(domain: cleanHost, setting: Self.domainSettingKey) {
                return explicit
            }
            let root = DomainRelationEngine.rootDomain(of: cleanHost)
            if !root.isEmpty && root != cleanHost,
               let rootExplicit = DomainSettingsStore.shared.optionalBool(domain: root, setting: Self.domainSettingKey) {
                return rootExplicit
            }
        }
        return config.isGlobalEnabled
    }

    func setEnabled(_ enabled: Bool, forHost host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        DomainSettingsStore.shared.setBool(domain: cleanHost, setting: Self.domainSettingKey, value: enabled)
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: ["host": cleanHost])
    }

    func clearHostOverride(forHost host: String) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty else { return }
        DomainSettingsStore.shared.removeSetting(domain: cleanHost, setting: Self.domainSettingKey)
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil, userInfo: ["host": cleanHost])
    }

    func shouldIncludeGenericAdBlockCSS(forHost host: String?) -> Bool {
        let cfg = config
        if isEnabled(forHost: host) && cfg.skipGenericAdBlockCSS {
            return false
        }
        return true
    }

    func shouldAllowUserScripts(forHost host: String?) -> Bool {
        if let cleanHost = normalizedHost(host) {
            if !DomainSettingsStore.shared.getBool(domain: cleanHost, setting: "userScripts", defaultVal: true) {
                return false
            }
        }
        let cfg = config
        if isEnabled(forHost: host) && cfg.pauseUserScriptsOnBoostedSites {
            return false
        }
        return true
    }

    func boostSignature(forHost host: String?) -> String {
        let cfg = config
        let boosted = isEnabled(forHost: host)
        let polyfill = cfg.alwaysApplyCompatibilityPolyfills || boosted
        return "\(polyfill ? 1 : 0)|\(boosted ? 1 : 0)|\(cfg.throttleFramesAndTimers ? 1 : 0)|\(cfg.blockTelemetryRequests ? 1 : 0)|\(cfg.skipGenericAdBlockCSS ? 1 : 0)|\(cfg.pauseUserScriptsOnBoostedSites ? 1 : 0)"
    }

    func activeUserScripts(forHost host: String?) -> [WKUserScript] {
        let cfg = config
        let boosted = isEnabled(forHost: host)
        var result: [WKUserScript] = []

        if cfg.alwaysApplyCompatibilityPolyfills || boosted {
            result.append(Self.cachedCompatibilityScript)
        }

        if boosted {
            let sig = "\(cfg.throttleFramesAndTimers ? 1 : 0)|\(cfg.blockTelemetryRequests ? 1 : 0)"
            stateLock.lock()
            if cachedBoostScriptSignature == sig, let cached = cachedBoostScript {
                stateLock.unlock()
                result.append(cached)
            } else {
                stateLock.unlock()
                let source = Self.makePerformanceBoostScriptSource(
                    throttleFramesAndTimers: cfg.throttleFramesAndTimers,
                    blockTelemetryRequests: cfg.blockTelemetryRequests
                )
                let script = WKUserScript(
                    source: source,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false
                )
                stateLock.lock()
                cachedBoostScriptSignature = sig
                cachedBoostScript = script
                stateLock.unlock()
                result.append(script)
            }
        }

        return result
    }

    static func isTelemetryURL(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL),
              let host = url.host?.lowercased() else {
            return false
        }
        let path = url.path.lowercased()

        let blockedPathPrefixes = [
            "/mp/track",
            "/mp/engage",
            "/mp/decide",
            "/ces/v1/t",
            "/backend-api/lat/r",
            "/v1/rgstr"
        ]
        for prefix in blockedPathPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return true
            }
        }

        if (host == "www.google.com" || host == "google.com") &&
            (path.hasPrefix("/ccm/collect") || path.hasPrefix("/rmkt/collect")) {
            return true
        }

        let blockedHosts = [
            "google-analytics.com",
            "analytics.google.com",
            "googletagmanager.com",
            "doubleclick.net",
            "sentry.io",
            "browser-intake-datadoghq.com",
            "api.segment.io",
            "cdn.segment.com",
            "statsigapi.net",
            "ab.chatgpt.com",
            "api-js.mixpanel.com",
            "api.mixpanel.com",
            "heapanalytics.com",
            "hotjar.com",
            "clarity.ms",
            "fullstory.com",
            "amplitude.com",
            "ads.linkedin.com",
            "alb.reddit.com",
            "static.ads-twitter.com",
            "tags.srv.stackadapt.com",
            "analytics.tiktok.com",
            "cdn.cookielaw.org"
        ]
        for blocked in blockedHosts {
            if host == blocked || host.hasSuffix("." + blocked) {
                return true
            }
        }
        return false
    }

    static let compatibilityPolyfillScriptSource: String = """
    (function() {
        if (window.__simple_compat_polyfilled__) return;
        window.__simple_compat_polyfilled__ = true;
        var applied = [];

        try {
            if (typeof Promise === 'function' && typeof Promise.withResolvers !== 'function') {
                Promise.withResolvers = function() {
                    var resolve, reject;
                    var promise = new Promise(function(res, rej) {
                        resolve = res;
                        reject = rej;
                    });
                    return { promise: promise, resolve: resolve, reject: reject };
                };
                applied.push('Promise.withResolvers');
            }
        } catch (e) {}

        try {
            if (typeof Object.groupBy !== 'function') {
                Object.groupBy = function(items, callbackFn) {
                    var result = Object.create(null);
                    var i = 0;
                    for (var item of items) {
                        var key = callbackFn(item, i++);
                        if (!Object.prototype.hasOwnProperty.call(result, key)) {
                            result[key] = [];
                        }
                        result[key].push(item);
                    }
                    return result;
                };
                applied.push('Object.groupBy');
            }
        } catch (e) {}

        try {
            if (typeof Map === 'function' && typeof Map.groupBy !== 'function') {
                Map.groupBy = function(items, callbackFn) {
                    var result = new Map();
                    var i = 0;
                    for (var item of items) {
                        var key = callbackFn(item, i++);
                        var list = result.get(key);
                        if (!list) {
                            list = [];
                            result.set(key, list);
                        }
                        list.push(item);
                    }
                    return result;
                };
                applied.push('Map.groupBy');
            }
        } catch (e) {}

        try {
            if (typeof AbortSignal === 'function' && typeof AbortSignal.any !== 'function') {
                AbortSignal.any = function(signals) {
                    var controller = new AbortController();
                    var list = Array.from(signals || []);
                    for (var i = 0; i < list.length; i++) {
                        if (list[i] && list[i].aborted) {
                            controller.abort(list[i].reason);
                            return controller.signal;
                        }
                    }
                    var onAbort = function(ev) {
                        var src = ev && ev.target ? ev.target : null;
                        for (var j = 0; j < list.length; j++) {
                            if (list[j]) {
                                list[j].removeEventListener('abort', onAbort);
                            }
                        }
                        controller.abort(src ? src.reason : undefined);
                    };
                    for (var k = 0; k < list.length; k++) {
                        if (list[k]) {
                            list[k].addEventListener('abort', onAbort, { once: true });
                        }
                    }
                    return controller.signal;
                };
                applied.push('AbortSignal.any');
            }
        } catch (e) {}

        try {
            if (typeof URL === 'function' && typeof URL.canParse !== 'function') {
                URL.canParse = function(url, base) {
                    try {
                        new URL(url, base);
                        return true;
                    } catch (_) {
                        return false;
                    }
                };
                applied.push('URL.canParse');
            }
            if (typeof URL === 'function' && typeof URL.parse !== 'function') {
                URL.parse = function(url, base) {
                    try {
                        return new URL(url, base);
                    } catch (_) {
                        return null;
                    }
                };
                applied.push('URL.parse');
            }
        } catch (e) {}

        try {
            if (typeof Element === 'function' && Element.prototype && typeof Element.prototype.checkVisibility !== 'function') {
                Element.prototype.checkVisibility = function(options) {
                    if (!this.isConnected) return false;
                    var checkOpacity = !!(options && (options.checkOpacity || options.opacityProperty));
                    var checkVisibilityCSS = !!(options && (options.checkVisibilityCSS || options.visibilityProperty));
                    var cur = this;
                    while (cur && cur.nodeType === 1) {
                        var cs = window.getComputedStyle(cur);
                        if (!cs || cs.display === 'none') return false;
                        if (checkOpacity && parseFloat(cs.opacity) === 0) return false;
                        if (checkVisibilityCSS && (cs.visibility === 'hidden' || cs.visibility === 'collapse')) return false;
                        cur = cur.parentElement;
                    }
                    return true;
                };
                applied.push('Element.checkVisibility');
            }
        } catch (e) {}

        try {
            if (typeof Set === 'function' && Set.prototype) {
                if (typeof Set.prototype.union !== 'function') {
                    Set.prototype.union = function(other) {
                        var out = new Set(this);
                        for (var v of other) out.add(v);
                        return out;
                    };
                    applied.push('Set.methods');
                }
                if (typeof Set.prototype.intersection !== 'function') {
                    Set.prototype.intersection = function(other) {
                        var out = new Set();
                        var otherSet = other instanceof Set ? other : new Set(other);
                        for (var v of this) {
                            if (otherSet.has(v)) out.add(v);
                        }
                        return out;
                    };
                }
                if (typeof Set.prototype.difference !== 'function') {
                    Set.prototype.difference = function(other) {
                        var out = new Set(this);
                        for (var v of other) out.delete(v);
                        return out;
                    };
                }
                if (typeof Set.prototype.symmetricDifference !== 'function') {
                    Set.prototype.symmetricDifference = function(other) {
                        var out = new Set(this);
                        for (var v of other) {
                            if (out.has(v)) out.delete(v);
                            else out.add(v);
                        }
                        return out;
                    };
                }
                if (typeof Set.prototype.isSubsetOf !== 'function') {
                    Set.prototype.isSubsetOf = function(other) {
                        var otherSet = other instanceof Set ? other : new Set(other);
                        for (var v of this) {
                            if (!otherSet.has(v)) return false;
                        }
                        return true;
                    };
                }
                if (typeof Set.prototype.isSupersetOf !== 'function') {
                    Set.prototype.isSupersetOf = function(other) {
                        for (var v of other) {
                            if (!this.has(v)) return false;
                        }
                        return true;
                    };
                }
                if (typeof Set.prototype.isDisjointFrom !== 'function') {
                    Set.prototype.isDisjointFrom = function(other) {
                        for (var v of other) {
                            if (this.has(v)) return false;
                        }
                        return true;
                    };
                }
            }
        } catch (e) {}

        try {
            if (typeof window.requestIdleCallback !== 'function') {
                window.requestIdleCallback = function(cb, opts) {
                    var start = Date.now();
                    var delay = (opts && typeof opts.timeout === 'number') ? Math.min(opts.timeout, 50) : 24;
                    return setTimeout(function() {
                        cb({
                            didTimeout: false,
                            timeRemaining: function() {
                                return Math.max(0, 12 - (Date.now() - start));
                            }
                        });
                    }, delay);
                };
                window.cancelIdleCallback = function(id) {
                    clearTimeout(id);
                };
                applied.push('requestIdleCallback');
            }
        } catch (e) {}

        try {
            if (typeof ReadableStream === 'function' && ReadableStream.prototype && typeof ReadableStream.prototype[Symbol.asyncIterator] !== 'function') {
                ReadableStream.prototype[Symbol.asyncIterator] = function() {
                    var reader = this.getReader();
                    return {
                        next: function() { return reader.read(); },
                        return: function() {
                            try { reader.releaseLock(); } catch (_) {}
                            return Promise.resolve({ done: true, value: undefined });
                        },
                        [Symbol.asyncIterator]: function() { return this; }
                    };
                };
                applied.push('ReadableStream.asyncIterator');
            }
        } catch (e) {}

        try {
            if (typeof ArrayBuffer === 'function' && ArrayBuffer.prototype && typeof ArrayBuffer.prototype.transfer !== 'function') {
                ArrayBuffer.prototype.transfer = function(newByteLength) {
                    var len = newByteLength === undefined ? this.byteLength : Math.max(0, Number(newByteLength) || 0);
                    var next = new ArrayBuffer(len);
                    var copyLen = Math.min(this.byteLength, len);
                    new Uint8Array(next, 0, copyLen).set(new Uint8Array(this, 0, copyLen));
                    return next;
                };
                applied.push('ArrayBuffer.transfer');
            }
        } catch (e) {}

        try {
            if (typeof RegExp === 'function' && typeof RegExp.escape !== 'function') {
                RegExp.escape = function(str) {
                    return String(str).replace(/[\\\\^$.*+?()[\\]{}|]/g, '\\\\$&');
                };
                applied.push('RegExp.escape');
            }
        } catch (e) {}

        try {
            if (typeof Promise === 'function' && typeof Promise.try !== 'function') {
                Promise.try = function(fn) {
                    var args = Array.prototype.slice.call(arguments, 1);
                    return new Promise(function(resolve) {
                        resolve(fn.apply(undefined, args));
                    });
                };
                applied.push('Promise.try');
            }
        } catch (e) {}

        try {
            if (typeof URLSearchParams === 'function' && URLSearchParams.prototype && !('size' in URLSearchParams.prototype)) {
                Object.defineProperty(URLSearchParams.prototype, 'size', {
                    get: function() {
                        var count = 0;
                        this.forEach(function() { count++; });
                        return count;
                    },
                    configurable: true
                });
                applied.push('URLSearchParams.size');
            }
        } catch (e) {}

        try {
            if (typeof Error === 'function' && typeof Error.isError !== 'function') {
                Error.isError = function(val) {
                    return val instanceof Error || Object.prototype.toString.call(val) === '[object Error]';
                };
                applied.push('Error.isError');
            }
        } catch (e) {}

        window.__simple_compat_applied__ = applied;
    })();
    """

    static func makePerformanceBoostScriptSource(
        throttleFramesAndTimers: Bool,
        blockTelemetryRequests: Bool
    ) -> String {
        let throttleFlag = throttleFramesAndTimers ? "true" : "false"
        let telemetryFlag = blockTelemetryRequests ? "true" : "false"

        return """
        (function() {
            if (window.__simple_perf_boost__) return;
            var boostState = {
                active: true,
                throttleFramesAndTimers: \(throttleFlag),
                blockTelemetryRequests: \(telemetryFlag),
                blockedTelemetryCount: 0,
                throttledRafDrops: 0,
                throttledResizeBatches: 0
            };
            window.__simple_perf_boost__ = boostState;

            if (!window.__simple_native_raf__ && typeof window.requestAnimationFrame === 'function') {
                window.__simple_native_raf__ = window.requestAnimationFrame.bind(window);
            }
            if (!window.__simple_native_caf__ && typeof window.cancelAnimationFrame === 'function') {
                window.__simple_native_caf__ = window.cancelAnimationFrame.bind(window);
            }

            if (boostState.blockTelemetryRequests) {
                var blockedPathPrefixes = [
                    '/mp/track',
                    '/mp/engage',
                    '/mp/decide',
                    '/ces/v1/t',
                    '/backend-api/lat/r',
                    '/v1/rgstr'
                ];
                var blockedHosts = [
                    'google-analytics.com',
                    'analytics.google.com',
                    'googletagmanager.com',
                    'doubleclick.net',
                    'sentry.io',
                    'browser-intake-datadoghq.com',
                    'api.segment.io',
                    'cdn.segment.com',
                    'statsigapi.net',
                    'ab.chatgpt.com',
                    'api-js.mixpanel.com',
                    'api.mixpanel.com',
                    'heapanalytics.com',
                    'hotjar.com',
                    'clarity.ms',
                    'fullstory.com',
                    'amplitude.com',
                    'ads.linkedin.com',
                    'alb.reddit.com',
                    'static.ads-twitter.com',
                    'tags.srv.stackadapt.com',
                    'analytics.tiktok.com',
                    'cdn.cookielaw.org'
                ];

                var isTelemetryUrl = function(raw) {
                    if (!raw || typeof raw !== 'string') return false;
                    try {
                        var u = new URL(raw, location.href);
                        var host = (u.hostname || '').toLowerCase();
                        var path = (u.pathname || '').toLowerCase();
                        for (var i = 0; i < blockedPathPrefixes.length; i++) {
                            var p = blockedPathPrefixes[i];
                            if (path === p || path.indexOf(p + '/') === 0) return true;
                        }
                        if ((host === 'www.google.com' || host === 'google.com') &&
                            (path.indexOf('/ccm/collect') === 0 || path.indexOf('/rmkt/collect') === 0)) {
                            return true;
                        }
                        for (var j = 0; j < blockedHosts.length; j++) {
                            var bh = blockedHosts[j];
                            if (host === bh || host.endsWith('.' + bh)) return true;
                        }
                    } catch (e) {}
                    return false;
                };

                try {
                    if (typeof window.fetch === 'function') {
                        var origFetch = window.fetch;
                        window.fetch = function(input, init) {
                            var reqUrl = typeof input === 'string' ? input : (input && input.url ? input.url : '');
                            if (isTelemetryUrl(reqUrl)) {
                                boostState.blockedTelemetryCount++;
                                return Promise.resolve(new Response(null, { status: 204, statusText: 'No Content' }));
                            }
                            return origFetch.apply(this, arguments);
                        };
                    }
                } catch (e) {}

                try {
                    if (window.XMLHttpRequest && window.XMLHttpRequest.prototype) {
                        var origOpen = XMLHttpRequest.prototype.open;
                        var origSend = XMLHttpRequest.prototype.send;
                        XMLHttpRequest.prototype.open = function(method, url) {
                            this.__sb_boost_block = isTelemetryUrl(url ? String(url) : '');
                            return origOpen.apply(this, arguments);
                        };
                        XMLHttpRequest.prototype.send = function() {
                            if (this.__sb_boost_block) {
                                boostState.blockedTelemetryCount++;
                                var xhr = this;
                                setTimeout(function() {
                                    try {
                                        Object.defineProperty(xhr, 'readyState', { value: 4, configurable: true });
                                        Object.defineProperty(xhr, 'status', { value: 200, configurable: true });
                                        Object.defineProperty(xhr, 'statusText', { value: 'OK', configurable: true });
                                        Object.defineProperty(xhr, 'responseText', { value: '1', configurable: true });
                                        Object.defineProperty(xhr, 'response', { value: '1', configurable: true });
                                        if (typeof xhr.onreadystatechange === 'function') xhr.onreadystatechange();
                                        xhr.dispatchEvent(new Event('readystatechange'));
                                        if (typeof xhr.onload === 'function') xhr.onload();
                                        xhr.dispatchEvent(new Event('load'));
                                        if (typeof xhr.onloadend === 'function') xhr.onloadend();
                                        xhr.dispatchEvent(new Event('loadend'));
                                    } catch (_) {}
                                }, 0);
                                return;
                            }
                            return origSend.apply(this, arguments);
                        };
                    }
                } catch (e) {}

                try {
                    if (navigator && typeof navigator.sendBeacon === 'function') {
                        var origBeacon = navigator.sendBeacon.bind(navigator);
                        navigator.sendBeacon = function(url, data) {
                            if (isTelemetryUrl(url ? String(url) : '')) {
                                boostState.blockedTelemetryCount++;
                                return true;
                            }
                            return origBeacon(url, data);
                        };
                    }
                } catch (e) {}
            }

            if (boostState.throttleFramesAndTimers) {
                var lastTouchTs = 0;
                var lastBurstTs = 0;
                var isTouching = false;
                var markTouchActive = function() {
                    isTouching = true;
                    lastTouchTs = performance.now();
                };
                var markTouchEnded = function() {
                    isTouching = false;
                    lastTouchTs = performance.now();
                };
                window.addEventListener('touchstart', markTouchActive, { capture: true, passive: true });
                window.addEventListener('touchmove', markTouchActive, { capture: true, passive: true });
                window.addEventListener('touchend', markTouchEnded, { capture: true, passive: true });
                window.addEventListener('touchcancel', markTouchEnded, { capture: true, passive: true });

                var isScrollBusy = function() {
                    return isTouching || (performance.now() - lastTouchTs < 220);
                };

                var isLoadBusy = function() {
                    return isScrollBusy() || (performance.now() - lastBurstTs < 400);
                };

                try {
                    var origScrollIntoView = Element.prototype.scrollIntoView;
                    if (typeof origScrollIntoView === 'function') {
                        Element.prototype.scrollIntoView = function(arg) {
                            if (isScrollBusy()) return;
                            if (arg && typeof arg === 'object' && arg.behavior === 'smooth') {
                                var copy = Object.assign({}, arg, { behavior: 'auto' });
                                return origScrollIntoView.call(this, copy);
                            }
                            return origScrollIntoView.apply(this, arguments);
                        };
                    }
                } catch (e) {}

                try {
                    var origWinScrollTo = window.scrollTo;
                    if (typeof origWinScrollTo === 'function') {
                        window.scrollTo = function(arg) {
                            if (arg && typeof arg === 'object' && arg.behavior === 'smooth') {
                                return origWinScrollTo.call(this, Object.assign({}, arg, { behavior: 'auto' }));
                            }
                            return origWinScrollTo.apply(this, arguments);
                        };
                    }
                    var origElScrollTo = Element.prototype.scrollTo;
                    if (typeof origElScrollTo === 'function') {
                        Element.prototype.scrollTo = function(arg) {
                            if (arg && typeof arg === 'object' && arg.behavior === 'smooth') {
                                return origElScrollTo.call(this, Object.assign({}, arg, { behavior: 'auto' }));
                            }
                            return origElScrollTo.apply(this, arguments);
                        };
                    }
                } catch (e) {}

                try {
                    var nativeRAF = window.__simple_native_raf__;
                    if (typeof nativeRAF === 'function') {
                        var nextId = 1;
                        var queue = new Map();
                        var scheduled = false;
                        var lastRunTs = 0;

                        var flushQueue = function(ts) {
                            scheduled = false;
                            if (isLoadBusy() && lastRunTs > 0 && (ts - lastRunTs) < 33) {
                                boostState.throttledRafDrops++;
                                if (queue.size > 0 && !scheduled) {
                                    scheduled = true;
                                    nativeRAF(flushQueue);
                                }
                                return;
                            }
                            lastRunTs = ts;
                            var batch = Array.from(queue.values());
                            queue.clear();
                            var runStart = performance.now();
                            for (var i = 0; i < batch.length; i++) {
                                try {
                                    batch[i](ts);
                                } catch (err) {
                                    setTimeout(function(e) { throw e; }, 0, err);
                                }
                            }
                            if ((performance.now() - runStart) > 22) {
                                lastBurstTs = performance.now();
                            }
                        };

                        window.requestAnimationFrame = function(cb) {
                            if (typeof cb !== 'function') return 0;
                            var id = nextId++;
                            queue.set(id, cb);
                            if (!scheduled) {
                                scheduled = true;
                                nativeRAF(flushQueue);
                            }
                            return id;
                        };
                        window.cancelAnimationFrame = function(id) {
                            queue.delete(id);
                        };
                    }
                } catch (e) {}

                try {
                    var origSetInterval = window.setInterval;
                    if (typeof origSetInterval === 'function') {
                        window.setInterval = function(handler, delay) {
                            var d = Number(delay) || 0;
                            if (d < 32) d = 32;
                            var rest = Array.prototype.slice.call(arguments, 2);
                            if (typeof handler === 'function') {
                                var wrapped = function() {
                                    if (document.hidden) return;
                                    return handler.apply(this, rest);
                                };
                                return origSetInterval.call(window, wrapped, d);
                            }
                            return origSetInterval.apply(window, arguments);
                        };
                    }
                } catch (e) {}

                try {
                    if (typeof Proxy === 'function' && typeof window.ResizeObserver === 'function') {
                        var OrigRO = window.ResizeObserver;
                        window.ResizeObserver = new Proxy(OrigRO, {
                            construct: function(target, args, newTarget) {
                                var callback = args && args[0];
                                if (typeof callback !== 'function') {
                                    return Reflect.construct(target, args, newTarget);
                                }
                                var pendingEntries = new Map();
                                var timer = null;
                                var roRef = null;
                                var flush = function() {
                                    timer = null;
                                    if (pendingEntries.size === 0) return;
                                    var list = Array.from(pendingEntries.values());
                                    pendingEntries.clear();
                                    try {
                                        callback(list, roRef);
                                    } catch (_) {}
                                };
                                var wrappedCallback = function(entries) {
                                    lastBurstTs = performance.now();
                                    for (var i = 0; i < entries.length; i++) {
                                        pendingEntries.set(entries[i].target, entries[i]);
                                    }
                                    if (timer === null) {
                                        boostState.throttledResizeBatches++;
                                        var waitMs = isScrollBusy() ? 120 : 50;
                                        timer = setTimeout(flush, waitMs);
                                    }
                                };
                                roRef = Reflect.construct(target, [wrappedCallback], newTarget);
                                return roRef;
                            }
                        });
                    }
                } catch (e) {}
            }
        })();
        """
    }
}

final class PerformanceBoostSettingsViewController: UITableViewController {
    var onSettingsChanged: (() -> Void)?

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "极速优化"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: self,
            action: #selector(handleDone)
        )
    }

    @objc private func handleDone() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return section == 0 ? "全局模式" : "优化策略"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? 1 : 6
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.numberOfLines = 0

        let toggle = UISwitch()
        toggle.addTarget(self, action: #selector(handleSwitchChanged(_:)), for: .valueChanged)

        let cfg = PerformanceBoostManager.shared.config

        if indexPath.section == 0 {
            cell.textLabel?.text = "全局极速优化"
            cell.detailTextLabel?.text = "默认对所有网页启用强力性能优化"
            toggle.tag = 101
            toggle.isOn = cfg.isGlobalEnabled
            cell.accessoryView = toggle
            return cell
        }

        switch indexPath.row {
        case 0:
            cell.textLabel?.text = "老系统接口兼容补丁"
            cell.detailTextLabel?.text = "补齐现代网页所需接口，减少旧版内核报错卡顿"
            toggle.tag = 200
            toggle.isOn = cfg.alwaysApplyCompatibilityPolyfills
        case 1:
            cell.textLabel?.text = "帧率与回调限流"
            cell.detailTextLabel?.text = "仅在滑动或高频刷新时节流回调，不破坏页面显示"
            toggle.tag = 202
            toggle.isOn = cfg.throttleFramesAndTimers
        case 2:
            cell.textLabel?.text = "阻断高耗时遥测请求"
            cell.detailTextLabel?.text = "拦截站点埋点与统计上报，减少主线程和网络阻塞"
            toggle.tag = 203
            toggle.isOn = cfg.blockTelemetryRequests
        case 3:
            cell.textLabel?.text = "跳过通用广告样式注入"
            cell.detailTextLabel?.text = "保留网络拦截与站点规则，跳过海量通用隐藏样式"
            toggle.tag = 204
            toggle.isOn = cfg.skipGenericAdBlockCSS
        case 4:
            cell.textLabel?.text = "极速站点暂停油猴脚本"
            cell.detailTextLabel?.text = "避免翻译类等全页扫描脚本拖慢对话输出与滚动"
            toggle.tag = 205
            toggle.isOn = cfg.pauseUserScriptsOnBoostedSites
        default:
            cell.textLabel?.text = "后台标签自动休眠"
            cell.detailTextLabel?.text = "多标签时自动释放久未访问页面内存，防进程被杀"
            toggle.tag = 206
            toggle.isOn = cfg.suspendBackgroundTabs
        }

        cell.accessoryView = toggle
        return cell
    }

    @objc private func handleSwitchChanged(_ sender: UISwitch) {
        var cfg = PerformanceBoostManager.shared.config
        switch sender.tag {
        case 101:
            cfg.isGlobalEnabled = sender.isOn
        case 200:
            cfg.alwaysApplyCompatibilityPolyfills = sender.isOn
        case 202:
            cfg.throttleFramesAndTimers = sender.isOn
        case 203:
            cfg.blockTelemetryRequests = sender.isOn
        case 204:
            cfg.skipGenericAdBlockCSS = sender.isOn
        case 205:
            cfg.pauseUserScriptsOnBoostedSites = sender.isOn
        case 206:
            cfg.suspendBackgroundTabs = sender.isOn
        default:
            return
        }
        PerformanceBoostManager.shared.config = cfg
        onSettingsChanged?()
    }
}
