import Foundation
import WebKit

extension AdBlockManager {
    private static let cosmeticBootstrapScriptSource: String = """
        (function() {
            \(cosmeticCoreBootstrapJS())
        })();
        """

    private static let cosmeticBootstrapScriptUTF8Bytes: Int = cosmeticBootstrapScriptSource.utf8.count

    private static let cosmeticBootstrapScript: WKUserScript = WKUserScript(
        source: cosmeticBootstrapScriptSource,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    func buildCosmeticSourceIndex(metadata: AdBlockCompiledSourceMetadata) -> CosmeticSourceIndex {
        var globalSelectors: [String] = []
        var globalWithExcludes: [(selector: String, excludedDomains: [String])] = []
        var domainSelectors: [String: [String]] = [:]
        var domainWithExcludes: [String: [(selector: String, excludedDomains: [String])]] = [:]
        var globalExceptions: [String] = []
        var domainExceptions: [String: [String]] = [:]

        for rule in metadata.cosmeticRules {
            if rule.domains.isEmpty {
                if rule.excludedDomains.isEmpty {
                    globalSelectors.append(rule.selector)
                } else {
                    globalWithExcludes.append((selector: rule.selector, excludedDomains: rule.excludedDomains))
                }
            } else if rule.excludedDomains.isEmpty {
                for domain in rule.domains {
                    domainSelectors[domain, default: []].append(rule.selector)
                }
            } else {
                for domain in rule.domains {
                    domainWithExcludes[domain, default: []].append((selector: rule.selector, excludedDomains: rule.excludedDomains))
                }
            }
        }

        for ex in metadata.cosmeticExceptions {
            if ex.domains.isEmpty {
                globalExceptions.append(ex.selector)
            } else {
                for domain in ex.domains {
                    domainExceptions[domain, default: []].append(ex.selector)
                }
            }
        }

        return CosmeticSourceIndex(
            globalSelectors: globalSelectors,
            globalWithExcludes: globalWithExcludes,
            domainSelectors: domainSelectors,
            domainWithExcludes: domainWithExcludes,
            globalExceptions: globalExceptions,
            domainExceptions: domainExceptions
        )
    }

    private func hostSuffixChain(for host: String) -> [String] {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return [] }
        let parts = clean.split(separator: ".").map(String.init)
        if parts.count <= 1 {
            return [clean]
        }
        var chain: [String] = []
        for i in 0..<(parts.count - 1) {
            chain.append(parts[i...].joined(separator: "."))
        }
        return chain
    }

    private func isHostExcluded(_ host: String, excludedDomains: [String]) -> Bool {
        for excluded in excludedDomains {
            if host == excluded || host.hasSuffix("." + excluded) {
                return true
            }
        }
        return false
    }

    func activeCosmeticScripts(for host: String?, includeGeneric: Bool = true) -> [WKUserScript] {
        return activeCosmeticScriptsWithByteCount(for: host, includeGeneric: includeGeneric).scripts
    }

    func runtimeCosmeticScriptSource(for host: String?, includeGeneric: Bool = true) -> String? {
        let scripts = activeCosmeticScripts(for: host, includeGeneric: includeGeneric)
        guard !scripts.isEmpty else { return nil }
        return scripts.map(\.source).joined(separator: "\n")
    }

    func activeCosmeticScriptsWithByteCount(
        for host: String?,
        includeGeneric: Bool = true,
        allowEmptyHostGeneric: Bool = false
    ) -> (scripts: [WKUserScript], totalUTF8Bytes: Int) {
        guard shouldBlock(for: host) else {
            return ([], 0)
        }

        let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let enabledSubs = Set(loadSubscriptions().filter { $0.isEnabled }.map { $0.id })

        if cleanHost.isEmpty {
            guard allowEmptyHostGeneric && includeGeneric else {
                return ([], 0)
            }
            stateLock.lock()
            let genericScriptsCopy = cosmeticGenericScriptsBySource
            stateLock.unlock()

            var scripts: [WKUserScript] = []
            var totalBytes = 0
            for sourceId in genericScriptsCopy.keys.sorted() {
                if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                    continue
                }
                if let entry = genericScriptsCopy[sourceId] {
                    scripts.append(entry.script)
                    totalBytes += entry.bytes
                }
            }
            if !scripts.isEmpty {
                scripts.insert(Self.cosmeticBootstrapScript, at: 0)
                totalBytes += Self.cosmeticBootstrapScriptUTF8Bytes
            }
            return (scripts, totalBytes)
        }

        if !cleanHost.isEmpty {
            stateLock.lock()
            let generation = cosmeticGeneration
            let indexCopy = cosmeticIndexBySource
            let genericScriptsCopy = cosmeticGenericScriptsBySource
            stateLock.unlock()

            let cacheKey = "\(generation)|\(includeGeneric ? 1 : 0)|\(cleanHost)" as NSString
            if let cached = hostCosmeticCache.object(forKey: cacheKey) {
                return (cached.scripts, cached.totalUTF8Bytes)
            }

            if !indexCopy.isEmpty {
                let domains = hostSuffixChain(for: cleanHost)
                var matchedExceptions = Set<String>()
                var orderedExceptions: [String] = []

                var seenSelectors = Set<String>()
                var matchedSelectors: [String] = []
                var genericScripts: [(script: WKUserScript, bytes: Int)] = []

                let sortedSourceIds = indexCopy.keys.sorted()

                for sourceId in sortedSourceIds {
                    if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                        continue
                    }
                    guard let index = indexCopy[sourceId] else { continue }

                    for exSel in index.globalExceptions {
                        if matchedExceptions.insert(exSel).inserted {
                            orderedExceptions.append(exSel)
                        }
                    }
                    for dm in domains {
                        if let list = index.domainExceptions[dm] {
                            for exSel in list {
                                if matchedExceptions.insert(exSel).inserted {
                                    orderedExceptions.append(exSel)
                                }
                            }
                        }
                    }
                }

                for sourceId in sortedSourceIds {
                    if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                        continue
                    }
                    guard let index = indexCopy[sourceId] else { continue }

                    for dm in domains {
                        if let list = index.domainSelectors[dm] {
                            for sel in list {
                                if !matchedExceptions.contains(sel) && seenSelectors.insert(sel).inserted {
                                    matchedSelectors.append(sel)
                                }
                            }
                        }
                        if let exList = index.domainWithExcludes[dm] {
                            for item in exList {
                                if !isHostExcluded(cleanHost, excludedDomains: item.excludedDomains),
                                   !matchedExceptions.contains(item.selector),
                                   seenSelectors.insert(item.selector).inserted {
                                    matchedSelectors.append(item.selector)
                                }
                            }
                        }
                    }

                    if includeGeneric, let genericEntry = genericScriptsCopy[sourceId] {
                        genericScripts.append(genericEntry)
                    }
                }

                var scripts: [WKUserScript] = []
                var totalBytes = 0

                if !matchedSelectors.isEmpty || !genericScripts.isEmpty {
                    if !orderedExceptions.isEmpty {
                        let payload: [[String: Any]] = orderedExceptions.map { ["s": $0, "d": [cleanHost]] }
                        let exData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
                        let exJson = String(data: exData, encoding: .utf8) ?? "[]"
                        let exSource = """
                        (function() {
                            var core = window.__sb_ab_core__;
                            if (!core || window.__sb_ab_host_ex_host__ === core.host) return;
                            window.__sb_ab_host_ex_host__ = core.host;
                            core.exceptions = core.exceptions.concat(\(exJson));
                        })();
                        """
                        totalBytes += exSource.utf8.count
                        scripts.append(WKUserScript(
                            source: exSource,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: false
                        ))
                    }

                    if !matchedSelectors.isEmpty {
                        let hostData = (try? JSONSerialization.data(withJSONObject: [cleanHost])) ?? Data("[\"\"]".utf8)
                        let hostArrayJson = String(data: hostData, encoding: .utf8) ?? "[\"\"]"
                        let hostLiteral = hostArrayJson.count >= 2 ? String(hostArrayJson.dropFirst().dropLast()) : "\"\""
                        let selData = (try? JSONSerialization.data(withJSONObject: matchedSelectors)) ?? Data()
                        let selJson = String(data: selData, encoding: .utf8) ?? "[]"
                        let selSource = """
                        (function() {
                            var core = window.__sb_ab_core__;
                            var targetHost = \(hostLiteral);
                            if (!core || window.__sb_ab_host_rules_host__ === core.host) return;
                            if (core.host !== targetHost && !core.host.endsWith('.' + targetHost)) return;
                            window.__sb_ab_host_rules_host__ = core.host;
                            var list = \(selJson);
                            var cssBatch = [];
                            for (var i = 0; i < list.length; i++) {
                                var sel = list[i];
                                if (!sel || core.seen[sel]) continue;
                                core.seen[sel] = true;
                                if (core.isWhitelisted(sel)) continue;
                                if (sel.indexOf(':has(') !== -1 && !core.supportsHas) {
                                    core.addFallback(sel);
                                } else {
                                    cssBatch.push(sel);
                                }
                            }
                            if (cssBatch.length > 0) {
                                core.injectCss(cssBatch);
                            }
                        })();
                        """
                        totalBytes += selSource.utf8.count
                        scripts.append(WKUserScript(
                            source: selSource,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: false
                        ))
                    }

                    for entry in genericScripts {
                        scripts.append(entry.script)
                        totalBytes += entry.bytes
                    }

                    scripts.insert(Self.cosmeticBootstrapScript, at: 0)
                    totalBytes += Self.cosmeticBootstrapScriptUTF8Bytes
                }

                hostCosmeticCache.setObject(
                    CachedHostCosmeticScripts(scripts: scripts, totalUTF8Bytes: totalBytes),
                    forKey: cacheKey
                )
                return (scripts, totalBytes)
            }
        }

        stateLock.lock()
        let exceptionScriptsCopy = cosmeticExceptionScriptsBySource
        let cosmeticScriptsCopy = cosmeticScriptsBySource
        let charsCopy = cosmeticScriptCharsBySource
        stateLock.unlock()

        var scripts: [WKUserScript] = []
        var totalBytes = 0

        for sourceId in exceptionScriptsCopy.keys.sorted() {
            if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                continue
            }
            if let script = exceptionScriptsCopy[sourceId] {
                scripts.append(script)
            }
        }

        for sourceId in cosmeticScriptsCopy.keys.sorted() {
            if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                continue
            }
            if let sourceScripts = cosmeticScriptsCopy[sourceId] {
                scripts.append(contentsOf: sourceScripts)
                totalBytes += charsCopy[sourceId] ?? 0
            }
        }

        if !scripts.isEmpty {
            scripts.insert(Self.cosmeticBootstrapScript, at: 0)
            totalBytes += Self.cosmeticBootstrapScriptUTF8Bytes
        }

        return (scripts, totalBytes)
    }

    private static func cosmeticCoreBootstrapJS() -> String {
        """
        var host = (location.hostname || '').toLowerCase();
        if (!host) {
            return;
        }
        if (!window.__sb_ab_core__) {
            var domainList = [];
            var parts = host.split('.');
            if (parts.length <= 1) {
                domainList.push(host);
            } else {
                for (var i = 0; i < parts.length - 1; i++) {
                    domainList.push(parts.slice(i).join('.'));
                }
            }
            var selectorTester = document.createDocumentFragment();
            function isSelectorValid(sel) {
                try {
                    selectorTester.querySelector(sel);
                    return true;
                } catch (_) {
                    return false;
                }
            }
            var supportsHas = isSelectorValid(':has(*)');
            window.__sb_ab_core__ = {
                host: host,
                domainList: domainList,
                supportsHas: supportsHas,
                seen: {},
                exceptions: [],
                styleElement: null,
                fallbackSelectors: [],
                observerStarted: false,
                isSelectorValid: isSelectorValid,
                injectCss: function(selectors) {
                    if (!selectors || selectors.length === 0) {
                        return;
                    }
                    var batchSize = 60;
                    var chunks = [];
                    for (var i = 0; i < selectors.length; i += batchSize) {
                        var slice = selectors.slice(i, i + batchSize);
                        var joined = slice.join(',');
                        if (window.__sb_ab_core__.isSelectorValid(joined)) {
                            chunks.push(joined + '{display:none !important;visibility:hidden !important;pointer-events:none !important;}');
                        } else {
                            var validSlice = [];
                            for (var j = 0; j < slice.length; j++) {
                                if (window.__sb_ab_core__.isSelectorValid(slice[j])) {
                                    validSlice.push(slice[j]);
                                }
                            }
                            if (validSlice.length > 0) {
                                chunks.push(validSlice.join(',') + '{display:none !important;visibility:hidden !important;pointer-events:none !important;}');
                            }
                        }
                    }
                    if (chunks.length === 0) {
                        return;
                    }
                    var style = window.__sb_ab_core__.ensureStyleAttached();
                    if (!style) {
                        return;
                    }
                    var cssText = chunks.join('\\n');
                    style.appendChild(document.createTextNode(cssText + '\\n'));
                },
                ensureStyleAttached: function() {
                    var style = window.__sb_ab_core__.styleElement;
                    if (!style) {
                        style = document.getElementById('__simple_browser_adblock_style__');
                    }
                    if (!style) {
                        style = document.createElement('style');
                        style.id = '__simple_browser_adblock_style__';
                        style.type = 'text/css';
                    }
                    window.__sb_ab_core__.styleElement = style;
                    if (!style.isConnected) {
                        var root = document.head || document.documentElement;
                        if (root) {
                            root.appendChild(style);
                        } else if (!window.__sb_ab_core__.styleAttachObserver) {
                            var obs = new MutationObserver(function() {
                                var r = document.head || document.documentElement;
                                if (r) {
                                    obs.disconnect();
                                    window.__sb_ab_core__.styleAttachObserver = null;
                                    if (!style.isConnected) {
                                        r.appendChild(style);
                                    }
                                }
                            });
                            window.__sb_ab_core__.styleAttachObserver = obs;
                            obs.observe(document, { childList: true, subtree: true });
                        }
                    }
                    return style;
                },
                isWhitelisted: function(sel) {
                    var x = window.__sb_ab_core__.exceptions;
                    if (!x || x.length === 0) {
                        return false;
                    }
                    var h = window.__sb_ab_core__.host;
                    for (var i = 0; i < x.length; i++) {
                        var item = x[i];
                        if (item.s === sel) {
                            if (!item.d || item.d.length === 0) {
                                return true;
                            }
                            for (var j = 0; j < item.d.length; j++) {
                                var dm = item.d[j];
                                if (h === dm || h.endsWith('.' + dm)) {
                                    return true;
                                }
                            }
                        }
                    }
                    return false;
                },
                addFallback: function(sel) {
                    window.__sb_ab_core__.fallbackSelectors.push(sel);
                    if (!window.__sb_ab_core__.observerStarted) {
                        window.__sb_ab_core__.observerStarted = true;
                        window.__sb_ab_core__.initFallbackObserver();
                    }
                },
                initFallbackObserver: function() {
                    function hideEl(el) {
                        if (!el || !el.style) {
                            return;
                        }
                        el.style.setProperty('display', 'none', 'important');
                        el.style.setProperty('visibility', 'hidden', 'important');
                        el.style.setProperty('pointer-events', 'none', 'important');
                    }
                    function scanScope(scope) {
                        var list = window.__sb_ab_core__.fallbackSelectors;
                        if (!list || list.length === 0 || !scope) {
                            return;
                        }
                        for (var i = 0; i < list.length; i++) {
                            var sel = list[i];
                            var idx = sel.indexOf(':has(');
                            if (idx < 0 || !sel.endsWith(')')) {
                                continue;
                            }
                            var outer = sel.substring(0, idx).trim() || '*';
                            var inner = sel.substring(idx + 5, sel.length - 1).trim();
                            if (!inner) {
                                continue;
                            }
                            var elements = [];
                            try {
                                if (scope.matches && scope.matches(outer)) {
                                    elements.push(scope);
                                }
                                if (scope.querySelectorAll) {
                                    var found = scope.querySelectorAll(outer);
                                    for (var k = 0; k < found.length; k++) {
                                        elements.push(found[k]);
                                    }
                                }
                            } catch (_) {}
                            for (var j = 0; j < elements.length; j++) {
                                var el = elements[j];
                                var matched = false;
                                try {
                                    if (inner.startsWith('>')) {
                                        matched = el.querySelector(':scope ' + inner) !== null;
                                    } else {
                                        matched = el.querySelector(inner) !== null;
                                    }
                                } catch (_) {
                                    matched = false;
                                }
                                if (matched) {
                                    hideEl(el);
                                }
                            }
                        }
                    }
                    var scheduledNodes = [];
                    var scheduledTimer = null;
                    function processScheduled() {
                        scheduledTimer = null;
                        var nodes = scheduledNodes;
                        scheduledNodes = [];
                        for (var i = 0; i < nodes.length; i++) {
                            scanScope(nodes[i]);
                        }
                    }
                    var observer = new MutationObserver(function(mutations) {
                        for (var i = 0; i < mutations.length; i++) {
                            var added = mutations[i].addedNodes;
                            for (var j = 0; j < added.length; j++) {
                                if (added[j].nodeType === 1) {
                                    scheduledNodes.push(added[j]);
                                }
                            }
                        }
                        if (!scheduledTimer && scheduledNodes.length > 0) {
                            var scheduleFn = window.requestAnimationFrame || function(cb) { setTimeout(cb, 16); };
                            scheduledTimer = scheduleFn(processScheduled);
                        }
                    });
                    var target = document.documentElement || document;
                    observer.observe(target, { childList: true, subtree: true });
                    if (document.readyState === 'loading') {
                        document.addEventListener('DOMContentLoaded', function() {
                            scanScope(document.body || document.documentElement);
                        }, { once: true });
                    } else {
                        scanScope(document.body || document.documentElement);
                    }
                }
            };
            if (document.readyState === 'loading') {
                document.addEventListener('DOMContentLoaded', function() {
                    if (window.__sb_ab_core__ && window.__sb_ab_core__.styleElement && !window.__sb_ab_core__.styleElement.isConnected) {
                        window.__sb_ab_core__.ensureStyleAttached();
                    }
                }, { once: true });
            }
        } else if (typeof window.__sb_ab_core__.ensureStyleAttached === 'function') {
            window.__sb_ab_core__.ensureStyleAttached();
        }
        """
    }

    struct PreparedCosmeticScripts {
        let sourceId: String
        let contentHash: String?
        let ruleListIdentifiers: [String]
        let exceptionSource: String?
        let scriptSources: [String]
        let totalChars: Int
        let index: CosmeticSourceIndex?
        let genericSource: String?
    }

    private func buildGenericCosmeticScriptSource(sourceId: String, index: CosmeticSourceIndex) -> String? {
        guard !index.globalSelectors.isEmpty || !index.globalWithExcludes.isEmpty else {
            return nil
        }
        let safeSourceId = sourceId.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        var seen = Set<String>()
        var uniqueGlobal: [String] = []
        for sel in index.globalSelectors where seen.insert(sel).inserted {
            uniqueGlobal.append(sel)
        }
        var withExcludesPayload: [[String: Any]] = []
        for item in index.globalWithExcludes {
            withExcludesPayload.append([
                "s": item.selector,
                "x": item.excludedDomains
            ])
        }
        let gData = (try? JSONSerialization.data(withJSONObject: uniqueGlobal)) ?? Data()
        let gJson = String(data: gData, encoding: .utf8) ?? "[]"
        let eData = (try? JSONSerialization.data(withJSONObject: withExcludesPayload)) ?? Data()
        let eJson = String(data: eData, encoding: .utf8) ?? "[]"
        return """
        (function() {
            var core = window.__sb_ab_core__;
            var token = '__sb_ab_gen_\(safeSourceId)__';
            if (!core || window[token]) return;
            window[token] = true;
            var g = \(gJson);
            var e = \(eJson);
            var cssBatch = [];
            function isHostExcluded(excludedList) {
                if (!excludedList || excludedList.length === 0) return false;
                for (var j = 0; j < excludedList.length; j++) {
                    var ex = excludedList[j];
                    if (core.host === ex || core.host.endsWith('.' + ex)) return true;
                }
                return false;
            }
            function tryAdd(sel) {
                if (!sel || core.seen[sel]) return;
                core.seen[sel] = true;
                if (core.isWhitelisted(sel)) return;
                if (sel.indexOf(':has(') !== -1 && !core.supportsHas) {
                    core.addFallback(sel);
                } else {
                    cssBatch.push(sel);
                }
            }
            for (var i = 0; i < g.length; i++) {
                tryAdd(g[i]);
            }
            for (var k = 0; k < e.length; k++) {
                var item = e[k];
                if (!isHostExcluded(item.x)) {
                    tryAdd(item.s);
                }
            }
            if (cssBatch.length > 0) {
                core.injectCss(cssBatch);
            }
        })();
        """
    }

    func prepareCosmeticScripts(metadata: AdBlockCompiledSourceMetadata) -> PreparedCosmeticScripts {
        guard !metadata.cosmeticRules.isEmpty || !metadata.cosmeticExceptions.isEmpty else {
            return PreparedCosmeticScripts(
                sourceId: metadata.sourceId,
                contentHash: metadata.contentHash,
                ruleListIdentifiers: metadata.ruleListIdentifiers,
                exceptionSource: nil,
                scriptSources: [],
                totalChars: 0,
                index: nil,
                genericSource: nil
            )
        }

        let builtIndex = buildCosmeticSourceIndex(metadata: metadata)
        let builtGenericSource = buildGenericCosmeticScriptSource(sourceId: metadata.sourceId, index: builtIndex)

        let safeSourceId = metadata.sourceId.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        var totalChars = 0
        var exceptionSource: String?

        if !metadata.cosmeticExceptions.isEmpty {
            autoreleasepool {
                var exceptionsPayload: [[String: Any]] = []
                for ex in metadata.cosmeticExceptions {
                    exceptionsPayload.append([
                        "s": ex.selector,
                        "d": ex.domains
                    ])
                }
                let exceptionsData = (try? JSONSerialization.data(withJSONObject: exceptionsPayload)) ?? Data()
                let exceptionsJson = String(data: exceptionsData, encoding: .utf8) ?? "[]"
                let source = """
                (function() {
                    var core = window.__sb_ab_core__;
                    var token = '__sb_ab_ex_\(safeSourceId)__';
                    if (!core || window[token]) {
                        return;
                    }
                    window[token] = true;
                    core.exceptions = core.exceptions.concat(\(exceptionsJson));
                })();
                """
                totalChars += source.count
                exceptionSource = source
            }
        }

        let batches = cosmeticRuleBatches(metadata.cosmeticRules)
        var scriptSources: [String] = []

        for (index, rules) in batches.enumerated() {
            autoreleasepool {
                var globalList: [String] = []
                var withExcludes: [[String: Any]] = []
                var domainMap: [String: [String]] = [:]
                var domainWithExcludes: [String: [[String: Any]]] = [:]

                for rule in rules {
                    if rule.domains.isEmpty {
                        if rule.excludedDomains.isEmpty {
                            globalList.append(rule.selector)
                        } else {
                            withExcludes.append([
                                "s": rule.selector,
                                "x": rule.excludedDomains
                            ])
                        }
                    } else if rule.excludedDomains.isEmpty {
                        for d in rule.domains {
                            var existing = domainMap[d] ?? []
                            existing.append(rule.selector)
                            domainMap[d] = existing
                        }
                    } else {
                        for d in rule.domains {
                            var existing = domainWithExcludes[d] ?? []
                            existing.append([
                                "s": rule.selector,
                                "x": rule.excludedDomains
                            ])
                            domainWithExcludes[d] = existing
                        }
                    }
                }

                let gData = (try? JSONSerialization.data(withJSONObject: globalList)) ?? Data()
                let gJson = String(data: gData, encoding: .utf8) ?? "[]"

                let eData = (try? JSONSerialization.data(withJSONObject: withExcludes)) ?? Data()
                let eJson = String(data: eData, encoding: .utf8) ?? "[]"

                let dData = (try? JSONSerialization.data(withJSONObject: domainMap)) ?? Data()
                let dJson = String(data: dData, encoding: .utf8) ?? "{}"

                let deData = (try? JSONSerialization.data(withJSONObject: domainWithExcludes)) ?? Data()
                let deJson = String(data: deData, encoding: .utf8) ?? "{}"

                let batchIdentifier = "\(safeSourceId)_\(index)"

                let source = """
                (function() {
                    var core = window.__sb_ab_core__;
                    var token = '__sb_ab_\(batchIdentifier)__';
                    if (!core || window[token]) {
                        return;
                    }
                    window[token] = true;

                    (function() {
                        var g = \(gJson);
                        var e = \(eJson);
                        var d = \(dJson);
                        var de = \(deJson);

                        var targetSelectors = [];
                        function tryAdd(sel) {
                            if (!sel || core.seen[sel]) {
                                return;
                            }
                            core.seen[sel] = true;
                            if (!core.isWhitelisted(sel)) {
                                targetSelectors.push(sel);
                            }
                        }

                        function isHostExcluded(excludedList) {
                            if (!excludedList || excludedList.length === 0) {
                                return false;
                            }
                            for (var j = 0; j < excludedList.length; j++) {
                                var ex = excludedList[j];
                                if (core.host === ex || core.host.endsWith('.' + ex)) {
                                    return true;
                                }
                            }
                            return false;
                        }

                        for (var i = 0; i < g.length; i++) {
                            tryAdd(g[i]);
                        }

                        for (var i = 0; i < e.length; i++) {
                            var item = e[i];
                            if (!isHostExcluded(item.x)) {
                                tryAdd(item.s);
                            }
                        }

                        for (var i = 0; i < core.domainList.length; i++) {
                            var dm = core.domainList[i];
                            var list = d[dm];
                            if (list && list.length > 0) {
                                for (var j = 0; j < list.length; j++) {
                                    tryAdd(list[j]);
                                }
                            }
                            var exList = de[dm];
                            if (exList && exList.length > 0) {
                                for (var j = 0; j < exList.length; j++) {
                                    var exItem = exList[j];
                                    if (!isHostExcluded(exItem.x)) {
                                        tryAdd(exItem.s);
                                    }
                                }
                            }
                        }

                        if (targetSelectors.length === 0) {
                            return;
                        }

                        var cssBatch = [];
                        for (var i = 0; i < targetSelectors.length; i++) {
                            var sel = targetSelectors[i];
                            if (sel.indexOf(':has(') !== -1 && !core.supportsHas) {
                                core.addFallback(sel);
                            } else {
                                cssBatch.push(sel);
                            }
                        }

                        core.injectCss(cssBatch);
                    })();
                })();
                """

                totalChars += source.count
                scriptSources.append(source)
            }
        }

        return PreparedCosmeticScripts(
            sourceId: metadata.sourceId,
            contentHash: metadata.contentHash,
            ruleListIdentifiers: metadata.ruleListIdentifiers,
            exceptionSource: exceptionSource,
            scriptSources: scriptSources,
            totalChars: totalChars,
            index: builtIndex,
            genericSource: builtGenericSource
        )
    }

    func installPreparedCosmeticScripts(
        _ preparedItems: [PreparedCosmeticScripts],
        completion: (() -> Void)? = nil
    ) {
        let apply = {
            var didChangeAny = false
            for prepared in preparedItems {
                let exceptionScript = prepared.exceptionSource.map {
                    WKUserScript(
                        source: $0,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: false
                    )
                }
                let scripts = prepared.scriptSources.map {
                    WKUserScript(
                        source: $0,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: false
                    )
                }
                let genericEntry: (script: WKUserScript, bytes: Int)? = prepared.genericSource.map {
                    (
                        WKUserScript(
                            source: $0,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: false
                        ),
                        $0.utf8.count
                    )
                }

                self.stateLock.lock()
                if let currentMetadata = self.metadataBySource[prepared.sourceId],
                   currentMetadata.contentHash == prepared.contentHash &&
                   currentMetadata.ruleListIdentifiers == prepared.ruleListIdentifiers {
                    didChangeAny = true
                    if exceptionScript == nil && scripts.isEmpty {
                        self.cosmeticExceptionScriptsBySource.removeValue(forKey: prepared.sourceId)
                        self.cosmeticScriptsBySource.removeValue(forKey: prepared.sourceId)
                        self.cosmeticScriptCharsBySource.removeValue(forKey: prepared.sourceId)
                        self.cosmeticIndexBySource.removeValue(forKey: prepared.sourceId)
                        self.cosmeticGenericScriptsBySource.removeValue(forKey: prepared.sourceId)
                    } else {
                        if let exceptionScript = exceptionScript {
                            self.cosmeticExceptionScriptsBySource[prepared.sourceId] = exceptionScript
                        } else {
                            self.cosmeticExceptionScriptsBySource.removeValue(forKey: prepared.sourceId)
                        }
                        self.cosmeticScriptsBySource[prepared.sourceId] = scripts
                        self.cosmeticScriptCharsBySource[prepared.sourceId] = prepared.totalChars
                        let effectiveIndex = prepared.index ?? self.buildCosmeticSourceIndex(metadata: currentMetadata)
                        self.cosmeticIndexBySource[prepared.sourceId] = effectiveIndex
                        if let genericEntry = genericEntry {
                            self.cosmeticGenericScriptsBySource[prepared.sourceId] = genericEntry
                        } else {
                            self.cosmeticGenericScriptsBySource.removeValue(forKey: prepared.sourceId)
                        }
                    }
                }
                self.stateLock.unlock()
            }
            if didChangeAny {
                self.invalidateHostCosmeticCache()
            }
            completion?()
        }

        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func cosmeticRuleBatches(
        _ rules: [AdBlockCosmeticRule]
    ) -> [[AdBlockCosmeticRule]] {
        let chunkSize = 12000
        return stride(from: 0, to: rules.count, by: chunkSize).map {
            Array(rules[$0..<min($0 + chunkSize, rules.count)])
        }
    }
}
