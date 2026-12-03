import UIKit
import WebKit
import Darwin
import CryptoKit

struct AdBlockSubscription: Codable, Equatable {
    var id: String
    var name: String
    var urlString: String
    var isEnabled: Bool
    var lastUpdated: Date?
    var ruleCount: Int
}

struct AdBlockDebugSummary {
    let globalEnabled: Bool
    let hostEnabled: Bool
    let isReady: Bool
    let enabledSubscriptionCount: Int
    let totalSubscriptionCount: Int
    let inMemoryRuleListCount: Int
    let inMemoryCosmeticScriptCount: Int
    let inMemoryCosmeticScriptChars: Int
    let totalCompiledRuleCount: Int
}

struct AdBlockMemoryReport {
    var physicalFootprintBytes: UInt64
    var residentSizeBytes: UInt64
    var activeSubscriptionCount: Int
    var inMemoryRuleListCount: Int
    var inMemoryUserScriptCount: Int
    var inMemoryUserScriptChars: Int
    var metadataRuleCount: Int
    var diskStoreIdentifiers: [String]
    var orphanStoreIdentifiers: [String]
    var subscriptionFilesBytes: UInt64
    var tmpBytes: UInt64

    var physicalFootprintString: String {
        ByteCountFormatter.string(fromByteCount: Int64(physicalFootprintBytes), countStyle: .memory)
    }

    var residentSizeString: String {
        ByteCountFormatter.string(fromByteCount: Int64(residentSizeBytes), countStyle: .memory)
    }

    var subscriptionFilesSizeString: String {
        ByteCountFormatter.string(fromByteCount: Int64(subscriptionFilesBytes), countStyle: .file)
    }

    var tmpSizeString: String {
        ByteCountFormatter.string(fromByteCount: Int64(tmpBytes), countStyle: .file)
    }

    var userScriptsEstimatedSizeString: String {
        ByteCountFormatter.string(fromByteCount: Int64(inMemoryUserScriptChars * 2), countStyle: .memory)
    }
}

private func releaseSystemHeapPressure() {
    typealias PressureReliefFunction = @convention(c) (UnsafeMutableRawPointer?, Int) -> Int32
    if let handle = dlopen(nil, RTLD_NOW) {
        if let symbol = dlsym(handle, "malloc_zone_pressure_relief") {
            let function = unsafeBitCast(symbol, to: PressureReliefFunction.self)
            _ = function(nil, 0)
        }
        dlclose(handle)
    }
}

private func currentProcessMemory() -> (footprint: UInt64, resident: UInt64) {
    var vmInfo = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &vmInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let footprint = result == KERN_SUCCESS ? UInt64(vmInfo.phys_footprint) : 0

    var basicInfo = mach_task_basic_info()
    var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let basicResult = withUnsafeMutablePointer(to: &basicInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
        }
    }
    let resident = basicResult == KERN_SUCCESS ? UInt64(basicInfo.resident_size) : 0

    return (footprint, resident)
}

private func computeContentHash(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

final class AdBlockManager {
    static let shared = AdBlockManager()

    static let customSourceId = "__custom_rules__"

    private let enabledKey = "adblock_enabled_v2"
    private let subscriptionsKey = "adblock_subscriptions_v2"
    private let customRulesKey = "adblock_custom_rules_v2"
    private let legacyMetadataKey = "adblock_compiled_metadata_v9"
    private let legacyDiagnosticKey = "adblock_unsupported_rules_v1"
    private let metadataFileName = "adblock_compiled_metadata_v10.json"
    private let diagnosticFileName = "adblock_unsupported_rules_v10.json"
    private let identifierPrefix = "SimpleBrowserAdBlockV10"

    private let nativeRuleChunkSize = 40000
    private let maximumRulesPerChunk = 50000
    private let maximumCosmeticRulesPerSource = 300000
    private let cosmeticScriptPayloadLimit = 180000
    private let maximumCompilationDuration: TimeInterval = 180
    private let maximumSingleChunkDuration: TimeInterval = 45
    private let autoUpdateInterval: TimeInterval = 86400
    private let autoUpdateRetryCooldown: TimeInterval = 1800

    private let patternValidationCache = NSCache<NSString, NSNumber>()

    fileprivate struct CosmeticSourceIndex {
        var globalSelectors: [String]
        var globalWithExcludes: [(selector: String, excludedDomains: [String])]
        var domainSelectors: [String: [String]]
        var domainWithExcludes: [String: [(selector: String, excludedDomains: [String])]]
        var globalExceptions: [String]
        var domainExceptions: [String: [String]]
    }

    private final class CachedHostCosmeticScripts {
        let scripts: [WKUserScript]
        let totalUTF8Bytes: Int

        init(scripts: [WKUserScript], totalUTF8Bytes: Int) {
            self.scripts = scripts
            self.totalUTF8Bytes = totalUTF8Bytes
        }
    }

    private var attachedWebViews = NSHashTable<WKWebView>.weakObjects()
    private var appliedRuleListSignatureByController = NSMapTable<WKUserContentController, NSString>.weakToStrongObjects()
    private var compiledListsBySource: [String: [WKContentRuleList]] = [:]
    private var ruleListGeneration: Int = 0
    private var cosmeticExceptionScriptsBySource: [String: WKUserScript] = [:]
    private var cosmeticScriptsBySource: [String: [WKUserScript]] = [:]
    private var cosmeticScriptCharsBySource: [String: Int] = [:]
    private var cosmeticIndexBySource: [String: CosmeticSourceIndex] = [:]
    private var cosmeticGenericScriptsBySource: [String: (script: WKUserScript, bytes: Int)] = [:]
    private var cosmeticGeneration: Int = 0
    private let hostCosmeticCache = NSCache<NSString, CachedHostCosmeticScripts>()
    private var metadataBySource: [String: AdBlockCompiledSourceMetadata] = [:]
    private var unsupportedRulesBySource: [String: [AdBlockUnsupportedRule]] = [:]
    private var updatingSourceIds = Set<String>()
    private var updateStatusBySource: [String: String] = [:]
    private var lastAutoUpdateAttemptBySource: [String: Date] = [:]
    private let parseQueue = DispatchQueue(label: "SimpleBrowser.AdBlockParser", qos: .userInitiated)
    private let stateLock = NSLock()

    private(set) var isReady: Bool = false
    private var readyCallbacks: [() -> Void] = []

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
    var isEnabled: Bool {
        get {
            UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            bumpRuleListGeneration()
            applyRulesToAttachedWebViews()
            if newValue {
                checkAndAutoUpdateSubscriptions()
            }
        }
    }

    private init() {
        if UserDefaults.standard.object(forKey: enabledKey) == nil {
            UserDefaults.standard.set(true, forKey: enabledKey)
        }

        migrateCustomRulesIfNeeded()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            self?.markReadyOnMainThread()
        }

        parseQueue.async { [weak self] () -> Void in
            guard let self = self else { return }
            let meta = self.loadMetadata()
            let unsupp = self.loadUnsupportedRules()
            self.stateLock.lock()
            self.metadataBySource = meta
            self.unsupportedRulesBySource = unsupp
            self.stateLock.unlock()

            self.restorePersistedRules()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.checkAndAutoUpdateSubscriptions()
        }
    }

    func performWhenReady(_ action: @escaping () -> Void) {
        stateLock.lock()
        if isReady || !isEnabled {
            stateLock.unlock()
            DispatchQueue.main.async {
                action()
            }
            return
        }
        readyCallbacks.append(action)
        stateLock.unlock()
    }

    private func markReadyOnMainThread() {
        stateLock.lock()
        guard !isReady else {
            stateLock.unlock()
            return
        }
        isReady = true
        let callbacks = readyCallbacks
        readyCallbacks.removeAll()
        stateLock.unlock()

        for callback in callbacks {
            callback()
        }

        NotificationCenter.default.post(
            name: NSNotification.Name("SimpleAdBlockReadyNotification"),
            object: nil
        )
    }

    @objc private func handleAppDidBecomeActive() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.checkAndAutoUpdateSubscriptions()
        }
    }

    func checkAndAutoUpdateSubscriptions() {
        guard isEnabled else { return }

        let now = Date()
        let subscriptions = loadSubscriptions()

        let dueSubscriptions = subscriptions.filter { sub in
            guard sub.isEnabled else { return false }

            stateLock.lock()
            let isCurrentlyUpdating = updatingSourceIds.contains(sub.id)
            let lastAttempt = lastAutoUpdateAttemptBySource[sub.id]
            stateLock.unlock()

            if isCurrentlyUpdating {
                return false
            }

            if let lastAttempt = lastAttempt, now.timeIntervalSince(lastAttempt) < autoUpdateRetryCooldown {
                return false
            }

            guard let lastUpdated = sub.lastUpdated else {
                return true
            }

            return now.timeIntervalSince(lastUpdated) >= autoUpdateInterval
        }

        guard !dueSubscriptions.isEmpty else { return }
        autoUpdateSequentially(subscriptions: dueSubscriptions, index: 0)
    }

    private func autoUpdateSequentially(subscriptions: [AdBlockSubscription], index: Int) {
        guard index < subscriptions.count, isEnabled else { return }

        let sub = subscriptions[index]
        let now = Date()

        stateLock.lock()
        let isCurrentlyUpdating = updatingSourceIds.contains(sub.id)
        if !isCurrentlyUpdating {
            lastAutoUpdateAttemptBySource[sub.id] = now
        }
        stateLock.unlock()

        if isCurrentlyUpdating {
            autoUpdateSequentially(subscriptions: subscriptions, index: index + 1)
            return
        }

        fetchSubscription(sub) { [weak self] _, _, _ in
            self?.autoUpdateSequentially(subscriptions: subscriptions, index: index + 1)
        }
    }

    func loadSubscriptions() -> [AdBlockSubscription] {
        guard let data = UserDefaults.standard.data(forKey: subscriptionsKey),
              let items = try? JSONDecoder().decode([AdBlockSubscription].self, from: data) else {
            return []
        }

        return items
    }

    func saveSubscriptions(_ subscriptions: [AdBlockSubscription]) {
        guard let data = try? JSONEncoder().encode(subscriptions) else {
            return
        }

        UserDefaults.standard.set(data, forKey: subscriptionsKey)
    }

    func toggleSubscription(id: String, isEnabled: Bool) {
        var subscriptions = loadSubscriptions()
        if let idx = subscriptions.firstIndex(where: { $0.id == id }) {
            subscriptions[idx].isEnabled = isEnabled
            saveSubscriptions(subscriptions)
            bumpRuleListGeneration()
            invalidateHostCosmeticCache()
            if isEnabled {
                compileSource(id: id, completion: nil)
                checkAndAutoUpdateSubscriptions()
            } else {
                deactivateSource(id: id)
            }
        }
    }

    private func customRulesFileURL() -> URL {
        storageDirectoryURL().appendingPathComponent("custom_rules_v2.txt")
    }

    private func migrateCustomRulesIfNeeded() {
        let fileURL = customRulesFileURL()
        guard !FileManager.default.fileExists(atPath: fileURL.path),
              let legacyRules = UserDefaults.standard.string(forKey: customRulesKey) else {
            return
        }
        try? legacyRules.write(to: fileURL, atomically: true, encoding: .utf8)
        UserDefaults.standard.removeObject(forKey: customRulesKey)
    }

    func getCustomRules() -> String {
        migrateCustomRulesIfNeeded()
        return (try? String(contentsOf: customRulesFileURL(), encoding: .utf8)) ?? ""
    }

    func restoreCustomRulesFromBackup(_ rules: String) {
        try? rules.write(to: customRulesFileURL(), atomically: true, encoding: .utf8)
        UserDefaults.standard.removeObject(forKey: customRulesKey)
    }

    func saveCustomRules(
        _ rules: String,
        completion: ((Bool, String?) -> Void)? = nil
    ) {
        stateLock.lock()
        let isUpdating = updatingSourceIds.contains(Self.customSourceId)
        stateLock.unlock()

        guard !isUpdating else {
            completion?(false, "自定义规则正在保存")
            return
        }

        do {
            try rules.write(to: customRulesFileURL(), atomically: true, encoding: .utf8)
            UserDefaults.standard.removeObject(forKey: customRulesKey)
        } catch {
            completion?(false, "自定义规则保存失败：\(error.localizedDescription)")
            return
        }

        setUpdateStatus(
            sourceId: Self.customSourceId,
            status: "正在解析自定义规则…"
        )

        compileSource(id: Self.customSourceId) { [weak self] success, message in
            self?.setUpdateStatus(
                sourceId: Self.customSourceId,
                status: nil
            )
            completion?(success, message)
        }
    }

    func updateSubscription(id: String, name: String, urlString: String) {
        var subscriptions = loadSubscriptions()

        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            return
        }

        let resolvedURLString = parseValidURL(from: urlString)?.absoluteString ?? urlString
        subscriptions[index].name = name
        subscriptions[index].urlString = resolvedURLString
        saveSubscriptions(subscriptions)
    }

    func addSubscription(name: String, urlString: String) -> AdBlockSubscription {
        let resolvedURLString = parseValidURL(from: urlString)?.absoluteString ?? urlString
        let subscription = AdBlockSubscription(
            id: UUID().uuidString,
            name: name,
            urlString: resolvedURLString,
            isEnabled: true,
            lastUpdated: nil,
            ruleCount: 0
        )

        var subscriptions = loadSubscriptions()
        subscriptions.append(subscription)
        saveSubscriptions(subscriptions)

        return subscription
    }

    func deleteSubscription(id: String) {
        var subscriptions = loadSubscriptions()
        subscriptions.removeAll { $0.id == id }
        saveSubscriptions(subscriptions)
        deactivateSource(id: id)

        let fileURL = subscriptionFileURL(id: id)
        try? FileManager.default.removeItem(at: fileURL)

        cleanTemporaryArtifacts()
        releaseSystemHeapPressure()
    }

    func isUpdating(sourceId: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return updatingSourceIds.contains(sourceId)
    }

    func ruleCount(sourceId: String) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return metadataBySource[sourceId]?.ruleCount ?? 0
    }

    func unsupportedRuleCount(sourceId: String) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return unsupportedRulesBySource[sourceId]?.count ?? 0
    }

    func unsupportedRulesText(sourceId: String) -> String {
        stateLock.lock()
        let rules = unsupportedRulesBySource[sourceId] ?? []
        stateLock.unlock()

        guard !rules.isEmpty else {
            return "没有检测到不兼容规则。"
        }

        return rules.enumerated().map { index, item in
            let errorText = item.errorDescription.isEmpty ? "未返回具体错误" : item.errorDescription

            return """
            [\(index + 1)]
            原始规则:
            \(item.rawRule)

            转换后的 WebKit 规则:
            \(item.compiledJSON)

            编译错误:
            \(errorText)
            """
        }.joined(separator: "\n\n--------------------\n\n")
    }

    func clearUnsupportedRules(sourceId: String) {
        stateLock.lock()
        unsupportedRulesBySource.removeValue(forKey: sourceId)
        let copy = unsupportedRulesBySource
        stateLock.unlock()
        saveUnsupportedRules(copy)
    }

    func updateStatus(sourceId: String) -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return updateStatusBySource[sourceId]
    }

    private func setUpdateStatus(
        sourceId: String,
        status: String?
    ) {
        stateLock.lock()
        if let status = status {
            updateStatusBySource[sourceId] = status
        } else {
            updateStatusBySource.removeValue(forKey: sourceId)
        }
        stateLock.unlock()
    }

    func shouldBlock(for host: String?) -> Bool {
        guard isEnabled else {
            return false
        }

        if let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return DomainSettingsStore.shared.getBool(domain: host, setting: "adBlock", defaultVal: true)
        }

        return true
    }

    private func bumpRuleListGeneration() {
        stateLock.lock()
        ruleListGeneration += 1
        stateLock.unlock()
    }

    private func invalidateHostCosmeticCache() {
        stateLock.lock()
        cosmeticGeneration += 1
        stateLock.unlock()
        hostCosmeticCache.removeAllObjects()
    }

    func currentCosmeticGeneration() -> Int {
        stateLock.lock()
        let gen = cosmeticGeneration
        stateLock.unlock()
        return gen
    }

    private func buildCosmeticSourceIndex(metadata: AdBlockCompiledSourceMetadata) -> CosmeticSourceIndex {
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
                            if (!core || window.__sb_ab_host_ex__) return;
                            window.__sb_ab_host_ex__ = true;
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
                            if (!core || window.__sb_ab_host_rules__) return;
                            if (core.host !== targetHost && !core.host.endsWith('.' + targetHost)) return;
                            window.__sb_ab_host_rules__ = true;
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

    func reloadAfterBackupRestore() {
        let customText = getCustomRules().trimmingCharacters(in: .whitespacesAndNewlines)
        if !customText.isEmpty {
            compileSource(id: Self.customSourceId, completion: nil)
        } else {
            deactivateSource(id: Self.customSourceId)
        }

        let enabledSubs = loadSubscriptions().filter { $0.isEnabled }
        let localSourceIds = enabledSubs.compactMap { sub -> String? in
            FileManager.default.fileExists(atPath: subscriptionFileURL(id: sub.id).path) ? sub.id : nil
        }
        if !localSourceIds.isEmpty {
            compileSourcesSequentially(localSourceIds, index: 0)
        }

        applyRulesToAttachedWebViews()
        checkAndAutoUpdateSubscriptions()
    }

    func registerAttachedWebView(_ webView: WKWebView) {
        attachedWebViews.add(webView)
    }

    @discardableResult
    func configureContentRuleLists(on controller: WKUserContentController, targetHost: String?) -> Bool {
        let shouldBlockHost = shouldBlock(for: targetHost)
        let enabledSubs = Set(loadSubscriptions().filter { $0.isEnabled }.map { $0.id })

        stateLock.lock()
        let generation = ruleListGeneration
        let compiledListsCopy = compiledListsBySource
        stateLock.unlock()

        let signature = "\(generation)|\(shouldBlockHost ? 1 : 0)" as NSString
        appliedRuleListSignatureByController.setObject(signature, forKey: controller)

        guard shouldBlockHost else {
            return false
        }

        for sourceId in compiledListsCopy.keys.sorted() {
            if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                continue
            }
            for ruleList in compiledListsCopy[sourceId] ?? [] {
                controller.add(ruleList)
            }
        }
        return true
    }

    func attach(to webView: WKWebView) {
        attachedWebViews.add(webView)
        applyRules(to: webView)
    }

    func detach(from webView: WKWebView) {
        attachedWebViews.remove(webView)
    }

    func applyRules(to webView: WKWebView, targetHost: String? = nil, force: Bool = false) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self, weak webView] in
                guard let self = self, let webView = webView else { return }
                self.applyRules(to: webView, targetHost: targetHost, force: force)
            }
            return
        }

        let controller = webView.configuration.userContentController
        let effectiveHost = targetHost ?? webView.url?.host
        let shouldBlockHost = shouldBlock(for: effectiveHost)

        stateLock.lock()
        let generation = ruleListGeneration
        let compiledListsCopy = compiledListsBySource
        stateLock.unlock()

        let targetSignature = "\(generation)|\(shouldBlockHost ? 1 : 0)" as NSString
        let currentSignature = appliedRuleListSignatureByController.object(forKey: controller)

        defer {
            var userInfo: [AnyHashable: Any] = [:]
            if let effectiveHost = effectiveHost, !effectiveHost.isEmpty {
                userInfo["host"] = effectiveHost
            }
            NotificationCenter.default.post(
                name: NSNotification.Name("SimpleAdBlockRulesApplied"),
                object: webView,
                userInfo: userInfo.isEmpty ? nil : userInfo
            )
        }

        if !force && currentSignature == targetSignature {
            return
        }

        controller.removeAllContentRuleLists()
        appliedRuleListSignatureByController.setObject(targetSignature, forKey: controller)

        guard shouldBlockHost else {
            return
        }

        let enabledSubs = Set(loadSubscriptions().filter { $0.isEnabled }.map { $0.id })

        for sourceId in compiledListsCopy.keys.sorted() {
            if sourceId != Self.customSourceId && !enabledSubs.contains(sourceId) {
                continue
            }
            for ruleList in compiledListsCopy[sourceId] ?? [] {
                controller.add(ruleList)
            }
        }
    }

    private func applyRulesToAttachedWebViews() {
        let applyBlock = { [weak self] in
            guard let self = self else { return }
            for webView in self.attachedWebViews.allObjects {
                self.applyRules(to: webView)
            }
        }
        if Thread.isMainThread {
            applyBlock()
        } else {
            DispatchQueue.main.async(execute: applyBlock)
        }
    }

    private func isLocalOrPrivateURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        let parts = host.split(separator: ".")
        guard parts.count == 4, let first = Int(parts[0]), let second = Int(parts[1]) else {
            return false
        }
        if first == 10 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 192 && second == 168 { return true }
        if first == 127 { return true }
        return false
    }

    private func parseValidURL(from urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed), url.scheme != nil, url.host != nil {
            return url
        }

        let parts = trimmed.components(separatedBy: "?")
        let basePart = parts[0]
        let queryPart = parts.count > 1 ? parts[1...].joined(separator: "?") : nil

        var encodedBase = ""
        let pathAllowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: ":/"))
        if let encBase = basePart.addingPercentEncoding(withAllowedCharacters: pathAllowed) {
            encodedBase = encBase
        } else {
            encodedBase = basePart
        }

        var fullString = encodedBase
        if let query = queryPart {
            let queryAllowed = CharacterSet.urlQueryAllowed
            let encQuery = query.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? query
            fullString += "?" + encQuery
        }

        if let url = URL(string: fullString), url.scheme != nil, url.host != nil {
            return url
        }

        let decoded = trimmed.removingPercentEncoding ?? trimmed
        if let encoded = decoded.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded), url.scheme != nil, url.host != nil {
            return url
        }
        return nil
    }

    private func looksLikeHTMLDocument(_ text: String) -> Bool {
        let prefix = String(text.prefix(1024))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if prefix.hasPrefix("<!doctype html") ||
           prefix.hasPrefix("<html") ||
           prefix.hasPrefix("<head") ||
           prefix.hasPrefix("<body") ||
           prefix.hasPrefix("<script") ||
           prefix.hasPrefix("<?xml") {
            return true
        }
        if prefix.contains("<html") && (prefix.contains("<head") || prefix.contains("<body")) {
            return true
        }
        return false
    }

    private func processDownloadedRuleText(
        _ text: String,
        subscription: AdBlockSubscription,
        completion: @escaping (Bool, Int, String?) -> Void
    ) {
        let normalizedText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let trimmed = normalizedText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            DispatchQueue.main.async {
                self.stateLock.lock()
                self.updatingSourceIds.remove(subscription.id)
                self.stateLock.unlock()
                self.setUpdateStatus(sourceId: subscription.id, status: nil)
                completion(false, 0, "订阅内容不是有效文本")
            }
            return
        }

        if looksLikeHTMLDocument(trimmed) {
            DispatchQueue.main.async {
                self.stateLock.lock()
                self.updatingSourceIds.remove(subscription.id)
                self.stateLock.unlock()
                self.setUpdateStatus(sourceId: subscription.id, status: nil)
                completion(false, 0, "订阅地址返回了网页(HTML)而非纯文本规则，请确认使用了原始(Raw)链接")
            }
            return
        }

        let hash = computeContentHash(normalizedText)
        self.stateLock.lock()
        let existingMetadata = self.metadataBySource[subscription.id]
        let existingLists = self.compiledListsBySource[subscription.id]
        self.stateLock.unlock()

        let hasAllExpectedLists = existingMetadata.map { meta in
            meta.ruleListIdentifiers.count == (existingLists?.count ?? 0) &&
            (!meta.ruleListIdentifiers.isEmpty || !meta.cosmeticRules.isEmpty || !meta.cosmeticExceptions.isEmpty)
        } ?? false

        if let meta = existingMetadata, meta.contentHash == hash, hasAllExpectedLists {
            DispatchQueue.main.async {
                self.stateLock.lock()
                self.updatingSourceIds.remove(subscription.id)
                self.stateLock.unlock()
                self.setUpdateStatus(sourceId: subscription.id, status: nil)

                var subscriptions = self.loadSubscriptions()
                if let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) {
                    subscriptions[index].lastUpdated = Date()
                    subscriptions[index].ruleCount = meta.ruleCount
                    self.saveSubscriptions(subscriptions)
                }
                completion(true, meta.ruleCount, nil)
            }
            return
        }

        do {
            try normalizedText.write(
                to: self.subscriptionFileURL(id: subscription.id),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            DispatchQueue.main.async {
                self.stateLock.lock()
                self.updatingSourceIds.remove(subscription.id)
                self.stateLock.unlock()
                self.setUpdateStatus(sourceId: subscription.id, status: nil)
                completion(false, 0, "订阅文件保存失败：\(error.localizedDescription)")
            }
            return
        }

        self.setUpdateStatus(
            sourceId: subscription.id,
            status: "正在解析规则…"
        )

        self.compileSource(id: subscription.id, isAlreadyUpdating: true) { success, message in
            DispatchQueue.main.async {
                self.stateLock.lock()
                self.updatingSourceIds.remove(subscription.id)
                self.stateLock.unlock()
                self.setUpdateStatus(sourceId: subscription.id, status: nil)

                let count = self.ruleCount(sourceId: subscription.id)

                if success {
                    var subscriptions = self.loadSubscriptions()
                    if let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) {
                        subscriptions[index].lastUpdated = Date()
                        subscriptions[index].ruleCount = count
                        self.saveSubscriptions(subscriptions)
                    }
                }

                completion(success, count, message)
            }
        }
    }

    func fetchSubscription(
        _ subscription: AdBlockSubscription,
        completion: @escaping (Bool, Int, String?) -> Void
    ) {
        stateLock.lock()
        if updatingSourceIds.contains(subscription.id) {
            stateLock.unlock()
            completion(false, 0, "该订阅正在更新，请等待当前任务结束")
            return
        }
        updatingSourceIds.insert(subscription.id)
        lastAutoUpdateAttemptBySource[subscription.id] = Date()
        stateLock.unlock()

        guard let url = parseValidURL(from: subscription.urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            stateLock.lock()
            updatingSourceIds.remove(subscription.id)
            stateLock.unlock()
            completion(false, 0, "订阅地址无效")
            return
        }

        setUpdateStatus(
            sourceId: subscription.id,
            status: "正在下载订阅…"
        )

        if isLocalOrPrivateURL(url) {
            WebKitRuleDownloader.shared.downloadRuleText(from: url) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let text):
                    self.processDownloadedRuleText(text, subscription: subscription, completion: completion)
                case .failure(let error):
                    DispatchQueue.main.async {
                        self.stateLock.lock()
                        self.updatingSourceIds.remove(subscription.id)
                        self.stateLock.unlock()
                        self.setUpdateStatus(sourceId: subscription.id, status: nil)
                        completion(false, 0, error.localizedDescription)
                    }
                }
            }
            return
        }

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 1800
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.httpMaximumConnectionsPerHost = 6

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 60
        )

        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh-Hans;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let session = URLSession(configuration: configuration)
        session.dataTask(with: request) { [weak self] data, response, error in
            session.finishTasksAndInvalidate()
            guard let self = self else { return }

            if let error = error {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && (ns.code == NSURLErrorNotConnectedToInternet || ns.code == -1009 || ns.code == NSURLErrorCannotConnectToHost) {
                    WebKitRuleDownloader.shared.downloadRuleText(from: url) { [weak self] result in
                        guard let self = self else { return }
                        switch result {
                        case .success(let text):
                            self.processDownloadedRuleText(text, subscription: subscription, completion: completion)
                        case .failure(let fallbackError):
                            DispatchQueue.main.async {
                                self.stateLock.lock()
                                self.updatingSourceIds.remove(subscription.id)
                                self.stateLock.unlock()
                                self.setUpdateStatus(sourceId: subscription.id, status: nil)
                                completion(false, 0, fallbackError.localizedDescription)
                            }
                        }
                    }
                    return
                }

                DispatchQueue.main.async {
                    self.stateLock.lock()
                    self.updatingSourceIds.remove(subscription.id)
                    self.stateLock.unlock()
                    self.setUpdateStatus(sourceId: subscription.id, status: nil)
                    completion(false, 0, error.localizedDescription)
                }
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                DispatchQueue.main.async {
                    self.stateLock.lock()
                    self.updatingSourceIds.remove(subscription.id)
                    self.stateLock.unlock()
                    self.setUpdateStatus(sourceId: subscription.id, status: nil)
                    completion(false, 0, "服务器未返回 HTTP 响应")
                }
                return
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                DispatchQueue.main.async {
                    self.stateLock.lock()
                    self.updatingSourceIds.remove(subscription.id)
                    self.stateLock.unlock()
                    self.setUpdateStatus(sourceId: subscription.id, status: nil)
                    completion(false, 0, "服务器返回 HTTP \(httpResponse.statusCode)")
                }
                return
            }

            guard let data = data, !data.isEmpty else {
                DispatchQueue.main.async {
                    self.stateLock.lock()
                    self.updatingSourceIds.remove(subscription.id)
                    self.stateLock.unlock()
                    self.setUpdateStatus(sourceId: subscription.id, status: nil)
                    completion(false, 0, "订阅内容为空")
                }
                return
            }

            let text = String(decoding: data, as: UTF8.self)
            self.processDownloadedRuleText(text, subscription: subscription, completion: completion)
        }.resume()
    }

    private func compileSourcesSequentially(_ sourceIds: [String], index: Int) {
        guard index < sourceIds.count else { return }
        let sourceId = sourceIds[index]
        compileSource(id: sourceId) { [weak self] _, _ in
            self?.compileSourcesSequentially(sourceIds, index: index + 1)
        }
    }

    private func cleanupLegacyCompiledRuleLists() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            WKContentRuleListStore.default().getAvailableContentRuleListIdentifiers { identifiers in
                guard let identifiers = identifiers else { return }
                for identifier in identifiers {
                    if !identifier.hasPrefix(self.identifierPrefix) {
                        WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier, completionHandler: { _ in })
                    }
                }
            }
        }
    }

    private func restorePersistedRules() {
        parseQueue.async { [weak self] in
            guard let self = self else { return }

            self.stateLock.lock()
            let metadataCopy = self.metadataBySource
            self.stateLock.unlock()

            guard !metadataCopy.isEmpty else {
                UserDefaults.standard.removeObject(forKey: self.legacyMetadataKey)
                UserDefaults.standard.removeObject(forKey: self.legacyDiagnosticKey)
                self.cleanupLegacyCompiledRuleLists()

                var localSourcesToRecompile: [String] = []
                for sub in self.loadSubscriptions() where sub.isEnabled {
                    if FileManager.default.fileExists(atPath: self.subscriptionFileURL(id: sub.id).path) {
                        localSourcesToRecompile.append(sub.id)
                    }
                }
                if !self.getCustomRules().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    localSourcesToRecompile.append(Self.customSourceId)
                }

                DispatchQueue.main.async {
                    self.markReadyOnMainThread()
                }

                if !localSourcesToRecompile.isEmpty {
                    self.compileSourcesSequentially(localSourcesToRecompile, index: 0)
                }
                return
            }

            let preparedCosmetic = metadataCopy.values.map {
                self.prepareCosmeticScripts(metadata: $0)
            }

            let overallGroup = DispatchGroup()
            let lock = NSLock()
            var allLoadedLists: [String: [WKContentRuleList]] = [:]
            var sourcesNeedingRecompile: [String] = []

            for (sourceId, metadata) in metadataCopy {
                if metadata.ruleListIdentifiers.isEmpty {
                    continue
                }

                overallGroup.enter()
                self.loadRuleListsParallel(identifiers: metadata.ruleListIdentifiers) { lists in
                    lock.lock()
                    if lists.count == metadata.ruleListIdentifiers.count {
                        allLoadedLists[sourceId] = lists
                    } else {
                        sourcesNeedingRecompile.append(sourceId)
                    }
                    lock.unlock()
                    overallGroup.leave()
                }
            }

            overallGroup.notify(queue: self.parseQueue) { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                for (sourceId, lists) in allLoadedLists {
                    self.compiledListsBySource[sourceId] = lists
                }
                self.ruleListGeneration += 1
                self.stateLock.unlock()

                DispatchQueue.main.async {
                    self.installPreparedCosmeticScripts(preparedCosmetic)
                    self.applyRulesToAttachedWebViews()
                    self.markReadyOnMainThread()
                }

                if !sourcesNeedingRecompile.isEmpty {
                    self.compileSourcesSequentially(sourcesNeedingRecompile, index: 0)
                }
            }
        }
    }

    private func loadRuleListsParallel(
        identifiers: [String],
        completion: @escaping ([WKContentRuleList]) -> Void
    ) {
        guard !identifiers.isEmpty else {
            completion([])
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var results: [String: WKContentRuleList] = [:]

        for id in identifiers {
            group.enter()
            DispatchQueue.main.async {
                WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: id) { ruleList, _ in
                    if let ruleList = ruleList {
                        lock.lock()
                        results[id] = ruleList
                        lock.unlock()
                    }
                    group.leave()
                }
            }
        }

        group.notify(queue: parseQueue) {
            let ordered = identifiers.compactMap { results[$0] }
            completion(ordered)
        }
    }

    private func removeOldRuleLists(for sourceId: String) {
        stateLock.lock()
        let oldIdentifiers = metadataBySource[sourceId]?.ruleListIdentifiers ?? []
        stateLock.unlock()

        guard !oldIdentifiers.isEmpty else { return }

        DispatchQueue.main.async {
            for identifier in oldIdentifiers {
                WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier, completionHandler: { _ in })
            }
        }
    }

    private func compileSource(
        id sourceId: String,
        isAlreadyUpdating: Bool = false,
        completion: ((Bool, String?) -> Void)?
    ) {
        stateLock.lock()
        if !isAlreadyUpdating && updatingSourceIds.contains(sourceId) {
            stateLock.unlock()
            completion?(false, "该规则源正在更新")
            return
        }
        updatingSourceIds.insert(sourceId)
        stateLock.unlock()

        guard let text = sourceText(id: sourceId) else {
            deactivateSource(id: sourceId)
            completion?(true, nil)
            return
        }

        if updateStatus(sourceId: sourceId) == nil {
            setUpdateStatus(
                sourceId: sourceId,
                status: "正在解析规则…"
            )
        }

        parseQueue.async { [weak self] in
            guard let self = self else { return }

            let payload: AdBlockSourcePayload = autoreleasepool {
                self.buildSourcePayloadParallel(text: text)
            }

            self.setUpdateStatus(
                sourceId: sourceId,
                status: "正在编译规则…"
            )

            self.compilePayload(
                payload,
                sourceId: sourceId,
                completion: completion
            )
        }
    }

    private func compilePayload(
        _ payload: AdBlockSourcePayload,
        sourceId: String,
        completion: ((Bool, String?) -> Void)?
    ) {
        let version = UUID().uuidString.replacingOccurrences(of: "-", with: "")

        guard !payload.networkChunks.isEmpty else {
            removeOldRuleLists(for: sourceId)

            let metadata = AdBlockCompiledSourceMetadata(
                sourceId: sourceId,
                ruleListIdentifiers: [],
                ruleCount: payload.ruleCount,
                skippedRuleCount: payload.skippedRuleCount,
                cosmeticRules: payload.cosmeticRules,
                cosmeticExceptions: payload.cosmeticExceptions,
                contentHash: payload.contentHash
            )

            stateLock.lock()
            metadataBySource[sourceId] = metadata
            compiledListsBySource.removeValue(forKey: sourceId)
            ruleListGeneration += 1
            cosmeticScriptCharsBySource.removeValue(forKey: sourceId)
            unsupportedRulesBySource[sourceId] = []
            let metaCopy = metadataBySource
            let unsuppCopy = unsupportedRulesBySource
            updatingSourceIds.remove(sourceId)
            stateLock.unlock()

            saveMetadata(metaCopy)
            saveUnsupportedRules(unsuppCopy)

            parseQueue.async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async {
                        completion?(false, nil)
                    }
                    return
                }
                let prepared = self.prepareCosmeticScripts(metadata: metadata)
                DispatchQueue.main.async { [weak self] in
                    self?.installPreparedCosmeticScripts([prepared])
                    self?.setUpdateStatus(sourceId: sourceId, status: nil)
                    self?.applyRulesToAttachedWebViews()
                    self?.cleanTemporaryArtifacts()
                    releaseSystemHeapPressure()

                    let message = payload.skippedRuleCount > 0
                        ? "已更新，跳过 \(payload.skippedRuleCount) 条不兼容规则"
                        : nil

                    completion?(true, message)
                }
            }
            return
        }

        let deadline = Date().addingTimeInterval(maximumCompilationDuration)

        stateLock.lock()
        unsupportedRulesBySource[sourceId] = []
        stateLock.unlock()

        compileChunks(
            payload.networkChunks,
            sourceId: sourceId,
            version: version,
            index: 0,
            lists: [],
            identifiers: [],
            deadline: deadline
        ) { [weak self] lists, identifiers in
            guard let self = self else { return }

            if lists.isEmpty {
                self.stateLock.lock()
                self.updatingSourceIds.remove(sourceId)
                let unsuppCopy = self.unsupportedRulesBySource
                self.stateLock.unlock()
                self.saveUnsupportedRules(unsuppCopy)
                self.setUpdateStatus(sourceId: sourceId, status: nil)
                DispatchQueue.main.async {
                    completion?(false, "网络规则编译超时或全部规则块不兼容，已保留原有规则")
                }
                return
            }

            self.removeOldRuleLists(for: sourceId)

            let metadata = AdBlockCompiledSourceMetadata(
                sourceId: sourceId,
                ruleListIdentifiers: identifiers,
                ruleCount: payload.ruleCount,
                skippedRuleCount: payload.skippedRuleCount + self.unsupportedRuleCount(sourceId: sourceId),
                cosmeticRules: payload.cosmeticRules,
                cosmeticExceptions: payload.cosmeticExceptions,
                contentHash: payload.contentHash
            )

            self.stateLock.lock()
            self.metadataBySource[sourceId] = metadata
            self.compiledListsBySource[sourceId] = lists
            self.ruleListGeneration += 1
            self.updatingSourceIds.remove(sourceId)
            let metaCopy = self.metadataBySource
            let unsuppCopy = self.unsupportedRulesBySource
            self.stateLock.unlock()

            self.saveMetadata(metaCopy)
            self.saveUnsupportedRules(unsuppCopy)

            self.parseQueue.async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async {
                        completion?(false, nil)
                    }
                    return
                }
                let prepared = self.prepareCosmeticScripts(metadata: metadata)
                DispatchQueue.main.async { [weak self] in
                    self?.installPreparedCosmeticScripts([prepared])
                    self?.setUpdateStatus(sourceId: sourceId, status: nil)
                    self?.applyRulesToAttachedWebViews()
                    self?.cleanTemporaryArtifacts()
                    releaseSystemHeapPressure()

                    let unsupportedCount = self?.unsupportedRuleCount(sourceId: sourceId) ?? 0
                    let skipped = metadata.skippedRuleCount

                    let message: String?
                    if unsupportedCount > 0 {
                        message = "已更新，\(unsupportedCount) 条规则未通过 WebKit 编译，可在规则管理页查看详情。"
                    } else if skipped > 0 {
                        message = "已更新，跳过 \(skipped) 条无法转换的规则。"
                    } else {
                        message = nil
                    }

                    completion?(true, message)
                }
            }
        }
    }

    private func compileChunks(
        _ chunks: [[AdBlockNetworkRule]],
        sourceId: String,
        version: String,
        index: Int,
        lists: [WKContentRuleList],
        identifiers: [String],
        deadline: Date,
        completion: @escaping ([WKContentRuleList], [String]) -> Void
    ) {
        guard index < chunks.count else {
            completion(lists, identifiers)
            return
        }

        guard Date() < deadline else {
            let remainingRules = chunks[index...].flatMap { $0 }
            for rule in remainingRules.prefix(50) {
                recordUnsupportedRule(
                    sourceId: sourceId,
                    rule: rule,
                    error: "总编译超时，未提交给 WebKit 编译"
                )
            }
            completion(lists, identifiers)
            return
        }

        setUpdateStatus(
            sourceId: sourceId,
            status: "正在编译规则 \(index + 1)/\(chunks.count)…"
        )

        compileRuleGroup(
            chunks[index],
            sourceId: sourceId,
            version: version,
            groupIdentifier: "\(index)",
            deadline: deadline,
            depth: 0
        ) { [weak self] ruleLists, ruleIdentifiers in
            guard let self = self else { return }
            self.compileChunks(
                chunks,
                sourceId: sourceId,
                version: version,
                index: index + 1,
                lists: lists + ruleLists,
                identifiers: identifiers + ruleIdentifiers,
                deadline: deadline,
                completion: completion
            )
        }
    }

    private func compileRuleGroup(
        _ rules: [AdBlockNetworkRule],
        sourceId: String,
        version: String,
        groupIdentifier: String,
        deadline: Date,
        depth: Int,
        completion: @escaping ([WKContentRuleList], [String]) -> Void
    ) {
        guard !rules.isEmpty else {
            completion([], [])
            return
        }

        guard Date() < deadline else {
            for rule in rules.prefix(20) {
                recordUnsupportedRule(
                    sourceId: sourceId,
                    rule: rule,
                    error: "编译超时"
                )
            }
            completion([], [])
            return
        }

        guard let json = autoreleasepool(invoking: { jsonString(from: rules.map(\.compiledRule)) }) else {
            for rule in rules.prefix(20) {
                recordUnsupportedRule(
                    sourceId: sourceId,
                    rule: rule,
                    error: "无法生成 JSON"
                )
            }
            completion([], [])
            return
        }

        let identifier = "\(identifierPrefix).\(sourceId.replacingOccurrences(of: "-", with: "")).\(version).\(groupIdentifier)"
        let gate = AdBlockChunkCompilationGate()

        func resolve(ruleList: WKContentRuleList?, error: Error?) {
            gate.resolve {
                guard let ruleList = ruleList else {
                    if rules.count == 1 || depth >= 16 {
                        for rule in rules.prefix(10) {
                            self.recordUnsupportedRule(
                                sourceId: sourceId,
                                rule: rule,
                                error: self.compilerErrorDescription(error)
                            )
                        }
                        completion([], [])
                        return
                    }

                    let middle = rules.count / 2
                    let left = Array(rules[..<middle])
                    let right = Array(rules[middle...])

                    self.compileRuleGroup(
                        left,
                        sourceId: sourceId,
                        version: version,
                        groupIdentifier: "\(groupIdentifier)L",
                        deadline: deadline,
                        depth: depth + 1
                    ) { leftLists, leftIdentifiers in
                        self.compileRuleGroup(
                            right,
                            sourceId: sourceId,
                            version: version,
                            groupIdentifier: "\(groupIdentifier)R",
                            deadline: deadline,
                            depth: depth + 1
                        ) { rightLists, rightIdentifiers in
                            completion(
                                leftLists + rightLists,
                                leftIdentifiers + rightIdentifiers
                            )
                        }
                    }
                    return
                }
                completion([ruleList], [identifier])
            }
        }

        let remainingTime = max(2.0, deadline.timeIntervalSinceNow)
        let chunkTimeout = min(maximumSingleChunkDuration, remainingTime)

        DispatchQueue.main.asyncAfter(deadline: .now() + chunkTimeout) {
            resolve(
                ruleList: nil,
                error: NSError(
                    domain: "AdBlockCompiler",
                    code: -1001,
                    userInfo: [NSLocalizedDescriptionKey: "单块编译超时"]
                )
            )
        }

        DispatchQueue.main.async {
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { ruleList, error in
                resolve(ruleList: ruleList, error: error)
            }
        }
    }

    private func deactivateSource(id sourceId: String) {
        removeOldRuleLists(for: sourceId)
        stateLock.lock()
        metadataBySource.removeValue(forKey: sourceId)
        compiledListsBySource.removeValue(forKey: sourceId)
        ruleListGeneration += 1
        cosmeticExceptionScriptsBySource.removeValue(forKey: sourceId)
        cosmeticScriptsBySource.removeValue(forKey: sourceId)
        cosmeticScriptCharsBySource.removeValue(forKey: sourceId)
        cosmeticIndexBySource.removeValue(forKey: sourceId)
        cosmeticGenericScriptsBySource.removeValue(forKey: sourceId)
        cosmeticGeneration += 1
        unsupportedRulesBySource.removeValue(forKey: sourceId)
        updatingSourceIds.remove(sourceId)
        let metaCopy = metadataBySource
        let unsuppCopy = unsupportedRulesBySource
        stateLock.unlock()
        hostCosmeticCache.removeAllObjects()

        setUpdateStatus(sourceId: sourceId, status: nil)
        saveMetadata(metaCopy)
        saveUnsupportedRules(unsuppCopy)
        applyRulesToAttachedWebViews()
        cleanTemporaryArtifacts()
        releaseSystemHeapPressure()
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
                    var style = window.__sb_ab_core__.styleElement;
                    if (!style) {
                        style = document.getElementById('__simple_browser_adblock_style__');
                    }
                    if (!style) {
                        style = document.createElement('style');
                        style.id = '__simple_browser_adblock_style__';
                        style.type = 'text/css';
                        var root = document.head || document.documentElement;
                        if (root) {
                            root.appendChild(style);
                        } else {
                            var obs = new MutationObserver(function() {
                                var r = document.head || document.documentElement;
                                if (r) {
                                    obs.disconnect();
                                    r.appendChild(style);
                                }
                            });
                            obs.observe(document, { childList: true, subtree: true });
                        }
                        window.__sb_ab_core__.styleElement = style;
                    }
                    var cssText = chunks.join('\\n');
                    style.appendChild(document.createTextNode(cssText + '\\n'));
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
        fileprivate let index: CosmeticSourceIndex?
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

    private func sourceText(id sourceId: String) -> String? {
        if sourceId == Self.customSourceId {
            let text = getCustomRules()
            return text.isEmpty ? nil : text
        }

        guard let data = try? Data(contentsOf: subscriptionFileURL(id: sourceId)) else {
            return nil
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private func buildSourcePayloadParallel(text: String) -> AdBlockSourcePayload {
        let lines = text.components(separatedBy: .newlines)
        let totalLines = lines.count
        guard totalLines > 0 else {
            return AdBlockSourcePayload(
                networkChunks: [],
                cosmeticRules: [],
                cosmeticExceptions: [],
                ruleCount: 0,
                skippedRuleCount: 0,
                contentHash: nil
            )
        }

        let sliceSize = 10000
        let sliceCount = (totalLines + sliceSize - 1) / sliceSize

        struct IntermediateResult {
            var blockRules: [AdBlockNetworkRule]
            var exceptionRules: [AdBlockNetworkRule]
            var cosmeticRules: [AdBlockCosmeticRule]
            var cosmeticExceptions: [AdBlockCosmeticException]
            var ruleCount: Int
            var skippedRuleCount: Int
        }

        var results = Array<IntermediateResult>(
            repeating: IntermediateResult(
                blockRules: [],
                exceptionRules: [],
                cosmeticRules: [],
                cosmeticExceptions: [],
                ruleCount: 0,
                skippedRuleCount: 0
            ),
            count: sliceCount
        )

        DispatchQueue.concurrentPerform(iterations: sliceCount) { index in
            autoreleasepool {
                let start = index * sliceSize
                let end = min(start + sliceSize, totalLines)
                let subLines = lines[start..<end]

                var blockRules: [AdBlockNetworkRule] = []
                var exceptionRules: [AdBlockNetworkRule] = []
                var cosmeticRules: [AdBlockCosmeticRule] = []
                var cosmeticExceptions: [AdBlockCosmeticException] = []
                var ruleCount = 0
                var skippedRuleCount = 0

                for line in subLines {
                    let result = self.parseRule(line)
                    if let networkRule = result.networkRule {
                        let ruleItem = AdBlockNetworkRule(
                            rawRule: line,
                            compiledRule: networkRule,
                            isException: result.isException
                        )
                        if result.isException {
                            exceptionRules.append(ruleItem)
                        } else {
                            blockRules.append(ruleItem)
                        }
                        ruleCount += 1
                    }

                    if !result.cosmeticRules.isEmpty {
                        for cosmeticRule in result.cosmeticRules {
                            cosmeticRules.append(cosmeticRule)
                            ruleCount += 1
                        }
                    }

                    if !result.cosmeticExceptions.isEmpty {
                        for cosmeticEx in result.cosmeticExceptions {
                            cosmeticExceptions.append(cosmeticEx)
                            ruleCount += 1
                        }
                    }

                    if result.isUnsupported {
                        skippedRuleCount += 1
                    }
                }

                results[index] = IntermediateResult(
                    blockRules: blockRules,
                    exceptionRules: exceptionRules,
                    cosmeticRules: cosmeticRules,
                    cosmeticExceptions: cosmeticExceptions,
                    ruleCount: ruleCount,
                    skippedRuleCount: skippedRuleCount
                )
            }
        }

        var allBlockRules: [AdBlockNetworkRule] = []
        var allExceptionRules: [AdBlockNetworkRule] = []
        var allCosmeticRules: [AdBlockCosmeticRule] = []
        var allCosmeticExceptions: [AdBlockCosmeticException] = []
        var totalRuleCount = 0
        var totalSkipped = 0

        for r in results {
            allBlockRules.append(contentsOf: r.blockRules)
            allExceptionRules.append(contentsOf: r.exceptionRules)
            allCosmeticExceptions.append(contentsOf: r.cosmeticExceptions)

            if allCosmeticRules.count < maximumCosmeticRulesPerSource {
                let remainingSpace = maximumCosmeticRulesPerSource - allCosmeticRules.count
                if r.cosmeticRules.count <= remainingSpace {
                    allCosmeticRules.append(contentsOf: r.cosmeticRules)
                } else {
                    allCosmeticRules.append(contentsOf: r.cosmeticRules.prefix(remainingSpace))
                    totalSkipped += (r.cosmeticRules.count - remainingSpace)
                }
            } else {
                totalSkipped += r.cosmeticRules.count
            }

            totalRuleCount += r.ruleCount
            totalSkipped += r.skippedRuleCount
        }

        var uniqueExceptionRules: [AdBlockNetworkRule] = []
        var seenExceptionRules = Set<String>()
        for rule in allExceptionRules {
            if !seenExceptionRules.contains(rule.rawRule) {
                seenExceptionRules.insert(rule.rawRule)
                uniqueExceptionRules.append(rule)
            }
        }

        var allNetworkChunks: [[AdBlockNetworkRule]] = []
        if !allBlockRules.isEmpty {
            let maxExceptionCount = min(uniqueExceptionRules.count, maximumRulesPerChunk / 2)
            let effectiveExceptions = Array(uniqueExceptionRules.prefix(maxExceptionCount))
            let blockChunkSize = max(5000, min(nativeRuleChunkSize, maximumRulesPerChunk - effectiveExceptions.count))
            allNetworkChunks = stride(from: 0, to: allBlockRules.count, by: blockChunkSize).map { start in
                let blockChunk = Array(allBlockRules[start..<min(start + blockChunkSize, allBlockRules.count)])
                return blockChunk + effectiveExceptions
            }
        } else if !uniqueExceptionRules.isEmpty {
            allNetworkChunks = stride(from: 0, to: uniqueExceptionRules.count, by: maximumRulesPerChunk).map { start in
                Array(uniqueExceptionRules[start..<min(start + maximumRulesPerChunk, uniqueExceptionRules.count)])
            }
        }

        let contentHash = computeContentHash(text)

        return AdBlockSourcePayload(
            networkChunks: allNetworkChunks,
            cosmeticRules: allCosmeticRules,
            cosmeticExceptions: allCosmeticExceptions,
            ruleCount: totalRuleCount,
            skippedRuleCount: totalSkipped,
            contentHash: contentHash
        )
    }

    func isValidWebKitPattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty,
              pattern.count < 1024,
              pattern.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }),
              !pattern.contains("(?"),
              !pattern.contains("[:") else {
            return false
        }

        let key = pattern as NSString
        if let cached = patternValidationCache.object(forKey: key) {
            return cached.boolValue
        }

        let disallowedEscapes: Set<Character> = [
            "d", "D", "w", "W", "s", "S", "b", "B", "p", "P", "k", "x", "u",
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"
        ]

        let chars = Array(pattern)
        var openParens = 0
        var inCharClass = false
        var charClassLength = 0
        var escaped = false
        var previousUnescaped: Character?

        for (index, ch) in chars.enumerated() {
            if escaped {
                if disallowedEscapes.contains(ch) {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                escaped = false
                if inCharClass {
                    charClassLength += 1
                }
                previousUnescaped = nil
                continue
            }

            if ch == "\\" {
                escaped = true
                continue
            }

            if inCharClass {
                if ch == "]" {
                    if charClassLength == 0 {
                        patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                        return false
                    }
                    inCharClass = false
                    previousUnescaped = "]"
                } else {
                    charClassLength += 1
                }
                continue
            }

            if ch == "[" {
                inCharClass = true
                charClassLength = 0
                previousUnescaped = "["
                continue
            }

            if ch == "]" || ch == "{" || ch == "}" {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "(" {
                openParens += 1
                previousUnescaped = "("
                continue
            }

            if ch == ")" {
                openParens -= 1
                if openParens < 0 || previousUnescaped == "(" || previousUnescaped == "|" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = ")"
                continue
            }

            if ch == "^" && index != 0 {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "$" && index != chars.count - 1 {
                patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                return false
            }

            if ch == "|" {
                if index == 0 || index == chars.count - 1 || previousUnescaped == "(" || previousUnescaped == "|" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = "|"
                continue
            }

            if ch == "*" || ch == "+" || ch == "?" {
                if index == 0 || previousUnescaped == "(" || previousUnescaped == "|" || previousUnescaped == "^" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                if previousUnescaped == "*" || previousUnescaped == "+" || previousUnescaped == "?" {
                    patternValidationCache.setObject(NSNumber(value: false), forKey: key)
                    return false
                }
                previousUnescaped = ch
                continue
            }

            previousUnescaped = ch
        }

        if escaped || inCharClass || openParens != 0 {
            patternValidationCache.setObject(NSNumber(value: false), forKey: key)
            return false
        }

        let isValid = (try? NSRegularExpression(pattern: pattern)) != nil
        patternValidationCache.setObject(NSNumber(value: isValid), forKey: key)
        return isValid
    }

    private func isOverbroadExceptionPattern(rawPattern: String, filter: String) -> Bool {
        let trimmedRaw = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedRaw = trimmedRaw
            .replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "^", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if strippedRaw.isEmpty || strippedRaw == "http://" || strippedRaw == "https://" || strippedRaw == "http:" || strippedRaw == "https:" || strippedRaw == "://" || strippedRaw == "http" || strippedRaw == "https" {
            return true
        }

        let trivialFilters: Set<String> = [
            ".*", "^.*", ".*$", "^.*$", ".+", "^.+", ".+$", "^.+$",
            "^[a-z]+://([^/:]+\\.)?.*",
            "^[a-z]+://([^/:]+\\.)?.*[^a-zA-Z0-9_.-]"
        ]
        return trivialFilters.contains(filter)
    }

    private func splitNetworkRuleAndOptions(_ line: String) -> (pattern: String, options: [String]) {
        if line.hasPrefix("/") {
            var searchStart = line.index(after: line.startIndex)
            var lastSlashIndex: String.Index?
            var escaped = false

            while searchStart < line.endIndex {
                let ch = line[searchStart]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "/" {
                    lastSlashIndex = searchStart
                }
                searchStart = line.index(after: searchStart)
            }

            if let slashIdx = lastSlashIndex {
                let afterSlash = line.index(after: slashIdx)
                if afterSlash < line.endIndex {
                    let remainder = String(line[afterSlash...])
                    if remainder.hasPrefix("$") {
                        let pattern = String(line[...slashIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let optionText = String(remainder.dropFirst())
                        let opts = optionText.isEmpty ? [] : optionText.split(separator: ",").map(String.init)
                        return (pattern, opts)
                    }
                }
                return (line.trimmingCharacters(in: .whitespacesAndNewlines), [])
            }
        }

        if let dollarIndex = line.lastIndex(of: "$") {
            let pattern = String(line[..<dollarIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let optionText = String(line[line.index(after: dollarIndex)...])
            let opts = optionText.isEmpty ? [] : optionText.split(separator: ",").map(String.init)
            return (pattern, opts)
        }

        return (line.trimmingCharacters(in: .whitespacesAndNewlines), [])
    }

    func parseRule(_ rawLine: String) -> AdBlockParsedLine {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

        let emptyIgnored = AdBlockParsedLine(
            networkRule: nil,
            isException: false,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: false
        )
        let unsupportedResult = AdBlockParsedLine(
            networkRule: nil,
            isException: false,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: true
        )

        guard !line.isEmpty,
              !line.hasPrefix("!"),
              !line.hasPrefix("！"),
              !line.hasPrefix("[") else {
            return emptyIgnored
        }

        if line.contains("##+js") ||
           line.contains("#%#") ||
           line.contains("#@%#") ||
           line.contains("#$#") ||
           line.contains("#@$#") ||
           line.contains("#$?#") ||
           line.contains("#@$?#") ||
           line.contains("##^") ||
           line.contains("#@#^") ||
           line.contains("#@?#") {
            return unsupportedResult
        }

        if line.contains("#@#") {
            guard let range = line.range(of: "#@#") else {
                return unsupportedResult
            }
            let domainsText = String(line[..<range.lowerBound])
            let selectorsText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedDomains = normalizedDomains(from: domainsText)
            let selectors = splitSelectorList(selectorsText)
            let exceptions = selectors.compactMap { sel -> AdBlockCosmeticException? in
                guard let valid = parseCosmeticRule(selector: sel, domains: parsedDomains.include) else { return nil }
                return AdBlockCosmeticException(domains: valid.domains, selector: valid.selector)
            }
            return AdBlockParsedLine(
                networkRule: nil,
                isException: false,
                cosmeticRules: [],
                cosmeticExceptions: exceptions,
                isUnsupported: exceptions.count != selectors.count || exceptions.isEmpty
            )
        }

        let cosmeticSeparator: String?
        if line.contains("##") {
            cosmeticSeparator = "##"
        } else if line.contains("#?#") {
            cosmeticSeparator = "#?#"
        } else {
            cosmeticSeparator = nil
        }

        if let sep = cosmeticSeparator, let range = line.range(of: sep) {
            let domainsText = String(line[..<range.lowerBound])
            let selectorsText = String(line[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let parsedDomains = normalizedDomains(from: domainsText)
            let selectors = splitSelectorList(selectorsText)

            let cosmeticRules = selectors.compactMap { selector in
                parseCosmeticRule(selector: selector, domains: parsedDomains.include, excludedDomains: parsedDomains.exclude)
            }

            return AdBlockParsedLine(
                networkRule: nil,
                isException: false,
                cosmeticRules: cosmeticRules,
                cosmeticExceptions: [],
                isUnsupported: cosmeticRules.count != selectors.count || cosmeticRules.isEmpty
            )
        }

        let isException = line.hasPrefix("@@")

        if isException {
            line = String(line.dropFirst(2))
        }

        let splitResult = splitNetworkRuleAndOptions(line)
        let rawPattern = splitResult.pattern
        let options = splitResult.options

        guard !rawPattern.isEmpty else {
            return unsupportedResult
        }

        var includeDomains: [String] = []
        var excludeDomains: [String] = []
        var includedResourceTypes = Set<String>()
        var excludedResourceTypes = Set<String>()
        var loadTypes = Set<String>()
        var isCaseSensitive = false

        let allResourceTypes: Set<String> = ["document", "image", "style-sheet", "script", "font", "raw", "media", "popup"]

        func mappedResourceType(_ token: String) -> String? {
            switch token {
            case "script":
                return "script"
            case "image":
                return "image"
            case "stylesheet", "css":
                return "style-sheet"
            case "font":
                return "font"
            case "media":
                return "media"
            case "xmlhttprequest", "xhr", "fetch", "ping", "websocket", "other", "object":
                return "raw"
            case "subdocument", "frame", "document", "doc":
                return "document"
            case "popup":
                return "popup"
            default:
                return nil
            }
        }

        for rawOption in options {
            let option = rawOption.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !option.isEmpty else { continue }

            if option.hasPrefix("domain=") || option.hasPrefix("from=") {
                let prefixLen = option.hasPrefix("domain=") ? 7 : 5
                let domainStr = String(option.dropFirst(prefixLen))
                if domainStr.contains("/") || domainStr.contains("*") {
                    return unsupportedResult
                }
                let parsed = normalizedWebKitDomains(from: domainStr, separator: "|")
                if parsed.hasInvalidExclude || (parsed.include.isEmpty && parsed.exclude.isEmpty) {
                    return unsupportedResult
                }
                includeDomains.append(contentsOf: parsed.include)
                excludeDomains.append(contentsOf: parsed.exclude)
            } else if option == "third-party" || option == "3p" || option == "~first-party" || option == "~1p" {
                loadTypes.insert("third-party")
            } else if option == "~third-party" || option == "~3p" || option == "1p" || option == "first-party" {
                loadTypes.insert("first-party")
            } else if option == "match-case" {
                isCaseSensitive = true
            } else if option == "important" {
                continue
            } else if let resourceType = mappedResourceType(option) {
                includedResourceTypes.insert(resourceType)
            } else if option.hasPrefix("~") {
                let negated = String(option.dropFirst())
                if let resourceType = mappedResourceType(negated) {
                    excludedResourceTypes.insert(resourceType)
                } else {
                    return unsupportedResult
                }
            } else {
                return unsupportedResult
            }
        }

        if !includeDomains.isEmpty && !excludeDomains.isEmpty {
            return unsupportedResult
        }

        if loadTypes.count > 1 {
            return unsupportedResult
        }

        var finalResourceTypes: [String] = []
        if !includedResourceTypes.isEmpty {
            let remaining = includedResourceTypes.subtracting(excludedResourceTypes)
            guard !remaining.isEmpty else { return unsupportedResult }
            finalResourceTypes = Array(remaining).sorted()
        } else if !excludedResourceTypes.isEmpty {
            let remaining = allResourceTypes.subtracting(excludedResourceTypes)
            guard !remaining.isEmpty else { return unsupportedResult }
            finalResourceTypes = Array(remaining).sorted()
        }

        let filter: String
        if rawPattern.hasPrefix("/") && rawPattern.hasSuffix("/") && rawPattern.count > 2 {
            filter = String(rawPattern.dropFirst().dropLast())
        } else {
            filter = urlFilterPattern(from: rawPattern)
        }

        guard isValidWebKitPattern(filter) else {
            return unsupportedResult
        }

        if isException &&
           includeDomains.isEmpty &&
           excludeDomains.isEmpty &&
           finalResourceTypes.isEmpty &&
           loadTypes.isEmpty &&
           isOverbroadExceptionPattern(rawPattern: rawPattern, filter: filter) {
            return unsupportedResult
        }

        var trigger: [String: Any] = [
            "url-filter": filter,
            "url-filter-is-case-sensitive": isCaseSensitive
        ]

        if !includeDomains.isEmpty {
            trigger["if-domain"] = Array(Set(includeDomains)).sorted().map { "*\($0)" }
        } else if !excludeDomains.isEmpty {
            trigger["unless-domain"] = Array(Set(excludeDomains)).sorted().map { "*\($0)" }
        }

        if !finalResourceTypes.isEmpty {
            trigger["resource-type"] = finalResourceTypes
        }

        if !loadTypes.isEmpty {
            trigger["load-type"] = Array(loadTypes).sorted()
        }

        return AdBlockParsedLine(
            networkRule: [
                "trigger": trigger,
                "action": [
                    "type": isException ? "ignore-previous-rules" : "block"
                ]
            ],
            isException: isException,
            cosmeticRules: [],
            cosmeticExceptions: [],
            isUnsupported: false
        )
    }

    private func isBalancedSelector(_ selector: String) -> Bool {
        var parenDepth = 0
        var bracketDepth = 0
        var activeQuote: Character?
        var escaped = false

        for ch in selector {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if let quote = activeQuote {
                if ch == quote {
                    activeQuote = nil
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                activeQuote = ch
                continue
            }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth -= 1
                if parenDepth < 0 { return false }
            } else if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" {
                bracketDepth -= 1
                if bracketDepth < 0 { return false }
            }
        }

        return !escaped && activeQuote == nil && parenDepth == 0 && bracketDepth == 0
    }

    private func parseCosmeticRule(
        selector: String,
        domains: [String],
        excludedDomains: [String] = []
    ) -> AdBlockCosmeticRule? {
        let value = selector.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !value.isEmpty,
              value.count <= 4096,
              !value.contains("\u{0000}"),
              !value.contains("{"),
              !value.contains("}"),
              !value.contains("<"),
              !value.contains(">style"),
              !value.hasPrefix("^"),
              isBalancedSelector(value) else {
            return nil
        }

        let lower = value.lowercased()
        let unsupportedPseudos = [
            ":has-text(",
            ":-abp-",
            ":upward(",
            ":xpath(",
            ":matches-css",
            ":matches-attr(",
            ":matches-prop(",
            ":matches-path(",
            ":style(",
            ":remove(",
            ":remove-attr(",
            ":remove-class(",
            ":watch-attr(",
            ":min-text-length(",
            ":others(",
            ":contains(",
            ":if(",
            ":if-not(",
            ":shadow(",
            ":nth-ancestor("
        ]
        for token in unsupportedPseudos {
            if lower.contains(token) {
                return nil
            }
        }

        return AdBlockCosmeticRule(
            domains: domains,
            excludedDomains: excludedDomains,
            selector: value
        )
    }

    private func splitSelectorList(_ text: String) -> [String] {
        guard text.contains(",") else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }

        var result: [String] = []
        var current = ""
        var parenthesesDepth = 0
        var bracketsDepth = 0
        var quote: Character?

        for character in text {
            if let currentQuote = quote {
                current.append(character)

                if character == currentQuote {
                    quote = nil
                }

                continue
            }

            if character == "\"" || character == "'" {
                quote = character
                current.append(character)
                continue
            }

            if character == "(" {
                parenthesesDepth += 1
            } else if character == ")" {
                parenthesesDepth = max(0, parenthesesDepth - 1)
            } else if character == "[" {
                bracketsDepth += 1
            } else if character == "]" {
                bracketsDepth = max(0, bracketsDepth - 1)
            }

            if character == "," && parenthesesDepth == 0 && bracketsDepth == 0 {
                let value = current.trimmingCharacters(in: .whitespacesAndNewlines)

                if !value.isEmpty {
                    result.append(value)
                }

                current = ""
            } else {
                current.append(character)
            }
        }

        let value = current.trimmingCharacters(in: .whitespacesAndNewlines)

        if !value.isEmpty {
            result.append(value)
        }

        return result
    }

    func isValidWebKitDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty,
              domain.count <= 253,
              !domain.contains(".."),
              !domain.hasPrefix("-"),
              !domain.hasSuffix("-"),
              !domain.hasPrefix("."),
              !domain.hasSuffix(".") else {
            return false
        }
        for scalar in domain.unicodeScalars {
            let v = scalar.value
            let isLowerAlpha = (v >= 97 && v <= 122)
            let isDigit = (v >= 48 && v <= 57)
            if !isLowerAlpha && !isDigit && v != 45 && v != 46 {
                return false
            }
        }
        return true
    }

    func normalizedWebKitDomains(
        from text: String,
        separator: Character = "|"
    ) -> (include: [String], exclude: [String], hasInvalidExclude: Bool) {
        var include: [String] = []
        var exclude: [String] = []
        var hasInvalidExclude = false

        for rawValue in text.split(separator: separator) {
            let trimmed = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            guard !trimmed.isEmpty, trimmed != "*" else {
                continue
            }

            if trimmed.hasPrefix("~") {
                let domain = String(trimmed.dropFirst())
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if isValidWebKitDomain(domain) {
                    exclude.append(domain)
                } else {
                    hasInvalidExclude = true
                }
            } else {
                let domain = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if isValidWebKitDomain(domain) {
                    include.append(domain)
                }
            }
        }

        return (include, exclude, hasInvalidExclude)
    }

    private func normalizedDomains(
        from text: String,
        separator: Character = ","
    ) -> (include: [String], exclude: [String]) {
        var include: [String] = []
        var exclude: [String] = []

        for rawValue in text.split(separator: separator) {
            let trimmed = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            guard !trimmed.isEmpty, trimmed != "*" else {
                continue
            }

            if trimmed.hasPrefix("~") {
                let domain = String(trimmed.dropFirst())
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))

                if !domain.isEmpty {
                    exclude.append(domain)
                }
            } else {
                let domain = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if !domain.isEmpty {
                    include.append(domain)
                }
            }
        }

        return (include, exclude)
    }

    func urlFilterPattern(from pattern: String) -> String {
        var p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return "" }

        var startsWithDomainAnchor = false
        var startsWithStartAnchor = false
        var endsWithEndAnchor = false
        var hasTrailingSeparator = false

        if p.hasPrefix("||") {
            startsWithDomainAnchor = true
            p = String(p.dropFirst(2))
        } else if p.hasPrefix("|") {
            startsWithStartAnchor = true
            p = String(p.dropFirst())
        }

        if p.hasSuffix("|") {
            endsWithEndAnchor = true
            p = String(p.dropLast())
        }

        if p.hasSuffix("^") {
            hasTrailingSeparator = true
            p = String(p.dropLast())
        }

        let containsSlash = p.contains("/")
        let specialChars: Set<Character> = [".", "?", "+", "$", "{", "}", "[", "]", "(", ")", "|", "\\"]
        var escaped = ""
        for char in p {
            if char == "*" {
                escaped.append(".*")
            } else if char == "^" {
                escaped.append("[^a-zA-Z0-9_.-]")
            } else if specialChars.contains(char) {
                escaped.append("\\\(char)")
            } else {
                escaped.append(char)
            }
        }

        while escaped.contains(".*.*") {
            escaped = escaped.replacingOccurrences(of: ".*.*", with: ".*")
        }

        var result = ""
        if startsWithDomainAnchor {
            result = "^[a-z]+://([^/:]+\\.)?" + escaped
        } else if startsWithStartAnchor {
            result = "^" + escaped
        } else {
            result = escaped
        }

        if hasTrailingSeparator {
            if endsWithEndAnchor || !containsSlash {
                result.append("[^a-zA-Z0-9_.-]")
            } else {
                result.append("([^a-zA-Z0-9_.-].*)?$")
                return result
            }
        }

        if endsWithEndAnchor {
            result.append("$")
        }

        return result
    }

    private func jsonString(from rules: [[String: Any]]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: rules) else {
            return nil
        }

        return String(data: data, encoding: .utf8)
    }

    private func subscriptionFileURL(id: String) -> URL {
        let directory = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]

        return directory.appendingPathComponent(
            "adblock_subscription_\(id).txt"
        )
    }

    private func storageDirectoryURL() -> URL {
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("AdBlock", isDirectory: true)
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            return dir
        }
        return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func metadataFileURL() -> URL {
        storageDirectoryURL().appendingPathComponent(metadataFileName)
    }

    private func diagnosticFileURL() -> URL {
        storageDirectoryURL().appendingPathComponent(diagnosticFileName)
    }

    private func loadMetadata() -> [String: AdBlockCompiledSourceMetadata] {
        guard let data = try? Data(contentsOf: metadataFileURL()),
              let metadata = try? JSONDecoder().decode(
                [String: AdBlockCompiledSourceMetadata].self,
                from: data
              ) else {
            return [:]
        }

        return metadata
    }

    private func saveMetadata(
        _ metadata: [String: AdBlockCompiledSourceMetadata]
    ) {
        guard let data = try? JSONEncoder().encode(metadata) else {
            return
        }

        try? data.write(to: metadataFileURL(), options: .atomic)
    }

    private func recordUnsupportedRule(
        sourceId: String,
        rule: AdBlockNetworkRule,
        error: String
    ) {
        stateLock.lock()
        var items = unsupportedRulesBySource[sourceId] ?? []

        if items.count < 200 && !items.contains(where: { $0.rawRule == rule.rawRule }) {
            let compiledJSON = jsonString(from: [rule.compiledRule]) ?? ""
            let item = AdBlockUnsupportedRule(
                rawRule: rule.rawRule,
                compiledJSON: compiledJSON,
                errorDescription: error
            )
            items.append(item)
            unsupportedRulesBySource[sourceId] = items
        }
        stateLock.unlock()
    }

    private func compilerErrorDescription(_ error: Error?) -> String {
        guard let error = error else {
            return "WebKit 未返回具体错误"
        }

        let nsError = error as NSError
        var parts: [String] = [nsError.localizedDescription]

        if !nsError.userInfo.isEmpty {
            parts.append("userInfo: \(nsError.userInfo)")
        }

        return parts.joined(separator: "\n")
    }

    private func loadUnsupportedRules() -> [String: [AdBlockUnsupportedRule]] {
        guard let data = try? Data(contentsOf: diagnosticFileURL()),
              let items = try? JSONDecoder().decode(
                [String: [AdBlockUnsupportedRule]].self,
                from: data
              ) else {
            return [:]
        }

        return items
    }

    private func saveUnsupportedRules(
        _ rules: [String: [AdBlockUnsupportedRule]]
    ) {
        guard let data = try? JSONEncoder().encode(rules) else {
            return
        }

        try? data.write(to: diagnosticFileURL(), options: .atomic)
    }

    func cleanTemporaryArtifacts() {
        let tmpPath = NSTemporaryDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(atPath: tmpPath) {
            for file in files {
                let fullPath = (tmpPath as NSString).appendingPathComponent(file)
                try? FileManager.default.removeItem(atPath: fullPath)
            }
        }
    }

    func scanPhysicalMemoryOnly() -> String {
        let memory = currentProcessMemory()
        return ByteCountFormatter.string(fromByteCount: Int64(memory.footprint), countStyle: .memory)
    }

    func currentDebugSummary(forHost host: String?) -> AdBlockDebugSummary {
        let subscriptions = loadSubscriptions()
        let enabledSubscriptions = subscriptions.filter { $0.isEnabled }.count

        stateLock.lock()
        var inMemoryRuleCount = 0
        for ruleLists in compiledListsBySource.values {
            inMemoryRuleCount += ruleLists.count
        }
        var scriptCount = cosmeticExceptionScriptsBySource.count
        for scripts in cosmeticScriptsBySource.values {
            scriptCount += scripts.count
        }
        let scriptChars = cosmeticScriptCharsBySource.values.reduce(0, +)
        let metadataRuleCount = metadataBySource.values.reduce(0) { $0 + $1.ruleCount }
        let readyState = isReady
        stateLock.unlock()

        return AdBlockDebugSummary(
            globalEnabled: isEnabled,
            hostEnabled: shouldBlock(for: host),
            isReady: readyState,
            enabledSubscriptionCount: enabledSubscriptions,
            totalSubscriptionCount: subscriptions.count,
            inMemoryRuleListCount: inMemoryRuleCount,
            inMemoryCosmeticScriptCount: scriptCount,
            inMemoryCosmeticScriptChars: scriptChars,
            totalCompiledRuleCount: metadataRuleCount
        )
    }

    func currentQuickReport() -> AdBlockMemoryReport {
        let memory = currentProcessMemory()

        stateLock.lock()
        var inMemoryRuleCount = 0
        var metadataRuleCount = 0
        var activeIdentifiers: [String] = []
        for metadata in metadataBySource.values {
            activeIdentifiers.append(contentsOf: metadata.ruleListIdentifiers)
            metadataRuleCount += metadata.ruleCount
        }

        for ruleLists in compiledListsBySource.values {
            inMemoryRuleCount += ruleLists.count
        }

        var scriptCount = cosmeticExceptionScriptsBySource.count
        for scripts in cosmeticScriptsBySource.values {
            scriptCount += scripts.count
        }
        let scriptChars = cosmeticScriptCharsBySource.values.reduce(0, +)
        stateLock.unlock()

        return AdBlockMemoryReport(
            physicalFootprintBytes: memory.footprint,
            residentSizeBytes: memory.resident,
            activeSubscriptionCount: loadSubscriptions().count,
            inMemoryRuleListCount: inMemoryRuleCount,
            inMemoryUserScriptCount: scriptCount,
            inMemoryUserScriptChars: scriptChars,
            metadataRuleCount: metadataRuleCount,
            diskStoreIdentifiers: activeIdentifiers,
            orphanStoreIdentifiers: [],
            subscriptionFilesBytes: 0,
            tmpBytes: 0
        )
    }

    func scanMemoryUsage(completion: @escaping (AdBlockMemoryReport) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] () -> Void in
            guard let self = self else { return }

            let memory = currentProcessMemory()

            self.stateLock.lock()
            var activeIdentifiers = Set<String>()
            var inMemoryRuleCount = 0
            var metadataRuleCount = 0
            for metadata in self.metadataBySource.values {
                activeIdentifiers.formUnion(metadata.ruleListIdentifiers)
                metadataRuleCount += metadata.ruleCount
            }

            for ruleLists in self.compiledListsBySource.values {
                inMemoryRuleCount += ruleLists.count
            }

            var scriptCount = self.cosmeticExceptionScriptsBySource.count
            for scripts in self.cosmeticScriptsBySource.values {
                scriptCount += scripts.count
            }
            let scriptChars = self.cosmeticScriptCharsBySource.values.reduce(0, +)
            self.stateLock.unlock()

            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            var subscriptionBytes: UInt64 = 0
            if let files = try? FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: [.fileSizeKey]) {
                for fileURL in files {
                    let name = fileURL.lastPathComponent
                    if name.hasPrefix("adblock_subscription_") && name.hasSuffix(".txt") {
                        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                           let size = attrs[.size] as? UInt64 {
                            subscriptionBytes += size
                        }
                    }
                }
            }

            let tmpPath = NSTemporaryDirectory()
            var tmpBytes: UInt64 = 0
            if let tmpFiles = try? FileManager.default.contentsOfDirectory(atPath: tmpPath) {
                for file in tmpFiles {
                    let fullPath = (tmpPath as NSString).appendingPathComponent(file)
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath),
                       let size = attrs[.size] as? UInt64 {
                        tmpBytes += size
                    }
                }
            }

            DispatchQueue.main.async {
                WKContentRuleListStore.default().getAvailableContentRuleListIdentifiers { (allIds: [String]?) in
                    let storeIds: [String] = allIds ?? []
                    let orphanIds: [String] = storeIds.filter { !activeIdentifiers.contains($0) }

                    let report = AdBlockMemoryReport(
                        physicalFootprintBytes: memory.footprint,
                        residentSizeBytes: memory.resident,
                        activeSubscriptionCount: self.loadSubscriptions().count,
                        inMemoryRuleListCount: inMemoryRuleCount,
                        inMemoryUserScriptCount: scriptCount,
                        inMemoryUserScriptChars: scriptChars,
                        metadataRuleCount: metadataRuleCount,
                        diskStoreIdentifiers: storeIds,
                        orphanStoreIdentifiers: orphanIds,
                        subscriptionFilesBytes: subscriptionBytes,
                        tmpBytes: tmpBytes
                    )

                    completion(report)
                }
            }
        }
    }

    func cleanMemoryResidue(completion: ((AdBlockMemoryReport) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] () -> Void in
            guard let self = self else { return }

            self.cleanTemporaryArtifacts()

            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let activeSourceIds = Set(self.loadSubscriptions().map(\.id) + [Self.customSourceId])

            if let files = try? FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) {
                for fileURL in files {
                    let name = fileURL.lastPathComponent
                    if name.hasSuffix(".ipa") || name.hasSuffix(".zip") || name.hasSuffix(".log") {
                        try? FileManager.default.removeItem(at: fileURL)
                    } else if name.hasPrefix("adblock_subscription_") && name.hasSuffix(".txt") {
                        let subId = name
                            .replacingOccurrences(of: "adblock_subscription_", with: "")
                            .replacingOccurrences(of: ".txt", with: "")
                        if !activeSourceIds.contains(subId) {
                            try? FileManager.default.removeItem(at: fileURL)
                        }
                    }
                }
            }

            self.stateLock.lock()
            var activeIdentifiers = Set<String>()
            for metadata in self.metadataBySource.values {
                activeIdentifiers.formUnion(metadata.ruleListIdentifiers)
            }
            self.stateLock.unlock()

            DispatchQueue.main.async {
                WKContentRuleListStore.default().getAvailableContentRuleListIdentifiers { (identifiers: [String]?) in
                    let list: [String] = identifiers ?? []
                    let group = DispatchGroup()

                    for identifier in list {
                        if !activeIdentifiers.contains(identifier) {
                            group.enter()
                            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier) { _ in
                                group.leave()
                            }
                        }
                    }

                    group.notify(queue: .main) {
                        URLCache.shared.removeAllCachedResponses()
                        WebsiteCleaner.shared.cleanCacheOnly {
                            releaseSystemHeapPressure()

                            self.scanMemoryUsage { rep in
                                completion?(rep)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct AdBlockCompiledSourceMetadata: Codable {
    var sourceId: String
    var ruleListIdentifiers: [String]
    var ruleCount: Int
    var skippedRuleCount: Int
    var cosmeticRules: [AdBlockCosmeticRule]
    var cosmeticExceptions: [AdBlockCosmeticException]
    var contentHash: String?

    enum CodingKeys: String, CodingKey {
        case sourceId, ruleListIdentifiers, ruleCount, skippedRuleCount, cosmeticRules, cosmeticExceptions, contentHash
    }

    init(
        sourceId: String,
        ruleListIdentifiers: [String],
        ruleCount: Int,
        skippedRuleCount: Int,
        cosmeticRules: [AdBlockCosmeticRule],
        cosmeticExceptions: [AdBlockCosmeticException] = [],
        contentHash: String? = nil
    ) {
        self.sourceId = sourceId
        self.ruleListIdentifiers = ruleListIdentifiers
        self.ruleCount = ruleCount
        self.skippedRuleCount = skippedRuleCount
        self.cosmeticRules = cosmeticRules
        self.cosmeticExceptions = cosmeticExceptions
        self.contentHash = contentHash
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sourceId = try container.decode(String.self, forKey: .sourceId)
        self.ruleListIdentifiers = try container.decode([String].self, forKey: .ruleListIdentifiers)
        self.ruleCount = try container.decode(Int.self, forKey: .ruleCount)
        self.skippedRuleCount = try container.decode(Int.self, forKey: .skippedRuleCount)
        self.cosmeticRules = try container.decode([AdBlockCosmeticRule].self, forKey: .cosmeticRules)
        self.cosmeticExceptions = try container.decodeIfPresent([AdBlockCosmeticException].self, forKey: .cosmeticExceptions) ?? []
        self.contentHash = try container.decodeIfPresent(String.self, forKey: .contentHash)
    }
}

private struct AdBlockSourcePayload {
    var networkChunks: [[AdBlockNetworkRule]]
    var cosmeticRules: [AdBlockCosmeticRule]
    var cosmeticExceptions: [AdBlockCosmeticException]
    var ruleCount: Int
    var skippedRuleCount: Int
    var contentHash: String?
}

struct AdBlockParsedLine {
    var networkRule: [String: Any]?
    var isException: Bool
    var cosmeticRules: [AdBlockCosmeticRule]
    var cosmeticExceptions: [AdBlockCosmeticException]
    var isUnsupported: Bool
}

struct AdBlockNetworkRule {
    var rawRule: String
    var compiledRule: [String: Any]
    var isException: Bool
}

private struct AdBlockUnsupportedRule: Codable {
    var rawRule: String
    var compiledJSON: String
    var errorDescription: String
}

private final class AdBlockChunkCompilationGate {
    private let lock = NSLock()
    private var resolved = false

    func resolve(_ handler: () -> Void) {
        lock.lock()

        guard !resolved else {
            lock.unlock()
            return
        }

        resolved = true
        lock.unlock()

        handler()
    }
}

struct AdBlockCosmeticRule: Codable {
    var domains: [String]
    var excludedDomains: [String]
    var selector: String

    enum CodingKeys: String, CodingKey {
        case domains, excludedDomains, selector
    }

    init(domains: [String], excludedDomains: [String] = [], selector: String) {
        self.domains = domains
        self.excludedDomains = excludedDomains
        self.selector = selector
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.domains = try container.decode([String].self, forKey: .domains)
        self.excludedDomains = try container.decodeIfPresent([String].self, forKey: .excludedDomains) ?? []
        self.selector = try container.decode(String.self, forKey: .selector)
    }
}

struct AdBlockCosmeticException: Codable {
    var domains: [String]
    var selector: String
}
