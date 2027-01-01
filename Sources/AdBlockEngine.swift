import UIKit
import WebKit

final class AdBlockManager {
    static let shared = AdBlockManager()

    static let customSourceId = "__custom_rules__"

    private let enabledKey = "adblock_enabled_v2"
    private let subscriptionsKey = "adblock_subscriptions_v2"
    private let customRulesKey = "adblock_custom_rules_v2"
    let legacyMetadataKey = "adblock_compiled_metadata_v9"
    let legacyDiagnosticKey = "adblock_unsupported_rules_v1"
    let metadataFileName = "adblock_compiled_metadata_v10.json"
    let diagnosticFileName = "adblock_unsupported_rules_v10.json"
    let identifierPrefix = "SimpleBrowserAdBlockV10"

    let nativeRuleChunkSize = 40000
    let maximumRulesPerChunk = 50000
    let maximumCosmeticRulesPerSource = 300000
    let cosmeticScriptPayloadLimit = 180000
    let maximumCompilationDuration: TimeInterval = 180
    let maximumSingleChunkDuration: TimeInterval = 45
    private let autoUpdateInterval: TimeInterval = 86400
    private let autoUpdateRetryCooldown: TimeInterval = 1800

    let patternValidationCache = NSCache<NSString, NSNumber>()

    private let launchTimestamp = CACurrentMediaTime()
    private var attachedWebViews = NSHashTable<WKWebView>.weakObjects()
    private var appliedRuleListSignatureByController = NSMapTable<WKUserContentController, NSString>.weakToStrongObjects()
    private var appliedCosmeticGenerationByController = NSMapTable<WKUserContentController, NSNumber>.weakToStrongObjects()
    var compiledListsBySource: [String: [WKContentRuleList]] = [:]
    var ruleListGeneration: Int = 0
    var cosmeticExceptionScriptsBySource: [String: WKUserScript] = [:]
    var cosmeticScriptsBySource: [String: [WKUserScript]] = [:]
    var cosmeticScriptCharsBySource: [String: Int] = [:]
    var cosmeticIndexBySource: [String: CosmeticSourceIndex] = [:]
    var cosmeticGenericScriptsBySource: [String: (script: WKUserScript, bytes: Int)] = [:]
    var cosmeticGeneration: Int = 0
    let hostCosmeticCache = NSCache<NSString, CachedHostCosmeticScripts>()
    var metadataBySource: [String: AdBlockCompiledSourceMetadata] = [:]
    var unsupportedRulesBySource: [String: [AdBlockUnsupportedRule]] = [:]
    var updatingSourceIds = Set<String>()
    var updateStatusBySource: [String: String] = [:]
    var lastAutoUpdateAttemptBySource: [String: Date] = [:]
    let parseQueue = DispatchQueue(label: "SimpleBrowser.AdBlockParser", qos: .userInitiated)
    let stateLock = NSLock()

    private(set) var isReady: Bool = false
    private var readyCallbacks: [() -> Void] = []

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

        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            self?.markReadyOnMainThread(timedOut: true)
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

    func markReadyOnMainThread(timedOut: Bool = false) {
        stateLock.lock()
        guard !isReady else {
            stateLock.unlock()
            return
        }
        isReady = true
        let callbacks = readyCallbacks
        readyCallbacks.removeAll()
        stateLock.unlock()

        let elapsedMs = Int((CACurrentMediaTime() - launchTimestamp) * 1000)
        PerformanceDebugManager.shared.recordEvent(
            category: "adblock",
            level: timedOut ? "warn" : "info",
            message: timedOut ? "AdBlock规则恢复超过6s超时放行(\(elapsedMs)ms)" : "AdBlock规则恢复完成(\(elapsedMs)ms)"
        )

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

    func setUpdateStatus(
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

    func invalidateHostCosmeticCache() {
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
        let cosmeticGen = cosmeticGeneration
        let compiledListsCopy = compiledListsBySource
        stateLock.unlock()

        let signature = "\(generation)|\(shouldBlockHost ? 1 : 0)" as NSString
        appliedRuleListSignatureByController.setObject(signature, forKey: controller)
        appliedCosmeticGenerationByController.setObject(NSNumber(value: cosmeticGen), forKey: controller)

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
        let cosmeticGen = cosmeticGeneration
        let compiledListsCopy = compiledListsBySource
        stateLock.unlock()

        let targetSignature = "\(generation)|\(shouldBlockHost ? 1 : 0)" as NSString
        let currentSignature = appliedRuleListSignatureByController.object(forKey: controller)
        let currentCosmeticGen = appliedCosmeticGenerationByController.object(forKey: controller)?.intValue

        let ruleListsChanged = force || (currentSignature != targetSignature)
        let cosmeticChanged = force || (currentCosmeticGen != cosmeticGen)

        guard ruleListsChanged || cosmeticChanged else {
            return
        }

        appliedCosmeticGenerationByController.setObject(NSNumber(value: cosmeticGen), forKey: controller)

        if ruleListsChanged {
            controller.removeAllContentRuleLists()
            appliedRuleListSignatureByController.setObject(targetSignature, forKey: controller)

            if shouldBlockHost {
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
        }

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

    func applyRulesToAttachedWebViews() {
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

        let hash = computeAdBlockContentHash(normalizedText)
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
}
