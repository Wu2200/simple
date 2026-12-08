import Foundation
import WebKit
import Darwin

func releaseSystemHeapPressure() {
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

extension AdBlockManager {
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
