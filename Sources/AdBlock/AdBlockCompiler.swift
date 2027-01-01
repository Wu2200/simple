import Foundation
import WebKit

extension AdBlockManager {
    func compileSourcesSequentially(_ sourceIds: [String], index: Int) {
        guard index < sourceIds.count else { return }
        let sourceId = sourceIds[index]
        compileSource(id: sourceId) { [weak self] _, _ in
            self?.compileSourcesSequentially(sourceIds, index: index + 1)
        }
    }

    func cleanupLegacyCompiledRuleLists() {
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

    func restorePersistedRules() {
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

        for _ in identifiers {
            group.enter()
        }

        DispatchQueue.main.async {
            guard let store = WKContentRuleListStore.default() else {
                for _ in identifiers {
                    group.leave()
                }
                return
            }
            for id in identifiers {
                store.lookUpContentRuleList(forIdentifier: id) { ruleList, _ in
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

    func compileSource(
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

    func deactivateSource(id sourceId: String) {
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

        let contentHash = computeAdBlockContentHash(text)

        return AdBlockSourcePayload(
            networkChunks: allNetworkChunks,
            cosmeticRules: allCosmeticRules,
            cosmeticExceptions: allCosmeticExceptions,
            ruleCount: totalRuleCount,
            skippedRuleCount: totalSkipped,
            contentHash: contentHash
        )
    }

    private func jsonString(from rules: [[String: Any]]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: rules) else {
            return nil
        }

        return String(data: data, encoding: .utf8)
    }

    func subscriptionFileURL(id: String) -> URL {
        let directory = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]

        return directory.appendingPathComponent(
            "adblock_subscription_\(id).txt"
        )
    }

    func storageDirectoryURL() -> URL {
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

    func loadMetadata() -> [String: AdBlockCompiledSourceMetadata] {
        guard let data = try? Data(contentsOf: metadataFileURL()),
              let metadata = try? JSONDecoder().decode(
                [String: AdBlockCompiledSourceMetadata].self,
                from: data
              ) else {
            return [:]
        }

        return metadata
    }

    func saveMetadata(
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

    func loadUnsupportedRules() -> [String: [AdBlockUnsupportedRule]] {
        guard let data = try? Data(contentsOf: diagnosticFileURL()),
              let items = try? JSONDecoder().decode(
                [String: [AdBlockUnsupportedRule]].self,
                from: data
              ) else {
            return [:]
        }

        return items
    }

    func saveUnsupportedRules(
        _ rules: [String: [AdBlockUnsupportedRule]]
    ) {
        guard let data = try? JSONEncoder().encode(rules) else {
            return
        }

        try? data.write(to: diagnosticFileURL(), options: .atomic)
    }
}
