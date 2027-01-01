import WebKit

extension PerformanceDebugManager {
    static func makeProbeUserScript() -> WKUserScript {
        WKUserScript(
            source: probeScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    static let probeScriptSource: String = """
    (function() {
        var MARKER = '\(probeScriptIdentifier)';
        if (window.__simple_debug_probe__) {
            if (!window.__simple_debug_probe__.active) {
                window.__simple_debug_probe__.start();
            }
            return;
        }
        window[MARKER] = true;

        var state = {
            active: false,
            rafId: null,
            intervalId: null,
            mutationObserver: null,
            longTaskObserver: null,
            lastRafTs: 0,
            rafWindowStart: 0,
            rafWindowFrames: 0,
            webFPS: 0,
            minWebFPS: 0,
            maxRafGapMs: 0,
            rafStallsOver50ms: 0,
            rafStallsOver100ms: 0,
            rafStallsOver250ms: 0,
            eventLoopExpected: 0,
            eventLoopMaxLagMs: 0,
            eventLoopStallsOver100ms: 0,
            supportsLongTaskAPI: false,
            longTaskCount: 0,
            longTaskTotalMs: 0,
            longTaskMaxMs: 0,
            mutationRatePerSec: 0,
            peakMutationRatePerSec: 0,
            mutationSecCounter: 0,
            mutationLastFlushTs: 0,
            totalMutationBatches: 0,
            totalAddedNodes: 0,
            totalRemovedNodes: 0,
            activeFetchCount: 0,
            activeXhrCount: 0,
            activeEventSourceCount: 0,
            activeWebSocketCount: 0,
            totalFetchCount: 0,
            totalXhrCount: 0,
            recentNetworkErrors: [],
            recentWebErrors: [],
            webglRenderer: ''
        };

        function nowTimeText() {
            try {
                var d = new Date();
                function pad(n, w) {
                    var s = String(n);
                    while (s.length < w) s = '0' + s;
                    return s;
                }
                return pad(d.getHours(), 2) + ':' + pad(d.getMinutes(), 2) + ':' + pad(d.getSeconds(), 2) + '.' + pad(d.getMilliseconds(), 3);
            } catch (e) {
                return '';
            }
        }

        function sanitizeUrl(raw) {
            if (!raw || typeof raw !== 'string') return '';
            try {
                var u = new URL(raw, location.href);
                if (u.protocol === 'about:' || u.origin === 'null') {
                    var rawOut = u.href || String(raw);
                    return rawOut.length > 220 ? rawOut.slice(0, 220) + '...' : rawOut;
                }
                var sensitive = ['token', 'auth', 'key', 'secret', 'pass', 'pwd', 'session', 'sid', 'cookie', 'jwt', 'sig', 'signature', 'ticket', 'code', 'credential', 'access', 'refresh'];
                var params = new URLSearchParams(u.search);
                var keys = [];
                params.forEach(function(_, k) { keys.push(k); });
                for (var i = 0; i < keys.length; i++) {
                    var k = keys[i];
                    var kl = k.toLowerCase();
                    var isSens = false;
                    for (var j = 0; j < sensitive.length; j++) {
                        if (kl.indexOf(sensitive[j]) !== -1) {
                            isSens = true;
                            break;
                        }
                    }
                    var v = params.get(k) || '';
                    if (isSens) {
                        params.set(k, '***');
                    } else if (v.length > 48) {
                        params.set(k, v.slice(0, 16) + '...');
                    }
                }
                var qs = params.toString();
                var out = u.origin + u.pathname + (qs ? '?' + qs : '');
                return out.length > 220 ? out.slice(0, 220) + '...' : out;
            } catch (e) {
                return String(raw).slice(0, 180);
            }
        }

        function postBridge(kind, level, message) {
            try {
                if (!state.active) return;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.DebugBridge) {
                    window.webkit.messageHandlers.DebugBridge.postMessage({
                        kind: kind,
                        level: level,
                        message: String(message || '').slice(0, 240)
                    });
                }
            } catch (e) {}
        }

        var lastErrText = '';
        var lastErrTs = 0;
        var lastErrRepeatCount = 0;

        function pushWebErr(msg) {
            var text = String(msg || '').slice(0, 220);
            var now = performance.now();
            if (text === lastErrText && (now - lastErrTs) < 2500) {
                lastErrRepeatCount++;
                if (state.recentWebErrors.length > 0) {
                    state.recentWebErrors[state.recentWebErrors.length - 1] = '[' + nowTimeText() + '] ' + text + ' (x' + (lastErrRepeatCount + 1) + ')';
                }
                return;
            }
            lastErrText = text;
            lastErrTs = now;
            lastErrRepeatCount = 0;
            var line = '[' + nowTimeText() + '] ' + text;
            state.recentWebErrors.push(line);
            if (state.recentWebErrors.length > 30) {
                state.recentWebErrors.shift();
            }
            postBridge('web', 'error', text);
        }

        function pushNetErr(kind, method, url, status, durationMs, errMsg) {
            var item = {
                timestamp: nowTimeText(),
                kind: kind,
                method: method || 'GET',
                url: sanitizeUrl(url),
                status: status || 0,
                durationMs: Math.round((durationMs || 0) * 10) / 10,
                error: String(errMsg || '').slice(0, 140)
            };
            state.recentNetworkErrors.push(item);
            if (state.recentNetworkErrors.length > 20) {
                state.recentNetworkErrors.shift();
            }
            if (status >= 400 || status === 0) {
                postBridge('network', 'warn', kind + ' ' + item.method + ' ' + item.status + ' ' + item.url + ' ' + item.error);
            }
        }

        function rafTick(ts) {
            if (!state.active) return;
            if (!document.hidden) {
                if (state.lastRafTs > 0) {
                    var dt = ts - state.lastRafTs;
                    if (dt > 0 && dt < 30000) {
                        if (dt > state.maxRafGapMs) state.maxRafGapMs = Math.round(dt * 10) / 10;
                        if (dt > 50) state.rafStallsOver50ms++;
                        if (dt > 100) state.rafStallsOver100ms++;
                        if (dt > 250) state.rafStallsOver250ms++;
                    }
                }
                state.lastRafTs = ts;
                state.rafWindowFrames++;
                if (state.rafWindowStart === 0) {
                    state.rafWindowStart = ts;
                } else if (ts - state.rafWindowStart >= 500) {
                    var fps = (state.rafWindowFrames * 1000) / (ts - state.rafWindowStart);
                    state.webFPS = Math.round(fps * 10) / 10;
                    if (fps > 0 && (state.minWebFPS === 0 || state.webFPS < state.minWebFPS)) {
                        state.minWebFPS = state.webFPS;
                    }
                    state.rafWindowStart = ts;
                    state.rafWindowFrames = 0;
                }
            } else {
                state.lastRafTs = 0;
                state.rafWindowStart = 0;
                state.rafWindowFrames = 0;
            }
            var rafFn = window.__simple_native_raf__ || window.requestAnimationFrame;
            if (typeof rafFn === 'function') {
                state.rafId = rafFn(rafTick);
            }
        }

        function attachHooksOnce() {
            if (window.__simple_debug_hooks_attached__) return;
            window.__simple_debug_hooks_attached__ = true;

            window.addEventListener('error', function(ev) {
                if (!state.active) return;
                if (ev && ev.target && ev.target !== window && !ev.message) {
                    var tag = ev.target.tagName || 'RESOURCE';
                    var resUrl = ev.target.src || ev.target.href || '';
                    pushWebErr('resource(' + tag + '): ' + sanitizeUrl(resUrl));
                    return;
                }
                var msg = ev && ev.message ? ev.message : 'Script error';
                if (ev && ev.error) {
                    var errDetail = ev.error.message || String(ev.error);
                    if (errDetail && msg.indexOf(errDetail) === -1) {
                        msg = msg + ' (' + errDetail + ')';
                    }
                }
                var src = ev && ev.filename ? (' @ ' + sanitizeUrl(ev.filename) + ':' + (ev.lineno || 0)) : '';
                pushWebErr('onerror: ' + msg + src);
            }, true);

            window.addEventListener('unhandledrejection', function(ev) {
                if (!state.active) return;
                var reason = ev ? ev.reason : '';
                var msg = reason && reason.message ? reason.message : String(reason || 'unhandledrejection');
                pushWebErr('promise: ' + msg);
            }, true);

            try {
                var origConsoleError = console.error;
                if (typeof origConsoleError === 'function') {
                    console.error = function() {
                        if (state.active) {
                            try {
                                var parts = [];
                                for (var i = 0; i < Math.min(arguments.length, 4); i++) {
                                    var a = arguments[i];
                                    if (a instanceof Error) parts.push(a.message || String(a));
                                    else if (typeof a === 'object' && a !== null) parts.push(String(a));
                                    else parts.push(String(a));
                                }
                                pushWebErr('console.error: ' + parts.join(' '));
                            } catch (e) {}
                        }
                        return origConsoleError.apply(this, arguments);
                    };
                }
            } catch (e) {}

            try {
                if (typeof window.fetch === 'function') {
                    var origFetch = window.fetch;
                    window.fetch = function(input, init) {
                        if (!state.active) {
                            return origFetch.apply(this, arguments);
                        }
                        var url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
                        var method = (init && init.method) ? String(init.method).toUpperCase() : ((input && input.method) ? String(input.method).toUpperCase() : 'GET');
                        var t0 = performance.now();
                        state.activeFetchCount++;
                        state.totalFetchCount++;
                        var promise;
                        try {
                            promise = origFetch.apply(this, arguments);
                        } catch (syncErr) {
                            state.activeFetchCount = Math.max(0, state.activeFetchCount - 1);
                            pushNetErr('fetch', method, url, 0, performance.now() - t0, String(syncErr));
                            throw syncErr;
                        }
                        if (promise && typeof promise.then === 'function') {
                            promise.then(function(res) {
                                state.activeFetchCount = Math.max(0, state.activeFetchCount - 1);
                                var dt = performance.now() - t0;
                                var st = res ? (res.status || 0) : 0;
                                if (state.active && ((res && !res.ok) || dt >= 2000)) {
                                    pushNetErr('fetch', method, url, st, dt, (res && !res.ok) ? ('HTTP ' + st) : 'slow');
                                }
                            }, function(err) {
                                state.activeFetchCount = Math.max(0, state.activeFetchCount - 1);
                                var dt = performance.now() - t0;
                                if (state.active) {
                                    var msg = (err && err.name === 'AbortError') ? 'AbortError' : String(err || 'network error');
                                    pushNetErr('fetch', method, url, 0, dt, msg);
                                }
                            });
                        } else {
                            state.activeFetchCount = Math.max(0, state.activeFetchCount - 1);
                        }
                        return promise;
                    };
                }
            } catch (e) {}

            try {
                if (window.XMLHttpRequest && window.XMLHttpRequest.prototype) {
                    var origOpen = XMLHttpRequest.prototype.open;
                    var origSend = XMLHttpRequest.prototype.send;
                    XMLHttpRequest.prototype.open = function(method, url) {
                        this.__sb_dbg_method = method ? String(method).toUpperCase() : 'GET';
                        this.__sb_dbg_url = url ? String(url) : '';
                        return origOpen.apply(this, arguments);
                    };
                    XMLHttpRequest.prototype.send = function() {
                        if (state.active) {
                            var xhr = this;
                            var t0 = performance.now();
                            state.activeXhrCount++;
                            state.totalXhrCount++;
                            var done = false;
                            var onEnd = function() {
                                if (done) return;
                                done = true;
                                state.activeXhrCount = Math.max(0, state.activeXhrCount - 1);
                                var dt = performance.now() - t0;
                                var st = xhr.status || 0;
                                if (state.active && (st === 0 || st >= 400 || dt >= 2000)) {
                                    pushNetErr('xhr', xhr.__sb_dbg_method || 'GET', xhr.__sb_dbg_url || '', st, dt, st >= 400 ? ('HTTP ' + st) : (st === 0 ? 'failed' : 'slow'));
                                }
                            };
                            xhr.addEventListener('loadend', onEnd, { once: true });
                        }
                        return origSend.apply(this, arguments);
                    };
                }
            } catch (e) {}

            try {
                if (typeof Proxy === 'function' && typeof window.EventSource === 'function') {
                    var OrigES = window.EventSource;
                    window.EventSource = new Proxy(OrigES, {
                        construct: function(target, args, newTarget) {
                            var instance = Reflect.construct(target, args, newTarget);
                            if (state.active) {
                                state.activeEventSourceCount++;
                                var closed = false;
                                var markClosed = function() {
                                    if (!closed) {
                                        closed = true;
                                        state.activeEventSourceCount = Math.max(0, state.activeEventSourceCount - 1);
                                    }
                                };
                                instance.addEventListener('error', function() {
                                    if (instance.readyState === 2) markClosed();
                                    if (state.active) {
                                        pushNetErr('eventsource', 'GET', args && args[0] ? String(args[0]) : '', 0, 0, 'error');
                                    }
                                });
                                var origClose = instance.close;
                                if (typeof origClose === 'function') {
                                    instance.close = function() {
                                        markClosed();
                                        return origClose.apply(this, arguments);
                                    };
                                }
                            }
                            return instance;
                        }
                    });
                }
            } catch (e) {}

            try {
                if (typeof Proxy === 'function' && typeof window.WebSocket === 'function') {
                    var OrigWS = window.WebSocket;
                    window.WebSocket = new Proxy(OrigWS, {
                        construct: function(target, args, newTarget) {
                            var instance = Reflect.construct(target, args, newTarget);
                            if (state.active) {
                                state.activeWebSocketCount++;
                                var closed = false;
                                var markClosed = function() {
                                    if (!closed) {
                                        closed = true;
                                        state.activeWebSocketCount = Math.max(0, state.activeWebSocketCount - 1);
                                    }
                                };
                                instance.addEventListener('close', markClosed, { once: true });
                                instance.addEventListener('error', function() {
                                    if (state.active) {
                                        pushNetErr('websocket', 'WS', args && args[0] ? String(args[0]) : '', 0, 0, 'error');
                                    }
                                });
                            }
                            return instance;
                        }
                    });
                }
            } catch (e) {}
        }

        function startObservers() {
            state.lastRafTs = 0;
            state.rafWindowStart = 0;
            state.rafWindowFrames = 0;
            state.mutationLastFlushTs = performance.now();
            state.mutationSecCounter = 0;
            state.eventLoopExpected = performance.now() + 250;

            var rafFn = window.__simple_native_raf__ || window.requestAnimationFrame;
            if (typeof rafFn === 'function') {
                state.rafId = rafFn(rafTick);
            }

            state.intervalId = setInterval(function() {
                if (!state.active) return;
                var now = performance.now();
                if (!document.hidden) {
                    var lag = Math.max(0, now - state.eventLoopExpected);
                    if (lag > state.eventLoopMaxLagMs) {
                        state.eventLoopMaxLagMs = Math.round(lag * 10) / 10;
                    }
                    if (lag > 100) {
                        state.eventLoopStallsOver100ms++;
                    }
                }
                state.eventLoopExpected = now + 250;

                var mutElapsed = now - state.mutationLastFlushTs;
                if (mutElapsed >= 1000) {
                    var rate = Math.round((state.mutationSecCounter * 1000) / mutElapsed);
                    state.mutationRatePerSec = rate;
                    if (rate > state.peakMutationRatePerSec) {
                        state.peakMutationRatePerSec = rate;
                    }
                    state.mutationSecCounter = 0;
                    state.mutationLastFlushTs = now;
                }
            }, 250);

            try {
                if (window.PerformanceObserver && PerformanceObserver.supportedEntryTypes && PerformanceObserver.supportedEntryTypes.indexOf('longtask') !== -1) {
                    state.supportsLongTaskAPI = true;
                    state.longTaskObserver = new PerformanceObserver(function(list) {
                        if (!state.active) return;
                        var entries = list.getEntries();
                        for (var i = 0; i < entries.length; i++) {
                            var d = entries[i].duration || 0;
                            state.longTaskCount++;
                            state.longTaskTotalMs += d;
                            if (d > state.longTaskMaxMs) {
                                state.longTaskMaxMs = Math.round(d * 10) / 10;
                            }
                        }
                    });
                    state.longTaskObserver.observe({ entryTypes: ['longtask'] });
                }
            } catch (e) {}

            try {
                var targetNode = document.documentElement || document;
                if (targetNode && typeof MutationObserver === 'function') {
                    state.mutationObserver = new MutationObserver(function(mutations) {
                        if (!state.active) return;
                        var len = mutations.length;
                        state.totalMutationBatches += len;
                        state.mutationSecCounter += len;
                        for (var i = 0; i < len; i++) {
                            state.totalAddedNodes += mutations[i].addedNodes.length;
                            state.totalRemovedNodes += mutations[i].removedNodes.length;
                        }
                    });
                    state.mutationObserver.observe(targetNode, { childList: true, subtree: true });
                }
            } catch (e) {}
        }

        function stopObservers() {
            if (state.rafId !== null) {
                var cafFn = window.__simple_native_caf__ || window.cancelAnimationFrame;
                if (typeof cafFn === 'function') {
                    cafFn(state.rafId);
                }
                state.rafId = null;
            }
            if (state.intervalId !== null) {
                clearInterval(state.intervalId);
                state.intervalId = null;
            }
            if (state.mutationObserver) {
                try { state.mutationObserver.disconnect(); } catch (e) {}
                state.mutationObserver = null;
            }
            if (state.longTaskObserver) {
                try { state.longTaskObserver.disconnect(); } catch (e) {}
                state.longTaskObserver = null;
            }
        }

        function detectWebGLRenderer() {
            if (state.webglRenderer) return state.webglRenderer;
            try {
                var canvas = document.createElement('canvas');
                var gl = canvas.getContext('webgl') || canvas.getContext('experimental-webgl');
                if (!gl) {
                    state.webglRenderer = 'unavailable';
                    return state.webglRenderer;
                }
                var ext = gl.getExtension('WEBGL_debug_renderer_info');
                if (ext) {
                    state.webglRenderer = String(gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) || '');
                } else {
                    state.webglRenderer = String(gl.getParameter(gl.RENDERER) || '');
                }
            } catch (e) {
                state.webglRenderer = '';
            }
            return state.webglRenderer;
        }

        function collectSnapshotObject() {
            var allEls = document.getElementsByTagName('*');
            var domCount = allEls.length;
            var step = Math.max(1, Math.floor(domCount / 220));
            var sampled = 0;
            var backdropCount = 0;
            var shadowCount = 0;
            var filterCount = 0;
            var animatedCount = 0;
            var fixedCount = 0;
            var maxDepth = 0;

            for (var i = 0; i < domCount && sampled < 220; i += step) {
                var el = allEls[i];
                if (!el) continue;
                var tag = el.tagName;
                if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'META' || tag === 'LINK' || tag === 'HEAD') continue;
                sampled++;
                var d = 0;
                var cur = el;
                while (cur && d < 64) {
                    cur = cur.parentElement;
                    d++;
                }
                if (d > maxDepth) maxDepth = d;
                try {
                    var cs = getComputedStyle(el);
                    if (cs) {
                        var bf = cs.backdropFilter || cs.webkitBackdropFilter || '';
                        if (bf && bf !== 'none') backdropCount++;
                        if (cs.boxShadow && cs.boxShadow !== 'none') shadowCount++;
                        if (cs.filter && cs.filter !== 'none') filterCount++;
                        if (cs.animationName && cs.animationName !== 'none') animatedCount++;
                        if (cs.position === 'fixed' || cs.position === 'sticky') fixedCount++;
                    }
                } catch (e) {}
            }

            var styleSheetCount = document.styleSheets ? document.styleSheets.length : 0;
            var accessibleRules = 0;
            try {
                for (var s = 0; s < styleSheetCount; s++) {
                    try {
                        var rules = document.styleSheets[s].cssRules;
                        if (rules) accessibleRules += rules.length;
                    } catch (e) {}
                }
            } catch (e) {}

            var abStyleEl = document.getElementById('__simple_browser_adblock_style__');
            var abStyleChars = abStyleEl && abStyleEl.textContent ? abStyleEl.textContent.length : 0;
            var abCore = window.__sb_ab_core__;
            var abFallbackCount = (abCore && abCore.fallbackSelectors) ? abCore.fallbackSelectors.length : 0;
            var supportsHas = false;
            try {
                supportsHas = (window.CSS && typeof CSS.supports === 'function') ? CSS.supports('selector(:has(*))') : false;
            } catch (e) {}

            var navTiming = {};
            var docTransferBytes = 0;
            var docEncodedBytes = 0;
            var docDecodedBytes = 0;
            var docResponseStatus = null;
            try {
                var navEntries = performance.getEntriesByType('navigation');
                if (navEntries && navEntries.length > 0) {
                    var n = navEntries[0];
                    navTiming.dns = Math.round((n.domainLookupEnd - n.domainLookupStart) * 10) / 10;
                    navTiming.tcp = Math.round((n.connectEnd - n.connectStart) * 10) / 10;
                    navTiming.ttfb = Math.round((n.responseStart - n.requestStart) * 10) / 10;
                    navTiming.response = Math.round((n.responseEnd - n.responseStart) * 10) / 10;
                    navTiming.domInteractive = Math.round(n.domInteractive * 10) / 10;
                    navTiming.domContentLoaded = Math.round(n.domContentLoadedEventEnd * 10) / 10;
                    navTiming.loadEventEnd = Math.round(n.loadEventEnd * 10) / 10;
                    docTransferBytes = Math.round(n.transferSize || 0);
                    docEncodedBytes = Math.round(n.encodedBodySize || 0);
                    docDecodedBytes = Math.round(n.decodedBodySize || 0);
                    if (typeof n.responseStatus === 'number') {
                        docResponseStatus = n.responseStatus;
                    }
                }
                var paints = performance.getEntriesByType('paint');
                for (var p = 0; p < paints.length; p++) {
                    navTiming[paints[p].name] = Math.round(paints[p].startTime * 10) / 10;
                }
            } catch (e) {}

            var resourceCounts = {};
            var totalResCount = 0;
            var totalTransferBytes = 0;
            var slowRes = [];
            try {
                var resEntries = performance.getEntriesByType('resource');
                totalResCount = resEntries.length;
                for (var r = 0; r < resEntries.length; r++) {
                    var re = resEntries[r];
                    var kind = re.initiatorType || 'other';
                    resourceCounts[kind] = (resourceCounts[kind] || 0) + 1;
                    var bytes = re.transferSize || re.encodedBodySize || 0;
                    totalTransferBytes += bytes;
                    if (re.duration >= 300) {
                        slowRes.push({
                            url: sanitizeUrl(re.name),
                            initiatorType: kind,
                            durationMs: Math.round(re.duration * 10) / 10,
                            transferSizeBytes: bytes
                        });
                    }
                }
                slowRes.sort(function(a, b) { return b.durationMs - a.durationMs; });
                if (slowRes.length > 12) slowRes = slowRes.slice(0, 12);
            } catch (e) {}

            var textLen = 0;
            var headChildCount = 0;
            var bodyChildCount = 0;
            var bodyHtmlLength = 0;
            var bodyChildTags = [];
            try {
                textLen = document.body && document.body.textContent ? document.body.textContent.length : 0;
                headChildCount = document.head && document.head.children ? document.head.children.length : 0;
                if (document.body) {
                    bodyHtmlLength = document.body.innerHTML ? document.body.innerHTML.length : 0;
                    var bChildren = document.body.children;
                    bodyChildCount = bChildren ? bChildren.length : 0;
                    if (bChildren) {
                        for (var bi = 0; bi < bChildren.length && bi < 16; bi++) {
                            var bc = bChildren[bi];
                            var bLabel = (bc.tagName || '').toLowerCase();
                            if (bc.id) {
                                bLabel += '#' + String(bc.id).slice(0, 32);
                            }
                            if (bLabel) bodyChildTags.push(bLabel);
                        }
                    }
                }
            } catch (e) {}

            var hasSW = false;
            try {
                hasSW = !!(navigator.serviceWorker && navigator.serviceWorker.controller);
            } catch (e) {}

            var heapUsed = null;
            var heapTotal = null;
            try {
                if (performance && performance.memory) {
                    heapUsed = Math.round((performance.memory.usedJSHeapSize / 1048576) * 10) / 10;
                    heapTotal = Math.round((performance.memory.totalJSHeapSize / 1048576) * 10) / 10;
                }
            } catch (e) {}

            return {
                probeActive: state.active,
                probeTimedOut: false,
                probeError: null,
                url: sanitizeUrl(location.href),
                title: String(document.title || '').slice(0, 120),
                readyState: document.readyState || '',
                visibilityState: document.visibilityState || '',
                navigatorUA: navigator.userAgent || '',
                hardwareConcurrency: navigator.hardwareConcurrency || 0,
                viewportWidth: window.innerWidth || 0,
                viewportHeight: window.innerHeight || 0,
                devicePixelRatio: window.devicePixelRatio || 1,
                webFPS: state.webFPS,
                minWebFPS: state.minWebFPS,
                maxRafGapMs: state.maxRafGapMs,
                rafStallsOver50ms: state.rafStallsOver50ms,
                rafStallsOver100ms: state.rafStallsOver100ms,
                rafStallsOver250ms: state.rafStallsOver250ms,
                eventLoopMaxLagMs: state.eventLoopMaxLagMs,
                eventLoopStallsOver100ms: state.eventLoopStallsOver100ms,
                supportsLongTaskAPI: state.supportsLongTaskAPI,
                longTaskCount: state.longTaskCount,
                longTaskTotalMs: Math.round(state.longTaskTotalMs * 10) / 10,
                longTaskMaxMs: state.longTaskMaxMs,
                domNodeCount: domCount,
                maxDomDepthSampled: maxDepth,
                textCharCount: textLen,
                headChildCount: headChildCount,
                bodyChildCount: bodyChildCount,
                bodyHtmlLength: bodyHtmlLength,
                bodyChildTags: bodyChildTags,
                documentTransferBytes: docTransferBytes,
                documentEncodedBytes: docEncodedBytes,
                documentDecodedBytes: docDecodedBytes,
                documentResponseStatus: docResponseStatus,
                iframeCount: document.getElementsByTagName('iframe').length,
                canvasCount: document.getElementsByTagName('canvas').length,
                svgCount: document.getElementsByTagName('svg').length,
                imgCount: document.getElementsByTagName('img').length,
                videoCount: document.getElementsByTagName('video').length,
                scriptTagCount: document.scripts ? document.scripts.length : 0,
                styleSheetCount: styleSheetCount,
                accessibleCssRuleCount: accessibleRules,
                adBlockStyleChars: abStyleChars,
                adBlockFallbackSelectorCount: abFallbackCount,
                supportsCssHas: supportsHas,
                sampledElementsCount: sampled,
                backdropFilterCount: backdropCount,
                boxShadowCount: shadowCount,
                cssFilterCount: filterCount,
                animatedElementCount: animatedCount,
                fixedOrStickyCount: fixedCount,
                mutationRatePerSec: state.mutationRatePerSec,
                peakMutationRatePerSec: state.peakMutationRatePerSec,
                totalMutationBatches: state.totalMutationBatches,
                totalAddedNodes: state.totalAddedNodes,
                totalRemovedNodes: state.totalRemovedNodes,
                hasServiceWorkerController: hasSW,
                activeFetchCount: state.activeFetchCount,
                activeXhrCount: state.activeXhrCount,
                activeEventSourceCount: state.activeEventSourceCount,
                activeWebSocketCount: state.activeWebSocketCount,
                totalFetchCount: state.totalFetchCount,
                totalXhrCount: state.totalXhrCount,
                navigationTimingMs: navTiming,
                resourceCountsByType: resourceCounts,
                totalResourceCount: totalResCount,
                totalResourceTransferKB: Math.round((totalTransferBytes / 1024) * 10) / 10,
                slowResources: slowRes,
                recentNetworkErrors: state.recentNetworkErrors.slice(),
                recentWebErrors: state.recentWebErrors.slice(),
                webglRenderer: detectWebGLRenderer(),
                jsHeapUsedMB: heapUsed,
                jsHeapTotalMB: heapTotal
            };
        }

        var api = {
            get active() { return state.active; },
            start: function() {
                if (state.active) return;
                state.active = true;
                attachHooksOnce();
                startObservers();
            },
            stop: function() {
                state.active = false;
                stopObservers();
            },
            reset: function() {
                state.minWebFPS = 0;
                state.maxRafGapMs = 0;
                state.rafStallsOver50ms = 0;
                state.rafStallsOver100ms = 0;
                state.rafStallsOver250ms = 0;
                state.eventLoopMaxLagMs = 0;
                state.eventLoopStallsOver100ms = 0;
                state.longTaskCount = 0;
                state.longTaskTotalMs = 0;
                state.longTaskMaxMs = 0;
                state.peakMutationRatePerSec = 0;
                state.totalMutationBatches = 0;
                state.totalAddedNodes = 0;
                state.totalRemovedNodes = 0;
                state.recentNetworkErrors = [];
                state.recentWebErrors = [];
            },
            getSummary: function() {
                return JSON.stringify({
                    webFPS: state.webFPS,
                    minWebFPS: state.minWebFPS,
                    maxRafGapMs: state.maxRafGapMs,
                    rafStallsOver100ms: state.rafStallsOver100ms,
                    longTaskCount: state.longTaskCount,
                    longTaskMaxMs: state.longTaskMaxMs,
                    eventLoopMaxLagMs: state.eventLoopMaxLagMs,
                    domNodeCount: document.getElementsByTagName('*').length,
                    mutationRatePerSec: state.mutationRatePerSec,
                    activeFetchCount: state.activeFetchCount,
                    activeEventSourceCount: state.activeEventSourceCount,
                    activeWebSocketCount: state.activeWebSocketCount,
                    recentWebErrorCount: state.recentWebErrors.length,
                    recentNetErrorCount: state.recentNetworkErrors.length
                });
            },
            collectSnapshot: function() {
                return JSON.stringify(collectSnapshotObject());
            }
        };

        window.__simple_debug_probe__ = api;
        api.start();
    })();
    """
}
