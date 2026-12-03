import UIKit
import WebKit
import Darwin

enum PerformanceDebugSanitizer {
    private static let sensitiveKeyTokens: [String] = [
        "token", "auth", "key", "secret", "pass", "pwd",
        "session", "sid", "cookie", "jwt", "sig", "signature",
        "ticket", "code", "credential", "access", "refresh"
    ]

    static func sanitizeURLString(_ raw: String?, maxLength: Int = 220) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        guard var components = URLComponents(string: raw) else {
            return truncate(raw, maxLength: maxLength)
        }
        if let items = components.queryItems, !items.isEmpty {
            components.queryItems = items.map { item in
                let lowerName = item.name.lowercased()
                let isSensitive = sensitiveKeyTokens.contains { lowerName.contains($0) }
                if isSensitive {
                    return URLQueryItem(name: item.name, value: "***")
                }
                if let value = item.value, value.count > 48 {
                    let prefix = String(value.prefix(16))
                    return URLQueryItem(name: item.name, value: "\(prefix)...")
                }
                return item
            }
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            let lowerFragment = fragment.lowercased()
            if sensitiveKeyTokens.contains(where: { lowerFragment.contains($0) }) || fragment.count > 48 {
                components.fragment = "***"
            }
        }
        let result = components.string ?? raw
        return truncate(result, maxLength: maxLength)
    }

    static func truncate(_ text: String, maxLength: Int) -> String {
        guard maxLength > 3, text.count > maxLength else {
            return text
        }
        return String(text.prefix(maxLength - 3)) + "..."
    }
}

enum PerformanceSystemMetrics {
    private typealias AvailableMemoryFunction = @convention(c) () -> UInt

    private static let availableMemoryFunction: AvailableMemoryFunction? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "os_proc_available_memory") else {
            return nil
        }
        return unsafeBitCast(symbol, to: AvailableMemoryFunction.self)
    }()

    static func sysctlString(_ name: String) -> String {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return ""
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        return String(cString: buffer)
    }

    static func machineIdentifier() -> String {
        let value = sysctlString("hw.machine")
        return value.isEmpty ? UIDevice.current.model : value
    }

    static func osBuildVersion() -> String {
        sysctlString("kern.osversion")
    }

    static func processMemoryInfo() -> (footprintBytes: UInt64, residentBytes: UInt64, availableBytes: UInt64) {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let footprint = vmResult == KERN_SUCCESS ? UInt64(vmInfo.phys_footprint) : 0

        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        let resident = basicResult == KERN_SUCCESS ? UInt64(basicInfo.resident_size) : 0
        let available = availableMemoryFunction.map { UInt64($0()) } ?? 0
        return (footprint, resident, available)
    }

    static func processCPUUsagePercent() -> Double {
        var threadsList: thread_act_array_t?
        var threadsCount = mach_msg_type_number_t(0)
        let kr = task_threads(mach_task_self_, &threadsList, &threadsCount)
        guard kr == KERN_SUCCESS, let list = threadsList else {
            return 0
        }
        defer {
            let size = vm_size_t(MemoryLayout<thread_t>.stride * Int(threadsCount))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), size)
        }

        var totalUsage: Double = 0
        let basicInfoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        for index in 0..<Int(threadsCount) {
            var info = thread_basic_info()
            var count = basicInfoCount
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(list[index], thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            if result == KERN_SUCCESS, (info.flags & TH_FLAGS_IDLE) == 0 {
                totalUsage += (Double(info.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
            }
        }
        return round1(totalUsage)
    }

    static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:
            return "nominal"
        case .fair:
            return "fair"
        case .serious:
            return "serious"
        case .critical:
            return "critical"
        @unknown default:
            return "unknown"
        }
    }

    static func bytesToMB(_ bytes: UInt64) -> Double {
        round1(Double(bytes) / 1_048_576.0)
    }

    static func round1(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10.0).rounded() / 10.0
    }
}

struct DebugEventEntry: Codable, Equatable {
    let timestamp: String
    let category: String
    let level: String
    let message: String
}

struct DebugDeviceSnapshot: Codable {
    let machine: String
    let systemName: String
    let systemVersion: String
    let osBuild: String
    let processorCount: Int
    let activeProcessorCount: Int
    let physicalMemoryMB: Double
    let thermalState: String
    let isLowPowerMode: Bool
    let screenWidth: Double
    let screenHeight: Double
    let screenScale: Double
    let maxRefreshRateHz: Int
    let appVersion: String
    let appBuild: String
    let uptimeSeconds: Double
}

struct DebugNativeSnapshot: Codable {
    let currentFPS: Double
    let minFPS: Double
    let avgFPS: Double
    let maxFrameDurationMs: Double
    let jankFramesOver33ms: Int
    let severeStallsOver100ms: Int
    let freezeStallsOver250ms: Int
    let physFootprintMB: Double
    let residentMemoryMB: Double
    let availableMemoryMB: Double
    let appCPUUsagePercent: Double
    let memoryWarningCount: Int
    let webProcessTerminationCount: Int
    let tabCount: Int
    let activeTabIndex: Int
    let loadedWebTabCount: Int
    let isFullscreen: Bool
    let eyeProtectionEnabled: Bool
    let userAgentMode: String
    let selectedUAName: String
    let customUserAgent: String
    let preferredContentMode: String
    let activeTabUserScriptCount: Int
    let activeTabUserScriptChars: Int
    let enabledUserScriptCount: Int
    let matchedUserScripts: [String]
    let adBlockGlobalEnabled: Bool
    let adBlockEnabledForHost: Bool
    let adBlockReady: Bool
    let adBlockEnabledSubscriptions: Int
    let adBlockRuleListCount: Int
    let adBlockCosmeticScriptCount: Int
    let adBlockCosmeticScriptChars: Int
    let adBlockTotalRuleCount: Int
    let performanceBoostEnabledForHost: Bool
    let performanceBoostGlobalEnabled: Bool
    let nativeCounters: [String: Int]
}

struct DebugSlowResource: Codable {
    let url: String
    let initiatorType: String
    let durationMs: Double
    let transferSizeBytes: Int

    init(url: String, initiatorType: String, durationMs: Double, transferSizeBytes: Int) {
        self.url = PerformanceDebugSanitizer.sanitizeURLString(url)
        self.initiatorType = initiatorType
        self.durationMs = PerformanceSystemMetrics.round1(durationMs)
        self.transferSizeBytes = transferSizeBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawURL = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.url = PerformanceDebugSanitizer.sanitizeURLString(rawURL)
        self.initiatorType = try c.decodeIfPresent(String.self, forKey: .initiatorType) ?? "other"
        self.durationMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .durationMs) ?? 0)
        self.transferSizeBytes = try c.decodeIfPresent(Int.self, forKey: .transferSizeBytes) ?? 0
    }
}

struct DebugNetworkErrorItem: Codable {
    let timestamp: String
    let kind: String
    let method: String
    let url: String
    let status: Int
    let durationMs: Double
    let error: String

    init(timestamp: String, kind: String, method: String, url: String, status: Int, durationMs: Double, error: String) {
        self.timestamp = timestamp
        self.kind = kind
        self.method = method
        self.url = PerformanceDebugSanitizer.sanitizeURLString(url)
        self.status = status
        self.durationMs = PerformanceSystemMetrics.round1(durationMs)
        self.error = PerformanceDebugSanitizer.truncate(error, maxLength: 160)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        self.method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        let rawURL = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.url = PerformanceDebugSanitizer.sanitizeURLString(rawURL)
        self.status = try c.decodeIfPresent(Int.self, forKey: .status) ?? 0
        self.durationMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .durationMs) ?? 0)
        let rawErr = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        self.error = PerformanceDebugSanitizer.truncate(rawErr, maxLength: 160)
    }
}

struct DebugWebSummary: Codable {
    let webFPS: Double
    let minWebFPS: Double
    let maxRafGapMs: Double
    let rafStallsOver100ms: Int
    let longTaskCount: Int
    let longTaskMaxMs: Double
    let eventLoopMaxLagMs: Double
    let domNodeCount: Int
    let mutationRatePerSec: Int
    let activeFetchCount: Int
    let activeEventSourceCount: Int
    let activeWebSocketCount: Int
    let recentWebErrorCount: Int
    let recentNetErrorCount: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.webFPS = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .webFPS) ?? 0)
        self.minWebFPS = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .minWebFPS) ?? 0)
        self.maxRafGapMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .maxRafGapMs) ?? 0)
        self.rafStallsOver100ms = try c.decodeIfPresent(Int.self, forKey: .rafStallsOver100ms) ?? 0
        self.longTaskCount = try c.decodeIfPresent(Int.self, forKey: .longTaskCount) ?? 0
        self.longTaskMaxMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .longTaskMaxMs) ?? 0)
        self.eventLoopMaxLagMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .eventLoopMaxLagMs) ?? 0)
        self.domNodeCount = try c.decodeIfPresent(Int.self, forKey: .domNodeCount) ?? 0
        self.mutationRatePerSec = try c.decodeIfPresent(Int.self, forKey: .mutationRatePerSec) ?? 0
        self.activeFetchCount = try c.decodeIfPresent(Int.self, forKey: .activeFetchCount) ?? 0
        self.activeEventSourceCount = try c.decodeIfPresent(Int.self, forKey: .activeEventSourceCount) ?? 0
        self.activeWebSocketCount = try c.decodeIfPresent(Int.self, forKey: .activeWebSocketCount) ?? 0
        self.recentWebErrorCount = try c.decodeIfPresent(Int.self, forKey: .recentWebErrorCount) ?? 0
        self.recentNetErrorCount = try c.decodeIfPresent(Int.self, forKey: .recentNetErrorCount) ?? 0
    }
}

struct DebugWebSnapshot: Codable {
    var probeActive: Bool
    var probeTimedOut: Bool
    var probeError: String?
    var url: String
    var title: String
    var readyState: String
    var visibilityState: String
    var navigatorUA: String
    var hardwareConcurrency: Int
    var viewportWidth: Int
    var viewportHeight: Int
    var devicePixelRatio: Double
    var webFPS: Double
    var minWebFPS: Double
    var maxRafGapMs: Double
    var rafStallsOver50ms: Int
    var rafStallsOver100ms: Int
    var rafStallsOver250ms: Int
    var eventLoopMaxLagMs: Double
    var eventLoopStallsOver100ms: Int
    var supportsLongTaskAPI: Bool
    var longTaskCount: Int
    var longTaskTotalMs: Double
    var longTaskMaxMs: Double
    var domNodeCount: Int
    var maxDomDepthSampled: Int
    var textCharCount: Int
    var iframeCount: Int
    var canvasCount: Int
    var svgCount: Int
    var imgCount: Int
    var videoCount: Int
    var scriptTagCount: Int
    var styleSheetCount: Int
    var accessibleCssRuleCount: Int
    var adBlockStyleChars: Int
    var adBlockFallbackSelectorCount: Int
    var supportsCssHas: Bool
    var sampledElementsCount: Int
    var backdropFilterCount: Int
    var boxShadowCount: Int
    var cssFilterCount: Int
    var animatedElementCount: Int
    var fixedOrStickyCount: Int
    var mutationRatePerSec: Int
    var peakMutationRatePerSec: Int
    var totalMutationBatches: Int
    var totalAddedNodes: Int
    var hasServiceWorkerController: Bool
    var activeFetchCount: Int
    var activeXhrCount: Int
    var activeEventSourceCount: Int
    var activeWebSocketCount: Int
    var totalFetchCount: Int
    var totalXhrCount: Int
    var navigationTimingMs: [String: Double]
    var resourceCountsByType: [String: Int]
    var totalResourceCount: Int
    var totalResourceTransferKB: Double
    var slowResources: [DebugSlowResource]
    var recentNetworkErrors: [DebugNetworkErrorItem]
    var recentWebErrors: [String]
    var webglRenderer: String
    var jsHeapUsedMB: Double?
    var jsHeapTotalMB: Double?
    var performanceBoostActive: Bool
    var performanceBoostBlockedTelemetry: Int
    var compatibilityPolyfillsApplied: [String]

    static func empty(
        url: String = "",
        title: String = "",
        probeTimedOut: Bool = false,
        probeError: String? = nil
    ) -> DebugWebSnapshot {
        DebugWebSnapshot(
            probeActive: false,
            probeTimedOut: probeTimedOut,
            probeError: probeError,
            url: PerformanceDebugSanitizer.sanitizeURLString(url),
            title: PerformanceDebugSanitizer.truncate(title, maxLength: 120),
            readyState: "",
            visibilityState: "",
            navigatorUA: "",
            hardwareConcurrency: 0,
            viewportWidth: 0,
            viewportHeight: 0,
            devicePixelRatio: 0,
            webFPS: 0,
            minWebFPS: 0,
            maxRafGapMs: 0,
            rafStallsOver50ms: 0,
            rafStallsOver100ms: 0,
            rafStallsOver250ms: 0,
            eventLoopMaxLagMs: 0,
            eventLoopStallsOver100ms: 0,
            supportsLongTaskAPI: false,
            longTaskCount: 0,
            longTaskTotalMs: 0,
            longTaskMaxMs: 0,
            domNodeCount: 0,
            maxDomDepthSampled: 0,
            textCharCount: 0,
            iframeCount: 0,
            canvasCount: 0,
            svgCount: 0,
            imgCount: 0,
            videoCount: 0,
            scriptTagCount: 0,
            styleSheetCount: 0,
            accessibleCssRuleCount: 0,
            adBlockStyleChars: 0,
            adBlockFallbackSelectorCount: 0,
            supportsCssHas: false,
            sampledElementsCount: 0,
            backdropFilterCount: 0,
            boxShadowCount: 0,
            cssFilterCount: 0,
            animatedElementCount: 0,
            fixedOrStickyCount: 0,
            mutationRatePerSec: 0,
            peakMutationRatePerSec: 0,
            totalMutationBatches: 0,
            totalAddedNodes: 0,
            hasServiceWorkerController: false,
            activeFetchCount: 0,
            activeXhrCount: 0,
            activeEventSourceCount: 0,
            activeWebSocketCount: 0,
            totalFetchCount: 0,
            totalXhrCount: 0,
            navigationTimingMs: [:],
            resourceCountsByType: [:],
            totalResourceCount: 0,
            totalResourceTransferKB: 0,
            slowResources: [],
            recentNetworkErrors: [],
            recentWebErrors: [],
            webglRenderer: "",
            jsHeapUsedMB: nil,
            jsHeapTotalMB: nil,
            performanceBoostActive: false,
            performanceBoostBlockedTelemetry: 0,
            compatibilityPolyfillsApplied: []
        )
    }

    init(
        probeActive: Bool,
        probeTimedOut: Bool,
        probeError: String?,
        url: String,
        title: String,
        readyState: String,
        visibilityState: String,
        navigatorUA: String,
        hardwareConcurrency: Int,
        viewportWidth: Int,
        viewportHeight: Int,
        devicePixelRatio: Double,
        webFPS: Double,
        minWebFPS: Double,
        maxRafGapMs: Double,
        rafStallsOver50ms: Int,
        rafStallsOver100ms: Int,
        rafStallsOver250ms: Int,
        eventLoopMaxLagMs: Double,
        eventLoopStallsOver100ms: Int,
        supportsLongTaskAPI: Bool,
        longTaskCount: Int,
        longTaskTotalMs: Double,
        longTaskMaxMs: Double,
        domNodeCount: Int,
        maxDomDepthSampled: Int,
        textCharCount: Int,
        iframeCount: Int,
        canvasCount: Int,
        svgCount: Int,
        imgCount: Int,
        videoCount: Int,
        scriptTagCount: Int,
        styleSheetCount: Int,
        accessibleCssRuleCount: Int,
        adBlockStyleChars: Int,
        adBlockFallbackSelectorCount: Int,
        supportsCssHas: Bool,
        sampledElementsCount: Int,
        backdropFilterCount: Int,
        boxShadowCount: Int,
        cssFilterCount: Int,
        animatedElementCount: Int,
        fixedOrStickyCount: Int,
        mutationRatePerSec: Int,
        peakMutationRatePerSec: Int,
        totalMutationBatches: Int,
        totalAddedNodes: Int,
        hasServiceWorkerController: Bool,
        activeFetchCount: Int,
        activeXhrCount: Int,
        activeEventSourceCount: Int,
        activeWebSocketCount: Int,
        totalFetchCount: Int,
        totalXhrCount: Int,
        navigationTimingMs: [String: Double],
        resourceCountsByType: [String: Int],
        totalResourceCount: Int,
        totalResourceTransferKB: Double,
        slowResources: [DebugSlowResource],
        recentNetworkErrors: [DebugNetworkErrorItem],
        recentWebErrors: [String],
        webglRenderer: String,
        jsHeapUsedMB: Double?,
        jsHeapTotalMB: Double?,
        performanceBoostActive: Bool = false,
        performanceBoostBlockedTelemetry: Int = 0,
        compatibilityPolyfillsApplied: [String] = []
    ) {
        self.probeActive = probeActive
        self.probeTimedOut = probeTimedOut
        self.probeError = probeError
        self.url = url
        self.title = title
        self.readyState = readyState
        self.visibilityState = visibilityState
        self.navigatorUA = navigatorUA
        self.hardwareConcurrency = hardwareConcurrency
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.devicePixelRatio = devicePixelRatio
        self.webFPS = webFPS
        self.minWebFPS = minWebFPS
        self.maxRafGapMs = maxRafGapMs
        self.rafStallsOver50ms = rafStallsOver50ms
        self.rafStallsOver100ms = rafStallsOver100ms
        self.rafStallsOver250ms = rafStallsOver250ms
        self.eventLoopMaxLagMs = eventLoopMaxLagMs
        self.eventLoopStallsOver100ms = eventLoopStallsOver100ms
        self.supportsLongTaskAPI = supportsLongTaskAPI
        self.longTaskCount = longTaskCount
        self.longTaskTotalMs = longTaskTotalMs
        self.longTaskMaxMs = longTaskMaxMs
        self.domNodeCount = domNodeCount
        self.maxDomDepthSampled = maxDomDepthSampled
        self.textCharCount = textCharCount
        self.iframeCount = iframeCount
        self.canvasCount = canvasCount
        self.svgCount = svgCount
        self.imgCount = imgCount
        self.videoCount = videoCount
        self.scriptTagCount = scriptTagCount
        self.styleSheetCount = styleSheetCount
        self.accessibleCssRuleCount = accessibleCssRuleCount
        self.adBlockStyleChars = adBlockStyleChars
        self.adBlockFallbackSelectorCount = adBlockFallbackSelectorCount
        self.supportsCssHas = supportsCssHas
        self.sampledElementsCount = sampledElementsCount
        self.backdropFilterCount = backdropFilterCount
        self.boxShadowCount = boxShadowCount
        self.cssFilterCount = cssFilterCount
        self.animatedElementCount = animatedElementCount
        self.fixedOrStickyCount = fixedOrStickyCount
        self.mutationRatePerSec = mutationRatePerSec
        self.peakMutationRatePerSec = peakMutationRatePerSec
        self.totalMutationBatches = totalMutationBatches
        self.totalAddedNodes = totalAddedNodes
        self.hasServiceWorkerController = hasServiceWorkerController
        self.activeFetchCount = activeFetchCount
        self.activeXhrCount = activeXhrCount
        self.activeEventSourceCount = activeEventSourceCount
        self.activeWebSocketCount = activeWebSocketCount
        self.totalFetchCount = totalFetchCount
        self.totalXhrCount = totalXhrCount
        self.navigationTimingMs = navigationTimingMs
        self.resourceCountsByType = resourceCountsByType
        self.totalResourceCount = totalResourceCount
        self.totalResourceTransferKB = totalResourceTransferKB
        self.slowResources = slowResources
        self.recentNetworkErrors = recentNetworkErrors
        self.recentWebErrors = recentWebErrors
        self.webglRenderer = webglRenderer
        self.jsHeapUsedMB = jsHeapUsedMB
        self.jsHeapTotalMB = jsHeapTotalMB
        self.performanceBoostActive = performanceBoostActive
        self.performanceBoostBlockedTelemetry = performanceBoostBlockedTelemetry
        self.compatibilityPolyfillsApplied = compatibilityPolyfillsApplied
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.probeActive = try c.decodeIfPresent(Bool.self, forKey: .probeActive) ?? true
        self.probeTimedOut = try c.decodeIfPresent(Bool.self, forKey: .probeTimedOut) ?? false
        self.probeError = try c.decodeIfPresent(String.self, forKey: .probeError)
        self.url = PerformanceDebugSanitizer.sanitizeURLString(try c.decodeIfPresent(String.self, forKey: .url))
        self.title = PerformanceDebugSanitizer.truncate(try c.decodeIfPresent(String.self, forKey: .title) ?? "", maxLength: 120)
        self.readyState = try c.decodeIfPresent(String.self, forKey: .readyState) ?? ""
        self.visibilityState = try c.decodeIfPresent(String.self, forKey: .visibilityState) ?? ""
        self.navigatorUA = try c.decodeIfPresent(String.self, forKey: .navigatorUA) ?? ""
        self.hardwareConcurrency = try c.decodeIfPresent(Int.self, forKey: .hardwareConcurrency) ?? 0
        self.viewportWidth = try c.decodeIfPresent(Int.self, forKey: .viewportWidth) ?? 0
        self.viewportHeight = try c.decodeIfPresent(Int.self, forKey: .viewportHeight) ?? 0
        self.devicePixelRatio = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .devicePixelRatio) ?? 0)
        self.webFPS = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .webFPS) ?? 0)
        self.minWebFPS = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .minWebFPS) ?? 0)
        self.maxRafGapMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .maxRafGapMs) ?? 0)
        self.rafStallsOver50ms = try c.decodeIfPresent(Int.self, forKey: .rafStallsOver50ms) ?? 0
        self.rafStallsOver100ms = try c.decodeIfPresent(Int.self, forKey: .rafStallsOver100ms) ?? 0
        self.rafStallsOver250ms = try c.decodeIfPresent(Int.self, forKey: .rafStallsOver250ms) ?? 0
        self.eventLoopMaxLagMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .eventLoopMaxLagMs) ?? 0)
        self.eventLoopStallsOver100ms = try c.decodeIfPresent(Int.self, forKey: .eventLoopStallsOver100ms) ?? 0
        self.supportsLongTaskAPI = try c.decodeIfPresent(Bool.self, forKey: .supportsLongTaskAPI) ?? false
        self.longTaskCount = try c.decodeIfPresent(Int.self, forKey: .longTaskCount) ?? 0
        self.longTaskTotalMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .longTaskTotalMs) ?? 0)
        self.longTaskMaxMs = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .longTaskMaxMs) ?? 0)
        self.domNodeCount = try c.decodeIfPresent(Int.self, forKey: .domNodeCount) ?? 0
        self.maxDomDepthSampled = try c.decodeIfPresent(Int.self, forKey: .maxDomDepthSampled) ?? 0
        self.textCharCount = try c.decodeIfPresent(Int.self, forKey: .textCharCount) ?? 0
        self.iframeCount = try c.decodeIfPresent(Int.self, forKey: .iframeCount) ?? 0
        self.canvasCount = try c.decodeIfPresent(Int.self, forKey: .canvasCount) ?? 0
        self.svgCount = try c.decodeIfPresent(Int.self, forKey: .svgCount) ?? 0
        self.imgCount = try c.decodeIfPresent(Int.self, forKey: .imgCount) ?? 0
        self.videoCount = try c.decodeIfPresent(Int.self, forKey: .videoCount) ?? 0
        self.scriptTagCount = try c.decodeIfPresent(Int.self, forKey: .scriptTagCount) ?? 0
        self.styleSheetCount = try c.decodeIfPresent(Int.self, forKey: .styleSheetCount) ?? 0
        self.accessibleCssRuleCount = try c.decodeIfPresent(Int.self, forKey: .accessibleCssRuleCount) ?? 0
        self.adBlockStyleChars = try c.decodeIfPresent(Int.self, forKey: .adBlockStyleChars) ?? 0
        self.adBlockFallbackSelectorCount = try c.decodeIfPresent(Int.self, forKey: .adBlockFallbackSelectorCount) ?? 0
        self.supportsCssHas = try c.decodeIfPresent(Bool.self, forKey: .supportsCssHas) ?? false
        self.sampledElementsCount = try c.decodeIfPresent(Int.self, forKey: .sampledElementsCount) ?? 0
        self.backdropFilterCount = try c.decodeIfPresent(Int.self, forKey: .backdropFilterCount) ?? 0
        self.boxShadowCount = try c.decodeIfPresent(Int.self, forKey: .boxShadowCount) ?? 0
        self.cssFilterCount = try c.decodeIfPresent(Int.self, forKey: .cssFilterCount) ?? 0
        self.animatedElementCount = try c.decodeIfPresent(Int.self, forKey: .animatedElementCount) ?? 0
        self.fixedOrStickyCount = try c.decodeIfPresent(Int.self, forKey: .fixedOrStickyCount) ?? 0
        self.mutationRatePerSec = try c.decodeIfPresent(Int.self, forKey: .mutationRatePerSec) ?? 0
        self.peakMutationRatePerSec = try c.decodeIfPresent(Int.self, forKey: .peakMutationRatePerSec) ?? 0
        self.totalMutationBatches = try c.decodeIfPresent(Int.self, forKey: .totalMutationBatches) ?? 0
        self.totalAddedNodes = try c.decodeIfPresent(Int.self, forKey: .totalAddedNodes) ?? 0
        self.hasServiceWorkerController = try c.decodeIfPresent(Bool.self, forKey: .hasServiceWorkerController) ?? false
        self.activeFetchCount = try c.decodeIfPresent(Int.self, forKey: .activeFetchCount) ?? 0
        self.activeXhrCount = try c.decodeIfPresent(Int.self, forKey: .activeXhrCount) ?? 0
        self.activeEventSourceCount = try c.decodeIfPresent(Int.self, forKey: .activeEventSourceCount) ?? 0
        self.activeWebSocketCount = try c.decodeIfPresent(Int.self, forKey: .activeWebSocketCount) ?? 0
        self.totalFetchCount = try c.decodeIfPresent(Int.self, forKey: .totalFetchCount) ?? 0
        self.totalXhrCount = try c.decodeIfPresent(Int.self, forKey: .totalXhrCount) ?? 0
        self.navigationTimingMs = try c.decodeIfPresent([String: Double].self, forKey: .navigationTimingMs) ?? [:]
        self.resourceCountsByType = try c.decodeIfPresent([String: Int].self, forKey: .resourceCountsByType) ?? [:]
        self.totalResourceCount = try c.decodeIfPresent(Int.self, forKey: .totalResourceCount) ?? 0
        self.totalResourceTransferKB = PerformanceSystemMetrics.round1(try c.decodeIfPresent(Double.self, forKey: .totalResourceTransferKB) ?? 0)
        self.slowResources = try c.decodeIfPresent([DebugSlowResource].self, forKey: .slowResources) ?? []
        self.recentNetworkErrors = try c.decodeIfPresent([DebugNetworkErrorItem].self, forKey: .recentNetworkErrors) ?? []
        let rawErrors = try c.decodeIfPresent([String].self, forKey: .recentWebErrors) ?? []
        self.recentWebErrors = rawErrors.map { PerformanceDebugSanitizer.truncate($0, maxLength: 240) }
        self.webglRenderer = try c.decodeIfPresent(String.self, forKey: .webglRenderer) ?? ""
        self.jsHeapUsedMB = try c.decodeIfPresent(Double.self, forKey: .jsHeapUsedMB)
        self.jsHeapTotalMB = try c.decodeIfPresent(Double.self, forKey: .jsHeapTotalMB)
        self.performanceBoostActive = try c.decodeIfPresent(Bool.self, forKey: .performanceBoostActive) ?? false
        self.performanceBoostBlockedTelemetry = try c.decodeIfPresent(Int.self, forKey: .performanceBoostBlockedTelemetry) ?? 0
        self.compatibilityPolyfillsApplied = try c.decodeIfPresent([String].self, forKey: .compatibilityPolyfillsApplied) ?? []
    }
}

struct PerformanceDebugReport: Codable {
    let reportVersion: Int
    let capturedAt: String
    let pageURL: String
    let pageTitle: String
    let device: DebugDeviceSnapshot
    let native: DebugNativeSnapshot
    let web: DebugWebSnapshot
    let events: [DebugEventEntry]

    func formattedJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    func formattedClipboardText() -> String {
        let webFPSLabel = web.probeTimedOut ? "超时无响应" : String(format: "%.1f (低%.1f)", web.webFPS, web.minWebFPS)
        let summaryLines = [
            "=== SimpleBrowser 性能调试报告 ===",
            "时间: \(capturedAt)",
            "页面: \(pageURL.isEmpty ? "主页" : pageURL)",
            "设备: \(device.machine) | \(device.systemName) \(device.systemVersion) (\(device.osBuild)) | 物理内存 \(Int(device.physicalMemoryMB))MB | 发热 \(device.thermalState) | 低电量 \(device.isLowPowerMode ? "开" : "关")",
            "原生: FPS \(String(format: "%.1f", native.currentFPS)) (低\(String(format: "%.1f", native.minFPS)), 最大帧\(Int(native.maxFrameDurationMs))ms) | 内存 \(native.physFootprintMB)MB (可用 \(native.availableMemoryMB)MB) | CPU \(native.appCPUUsagePercent)% | 标签 \(native.tabCount) | 崩溃重载 \(native.webProcessTerminationCount)次",
            "网页: FPS \(webFPSLabel) | 最大rAF间隔 \(Int(web.maxRafGapMs))ms | 事件循环最大延迟 \(Int(web.eventLoopMaxLagMs))ms | DOM \(web.domNodeCount) | 变更 \(web.mutationRatePerSec)/s (峰值\(web.peakMutationRatePerSec)/s) | 极速优化 \(native.performanceBoostEnabledForHost ? "开" : "关") | 广告过滤 \(native.adBlockEnabledForHost ? "开" : "关") | UA模式 \(native.userAgentMode)",
            "--- JSON ---",
            formattedJSONString()
        ]
        return summaryLines.joined(separator: "\n")
    }
}

private final class DisplayLinkTargetProxy: NSObject {
    weak var owner: PerformanceDebugManager?

    init(owner: PerformanceDebugManager) {
        self.owner = owner
    }

    @objc func handleTick(_ link: CADisplayLink) {
        owner?.handleDisplayLinkTick(link)
    }
}

final class PerformanceDebugManager {
    static let shared = PerformanceDebugManager()
    static let didToggleNotification = NSNotification.Name("PerformanceDebugManagerDidToggleNotification")
    static let probeScriptIdentifier = "__simple_perf_debug_probe__"

    private let enabledKey = "simple_perf_debug_enabled_v1"
    private let maxEventCount = 80
    private let launchDate = Date()
    private let cachedMachineIdentifier = PerformanceSystemMetrics.machineIdentifier()
    private let cachedOSBuildVersion = PerformanceSystemMetrics.osBuildVersion()
    private let cachedPhysicalMemoryMB = PerformanceSystemMetrics.bytesToMB(ProcessInfo.processInfo.physicalMemory)
    private let cachedAppVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    private let cachedAppBuild: String = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    private var lastPanelUpdateTimestamp: CFTimeInterval = 0

    private let stateLock = NSLock()
    private var cachedEnabled: Bool
    private var events: [DebugEventEntry] = []
    private var counters: [String: Int] = [:]
    private var memoryWarningCount = 0
    private var webProcessTerminationCount = 0

    private weak var browserViewController: BrowserViewController?
    private var overlayView: FloatingDebugOverlayView?

    private var displayLink: CADisplayLink?
    private var sampleTimer: Timer?

    private var lastFrameTimestamp: CFTimeInterval = 0
    private var fpsWindowStart: CFTimeInterval = 0
    private var fpsWindowFrames: Int = 0
    private var currentFPS: Double = 0
    private var minFPS: Double = 0
    private var fpsSum: Double = 0
    private var fpsSampleCount: Int = 0
    private var maxFrameDurationMs: Double = 0
    private var jankFramesOver33ms: Int = 0
    private var severeStallsOver100ms: Int = 0
    private var freezeStallsOver250ms: Int = 0
    private var ignoreStallsUntil: CFTimeInterval = 0

    private var lastMemoryFootprintMB: Double = 0
    private var lastResidentMB: Double = 0
    private var lastAvailableMB: Double = 0
    private var lastCPUUsagePercent: Double = 0

    private var latestWebSummary: DebugWebSummary?
    private var latestWebSnapshot: DebugWebSnapshot?
    private var lastReport: PerformanceDebugReport?
    private var isSummaryPollInFlight = false
    private var summaryPollStartedAt: CFTimeInterval = 0
    private var isWebUnresponsive = false

    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    var isEnabled: Bool {
        get {
            stateLock.lock()
            let value = cachedEnabled
            stateLock.unlock()
            return value
        }
        set {
            setEnabled(newValue)
        }
    }

    private init() {
        cachedEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    func setEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = (cachedEnabled != enabled)
        cachedEnabled = enabled
        stateLock.unlock()

        UserDefaults.standard.set(enabled, forKey: enabledKey)

        let applyOnMain = { [weak self] in
            guard let self = self else { return }
            if enabled {
                self.startMonitoring()
                self.ensureOverlayVisible()
                self.recordEvent(category: "native", level: "info", message: "已开启悬浮调试监控")
            } else {
                self.stopMonitoring()
                self.hideOverlay()
            }
            if changed {
                NotificationCenter.default.post(
                    name: Self.didToggleNotification,
                    object: nil,
                    userInfo: ["enabled": enabled]
                )
            }
        }

        if Thread.isMainThread {
            applyOnMain()
        } else {
            DispatchQueue.main.async(execute: applyOnMain)
        }
    }

    func attach(to browserVC: BrowserViewController) {
        browserViewController = browserVC
        if isEnabled {
            startMonitoring()
            ensureOverlayVisible()
        } else {
            hideOverlay()
        }
    }

    func bringOverlayToFront(below topView: UIView? = nil) {
        guard let overlay = overlayView, let superview = overlay.superview else { return }
        if let topView = topView, topView.superview === superview {
            superview.insertSubview(overlay, belowSubview: topView)
        } else {
            superview.bringSubviewToFront(overlay)
        }
    }

    func isTouchInDebugUI(_ touch: UITouch) -> Bool {
        guard let overlay = overlayView, !overlay.isHidden else { return false }
        let point = touch.location(in: overlay)
        return overlay.containsInteractivePoint(point)
    }

    func handleActiveTabChanged() {
        guard isEnabled else { return }
        latestWebSummary = nil
        latestWebSnapshot = nil
        isSummaryPollInFlight = false
        isWebUnresponsive = false
        if let tab = browserViewController?.activeTab {
            tab.applyDebugMonitoringState(enabled: true)
            let urlText = PerformanceDebugSanitizer.sanitizeURLString(tab.url?.absoluteString)
            recordEvent(category: "webkit", level: "info", message: "切换标签页: \(urlText.isEmpty ? "主页" : urlText)")
        }
        refreshUI()
    }

    func resetMetrics() {
        stateLock.lock()
        events.removeAll()
        counters.removeAll()
        memoryWarningCount = 0
        webProcessTerminationCount = 0
        stateLock.unlock()

        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        currentFPS = 0
        minFPS = 0
        fpsSum = 0
        fpsSampleCount = 0
        maxFrameDurationMs = 0
        jankFramesOver33ms = 0
        severeStallsOver100ms = 0
        freezeStallsOver250ms = 0
        latestWebSummary = nil
        latestWebSnapshot = nil
        lastReport = nil
        isWebUnresponsive = false

        if let tab = browserViewController?.activeTab, !tab.isOnHome {
            tab.webView.evaluateJavaScript(
                "if (window.__simple_debug_probe__) { window.__simple_debug_probe__.reset(); }",
                completionHandler: nil
            )
        }
        recordEvent(category: "native", level: "info", message: "已清空调试记录与统计峰值")
        refreshFullSnapshotForPanel()
    }

    func incrementCounter(_ key: String) {
        guard isEnabled else { return }
        stateLock.lock()
        counters[key, default: 0] += 1
        stateLock.unlock()
    }

    func recordMemoryWarning() {
        guard isEnabled else { return }
        stateLock.lock()
        memoryWarningCount += 1
        let count = memoryWarningCount
        stateLock.unlock()
        recordEvent(category: "memory", level: "warn", message: "收到系统内存警告 #\(count)")
    }

    func recordWebProcessTermination(url: URL?) {
        guard isEnabled else { return }
        stateLock.lock()
        webProcessTerminationCount += 1
        let count = webProcessTerminationCount
        stateLock.unlock()
        let safeURL = PerformanceDebugSanitizer.sanitizeURLString(url?.absoluteString)
        recordEvent(category: "webkit", level: "error", message: "WebContent进程被系统终止 #\(count): \(safeURL)")
    }

    func recordEvent(category: String, level: String = "info", message: String) {
        guard isEnabled else { return }
        let cleanMsg = PerformanceDebugSanitizer.truncate(message, maxLength: 240)
        stateLock.lock()
        let ts = timeFormatter.string(from: Date())
        events.append(DebugEventEntry(timestamp: ts, category: category, level: level, message: cleanMsg))
        if events.count > maxEventCount {
            events.removeFirst(events.count - maxEventCount)
        }
        stateLock.unlock()
    }

    func recordedEventsSnapshot() -> [DebugEventEntry] {
        stateLock.lock()
        let copy = events
        stateLock.unlock()
        return copy
    }

    func handleWebDebugMessage(_ body: Any) {
        guard isEnabled, let dict = body as? [String: Any] else { return }
        let kind = (dict["kind"] as? String) ?? "web"
        let level = (dict["level"] as? String) ?? "warn"
        let message = (dict["message"] as? String) ?? ""
        if !message.isEmpty {
            recordEvent(category: kind, level: level, message: message)
        }
    }

    @objc private func handleAppWillResignActive() {
        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        ignoreStallsUntil = CACurrentMediaTime() + 1.5
    }

    @objc private func handleAppDidBecomeActive() {
        lastFrameTimestamp = 0
        fpsWindowStart = 0
        fpsWindowFrames = 0
        ignoreStallsUntil = CACurrentMediaTime() + 1.2
    }

    private func startMonitoring() {
        if displayLink == nil {
            lastFrameTimestamp = 0
            fpsWindowStart = 0
            fpsWindowFrames = 0
            ignoreStallsUntil = CACurrentMediaTime() + 0.8
            let proxy = DisplayLinkTargetProxy(owner: self)
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkTargetProxy.handleTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        if sampleTimer == nil {
            sampleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.handleSampleTimerTick()
            }
            if let timer = sampleTimer {
                RunLoop.main.add(timer, forMode: .common)
            }
            handleSampleTimerTick()
        }
    }

    private func stopMonitoring() {
        displayLink?.invalidate()
        displayLink = nil
        sampleTimer?.invalidate()
        sampleTimer = nil
        isSummaryPollInFlight = false
        isWebUnresponsive = false
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = link.timestamp
        guard lastFrameTimestamp > 0 else {
            lastFrameTimestamp = now
            fpsWindowStart = now
            fpsWindowFrames = 0
            return
        }

        let dt = now - lastFrameTimestamp
        lastFrameTimestamp = now

        if now >= ignoreStallsUntil && dt > 0 && dt < 30.0 {
            let dtMs = dt * 1000.0
            if dtMs > maxFrameDurationMs {
                maxFrameDurationMs = PerformanceSystemMetrics.round1(dtMs)
            }
            if dtMs > 33.3 {
                jankFramesOver33ms += 1
            }
            if dtMs > 100.0 {
                severeStallsOver100ms += 1
                recordEvent(
                    category: "native",
                    level: dtMs > 250.0 ? "error" : "warn",
                    message: "原生主线程卡顿 \(Int(dtMs))ms"
                )
            }
            if dtMs > 250.0 {
                freezeStallsOver250ms += 1
            }
        }

        fpsWindowFrames += 1
        let elapsed = now - fpsWindowStart
        if elapsed >= 0.5 {
            let fps = Double(fpsWindowFrames) / elapsed
            currentFPS = PerformanceSystemMetrics.round1(fps)
            if now >= ignoreStallsUntil && fps > 0 {
                if minFPS == 0 || currentFPS < minFPS {
                    minFPS = currentFPS
                }
                fpsSum += currentFPS
                fpsSampleCount += 1
            }
            fpsWindowStart = now
            fpsWindowFrames = 0
        }
    }

    private func handleSampleTimerTick() {
        let mem = PerformanceSystemMetrics.processMemoryInfo()
        lastMemoryFootprintMB = PerformanceSystemMetrics.bytesToMB(mem.footprintBytes)
        lastResidentMB = PerformanceSystemMetrics.bytesToMB(mem.residentBytes)
        lastAvailableMB = PerformanceSystemMetrics.bytesToMB(mem.availableBytes)
        lastCPUUsagePercent = PerformanceSystemMetrics.processCPUUsagePercent()

        pollActiveWebSummaryIfNeeded()
        refreshUI()
    }

    private func pollActiveWebSummaryIfNeeded() {
        guard let vc = browserViewController else { return }
        let tab = vc.activeTab
        guard !tab.isOnHome, !tab.isDisplayingFailurePage, tab.url != nil else {
            latestWebSummary = nil
            isWebUnresponsive = false
            return
        }

        let now = CACurrentMediaTime()
        if isSummaryPollInFlight {
            if (now - summaryPollStartedAt) >= 2.0 {
                isWebUnresponsive = true
                refreshUI()
            }
            return
        }

        isSummaryPollInFlight = true
        summaryPollStartedAt = now
        let targetTabId = tab.id

        let js = """
        (function() {
            if (!window.__simple_debug_probe__ || !window.__simple_debug_probe__.active) {
                return "__NEEDS_INJECT__";
            }
            return window.__simple_debug_probe__.getSummary();
        })();
        """

        tab.webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self else { return }
            self.isSummaryPollInFlight = false
            self.isWebUnresponsive = false

            guard self.browserViewController?.activeTab.id == targetTabId else { return }
            if let str = result as? String {
                if str == "__NEEDS_INJECT__" {
                    tab.applyDebugMonitoringState(enabled: true)
                    return
                }
                if let data = str.data(using: .utf8),
                   let summary = try? JSONDecoder().decode(DebugWebSummary.self, from: data) {
                    self.latestWebSummary = summary
                }
            }
            self.refreshPillOnly()
        }
    }

    private func ensureOverlayVisible() {
        guard let vc = browserViewController else { return }
        if let existing = overlayView, existing.superview === vc.view {
            existing.isHidden = false
            bringOverlayToFront(below: vc.currentToastView)
            refreshUI(forcePanel: true)
            return
        }

        overlayView?.removeFromSuperview()
        let overlay = FloatingDebugOverlayView(frame: vc.view.bounds)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.onCopyTapped = { [weak self] completion in
            self?.copyFullReportToClipboard(showToast: true) { report in
                completion(!report.web.probeTimedOut)
            }
        }
        overlay.onRefreshTapped = { [weak self] in
            self?.refreshFullSnapshotForPanel()
        }
        overlay.onClearTapped = { [weak self] in
            self?.resetMetrics()
        }
        overlay.onExpandChanged = { [weak self] isExpanded in
            if isExpanded {
                self?.refreshFullSnapshotForPanel()
            } else {
                self?.refreshPillOnly()
            }
        }

        vc.view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: vc.view.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: vc.view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: vc.view.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: vc.view.bottomAnchor)
        ])
        overlayView = overlay
        bringOverlayToFront(below: vc.currentToastView)
        refreshUI(forcePanel: true)
    }

    private func hideOverlay() {
        overlayView?.removeFromSuperview()
        overlayView = nil
    }

    func refreshFullSnapshotForPanel() {
        guard isEnabled else { return }
        collectFullReport { [weak self] report in
            guard let self = self else { return }
            self.lastReport = report
            self.latestWebSnapshot = report.web
            self.refreshUI(forcePanel: true)
        }
    }

    func copyFullReportToClipboard(showToast: Bool = true, completion: ((PerformanceDebugReport) -> Void)? = nil) {
        collectFullReport { [weak self] report in
            guard let self = self else { return }
            self.lastReport = report
            self.latestWebSnapshot = report.web
            let text = report.formattedClipboardText()
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if showToast {
                if report.web.probeTimedOut {
                    self.browserViewController?.showToastNotice("已复制调试数据，网页主线程无响应")
                } else {
                    self.browserViewController?.showToastNotice("已复制调试数据")
                }
            }
            self.refreshUI()
            completion?(report)
        }
    }

    func collectFullReport(completion: @escaping (PerformanceDebugReport) -> Void) {
        let deviceSnapshot = buildDeviceSnapshot()
        let nativeSnapshot = buildNativeSnapshot()
        let currentEvents = recordedEventsSnapshot()
        let capturedAt = isoFormatter.string(from: Date())

        guard let vc = browserViewController else {
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: "",
                pageTitle: "",
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: DebugWebSnapshot.empty(probeError: "浏览器视图未挂载"),
                events: currentEvents
            )
            completion(report)
            return
        }

        let tab = vc.activeTab
        let safePageURL = PerformanceDebugSanitizer.sanitizeURLString(tab.url?.absoluteString ?? tab.webView.url?.absoluteString)
        let safeTitle = PerformanceDebugSanitizer.truncate(tab.title, maxLength: 120)

        if tab.isOnHome || tab.isDisplayingFailurePage || safePageURL.isEmpty {
            let web = DebugWebSnapshot.empty(
                url: safePageURL,
                title: safeTitle,
                probeError: tab.isOnHome ? "当前在主页" : "当前在错误页"
            )
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: safePageURL,
                pageTitle: safeTitle,
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: web,
                events: currentEvents
            )
            completion(report)
            return
        }

        var completed = false
        let finish: (DebugWebSnapshot) -> Void = { webSnapshot in
            guard !completed else { return }
            completed = true
            let report = PerformanceDebugReport(
                reportVersion: 1,
                capturedAt: capturedAt,
                pageURL: safePageURL,
                pageTitle: safeTitle,
                device: deviceSnapshot,
                native: nativeSnapshot,
                web: webSnapshot,
                events: self.recordedEventsSnapshot()
            )
            completion(report)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard !completed else { return }
            var fallback = self?.latestWebSnapshot ?? DebugWebSnapshot.empty(url: safePageURL, title: safeTitle)
            if let summary = self?.latestWebSummary {
                fallback.webFPS = summary.webFPS
                fallback.minWebFPS = summary.minWebFPS
                fallback.maxRafGapMs = summary.maxRafGapMs
                fallback.rafStallsOver100ms = summary.rafStallsOver100ms
                fallback.longTaskCount = summary.longTaskCount
                fallback.longTaskMaxMs = summary.longTaskMaxMs
                fallback.eventLoopMaxLagMs = summary.eventLoopMaxLagMs
                fallback.domNodeCount = summary.domNodeCount
                fallback.mutationRatePerSec = summary.mutationRatePerSec
            }
            fallback.probeTimedOut = true
            fallback.probeError = "网页JS主线程超过1500ms无响应"
            self?.recordEvent(category: "web", level: "error", message: "采样超时: 网页JS主线程超过1500ms无响应")
            finish(fallback)
        }

        let evalJS = """
        (function() {
            if (!window.__simple_debug_probe__ || !window.__simple_debug_probe__.active) {
                \(Self.probeScriptSource)
            }
            if (window.__simple_debug_probe__) {
                return window.__simple_debug_probe__.collectSnapshot();
            }
            return "";
        })();
        """

        tab.webView.evaluateJavaScript(evalJS) { result, error in
            guard !completed else { return }
            if let str = result as? String, !str.isEmpty,
               let data = str.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(DebugWebSnapshot.self, from: data) {
                finish(decoded)
                return
            }
            let errText = error?.localizedDescription ?? "网页快照解析失败"
            finish(DebugWebSnapshot.empty(url: safePageURL, title: safeTitle, probeError: errText))
        }
    }

    private func buildDeviceSnapshot() -> DebugDeviceSnapshot {
        let processInfo = ProcessInfo.processInfo
        let screen = UIScreen.main
        return DebugDeviceSnapshot(
            machine: cachedMachineIdentifier,
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion,
            osBuild: cachedOSBuildVersion,
            processorCount: processInfo.processorCount,
            activeProcessorCount: processInfo.activeProcessorCount,
            physicalMemoryMB: cachedPhysicalMemoryMB,
            thermalState: PerformanceSystemMetrics.thermalStateName(processInfo.thermalState),
            isLowPowerMode: processInfo.isLowPowerModeEnabled,
            screenWidth: PerformanceSystemMetrics.round1(Double(screen.bounds.width)),
            screenHeight: PerformanceSystemMetrics.round1(Double(screen.bounds.height)),
            screenScale: PerformanceSystemMetrics.round1(Double(screen.scale)),
            maxRefreshRateHz: screen.maximumFramesPerSecond,
            appVersion: cachedAppVersion,
            appBuild: cachedAppBuild,
            uptimeSeconds: PerformanceSystemMetrics.round1(Date().timeIntervalSince(launchDate))
        )
    }

    private func buildNativeSnapshot(refreshSystemMetrics: Bool = true) -> DebugNativeSnapshot {
        if refreshSystemMetrics {
            let mem = PerformanceSystemMetrics.processMemoryInfo()
            lastMemoryFootprintMB = PerformanceSystemMetrics.bytesToMB(mem.footprintBytes)
            lastResidentMB = PerformanceSystemMetrics.bytesToMB(mem.residentBytes)
            lastAvailableMB = PerformanceSystemMetrics.bytesToMB(mem.availableBytes)
            lastCPUUsagePercent = PerformanceSystemMetrics.processCPUUsagePercent()
        }

        let footprintMB = lastMemoryFootprintMB
        let residentMB = lastResidentMB
        let availableMB = lastAvailableMB
        let cpuUsage = lastCPUUsagePercent

        let vc = browserViewController
        let tabs = vc?.tabs ?? []
        let activeIndex = vc?.activeTabIndex ?? 0
        let activeTab = vc?.activeTab
        let currentURLString = activeTab?.url?.absoluteString ?? activeTab?.webView.url?.absoluteString ?? ""
        let currentHost = activeTab?.url?.host ?? activeTab?.webView.url?.host

        let loadedWebTabCount = tabs.filter { tab in
            guard let urlStr = tab.webView.url?.absoluteString else { return false }
            return !urlStr.isEmpty && urlStr != "about:blank"
        }.count

        let selectedUA = UserAgentStore.shared.getSelectedItem()
        let preferredMode: String
        if let mode = activeTab?.webView.configuration.defaultWebpagePreferences.preferredContentMode {
            switch mode {
            case .desktop:
                preferredMode = "desktop"
            case .mobile:
                preferredMode = "mobile"
            case .recommended:
                preferredMode = "recommended"
            @unknown default:
                preferredMode = "unknown"
            }
        } else {
            preferredMode = "unknown"
        }

        let activeScriptCount = activeTab?.cachedUserScriptCount ?? 0
        let activeUserScriptChars = activeTab?.cachedUserScriptChars ?? 0

        let allUserScripts = UserScriptStore.shared.loadScripts()
        let enabledScripts = allUserScripts.filter { $0.isEnabled }
        let allowScriptsForHost = PerformanceBoostManager.shared.shouldAllowUserScripts(forHost: currentHost)
        let matchedNames: [String]
        if allowScriptsForHost && !currentURLString.isEmpty && currentURLString != "about:blank" {
            matchedNames = enabledScripts
                .filter { UserScriptStore.shared.isScriptMatching(script: $0, urlString: currentURLString) }
                .map { "\($0.name)[\($0.runAt ?? "document-idle")]" }
        } else {
            matchedNames = []
        }

        let adBlockSummary = AdBlockManager.shared.currentDebugSummary(forHost: currentHost)
        let boostEnabledForHost = PerformanceBoostManager.shared.isEnabled(forHost: currentHost)
        let boostGlobalEnabled = PerformanceBoostManager.shared.isGlobalEnabled

        stateLock.lock()
        let countersCopy = counters
        let memWarn = memoryWarningCount
        let procTerm = webProcessTerminationCount
        stateLock.unlock()

        let avgFPS = fpsSampleCount > 0 ? PerformanceSystemMetrics.round1(fpsSum / Double(fpsSampleCount)) : currentFPS

        return DebugNativeSnapshot(
            currentFPS: currentFPS,
            minFPS: minFPS,
            avgFPS: avgFPS,
            maxFrameDurationMs: maxFrameDurationMs,
            jankFramesOver33ms: jankFramesOver33ms,
            severeStallsOver100ms: severeStallsOver100ms,
            freezeStallsOver250ms: freezeStallsOver250ms,
            physFootprintMB: footprintMB,
            residentMemoryMB: residentMB,
            availableMemoryMB: availableMB,
            appCPUUsagePercent: cpuUsage,
            memoryWarningCount: memWarn,
            webProcessTerminationCount: procTerm,
            tabCount: tabs.count,
            activeTabIndex: activeIndex,
            loadedWebTabCount: loadedWebTabCount,
            isFullscreen: vc?.isFullscreen ?? false,
            eyeProtectionEnabled: EyeProtectionManager.shared.isEnabled,
            userAgentMode: UserAgentStore.shared.currentMode.rawValue,
            selectedUAName: selectedUA.name,
            customUserAgent: activeTab?.webView.customUserAgent ?? selectedUA.uaString,
            preferredContentMode: preferredMode,
            activeTabUserScriptCount: activeScriptCount,
            activeTabUserScriptChars: activeUserScriptChars,
            enabledUserScriptCount: enabledScripts.count,
            matchedUserScripts: matchedNames,
            adBlockGlobalEnabled: adBlockSummary.globalEnabled,
            adBlockEnabledForHost: adBlockSummary.hostEnabled,
            adBlockReady: adBlockSummary.isReady,
            adBlockEnabledSubscriptions: adBlockSummary.enabledSubscriptionCount,
            adBlockRuleListCount: adBlockSummary.inMemoryRuleListCount,
            adBlockCosmeticScriptCount: adBlockSummary.inMemoryCosmeticScriptCount,
            adBlockCosmeticScriptChars: adBlockSummary.inMemoryCosmeticScriptChars,
            adBlockTotalRuleCount: adBlockSummary.totalCompiledRuleCount,
            performanceBoostEnabledForHost: boostEnabledForHost,
            performanceBoostGlobalEnabled: boostGlobalEnabled,
            nativeCounters: countersCopy
        )
    }

    private func refreshPillOnly() {
        guard let overlay = overlayView else { return }
        let appFPSInt = Int(currentFPS.rounded())
        let memInt = Int(lastMemoryFootprintMB.rounded())
        let webFPS = latestWebSummary?.webFPS ?? latestWebSnapshot?.webFPS
        let pillText: String
        let statusColor: UIColor

        if isWebUnresponsive {
            pillText = "\(appFPSInt)/卡死 · \(memInt)M"
            statusColor = .systemRed
        } else if let webFPS = webFPS, webFPS > 0 {
            let webFPSInt = Int(webFPS.rounded())
            pillText = "\(appFPSInt)/\(webFPSInt) · \(memInt)M"
            let worst = min(currentFPS, webFPS)
            if worst < 30 {
                statusColor = .systemRed
            } else if worst < 50 {
                statusColor = .systemOrange
            } else {
                statusColor = .systemGreen
            }
        } else {
            pillText = "\(appFPSInt) FPS · \(memInt)M"
            if currentFPS > 0 && currentFPS < 30 {
                statusColor = .systemRed
            } else if currentFPS > 0 && currentFPS < 50 {
                statusColor = .systemOrange
            } else {
                statusColor = .systemGreen
            }
        }

        overlay.updatePill(text: pillText, statusColor: statusColor)
    }

    private func refreshUI(forcePanel: Bool = false) {
        refreshPillOnly()
        guard let overlay = overlayView, overlay.isExpanded else { return }
        if !forcePanel && overlay.isUserInteracting {
            return
        }
        let now = CACurrentMediaTime()
        if !forcePanel && (now - lastPanelUpdateTimestamp) < 0.95 {
            return
        }
        lastPanelUpdateTimestamp = now

        let device = buildDeviceSnapshot()
        let native = buildNativeSnapshot(refreshSystemMetrics: false)
        let web = latestWebSnapshot ?? lastReport?.web ?? DebugWebSnapshot.empty()
        let currentEvents = recordedEventsSnapshot()
        let pageURL = PerformanceDebugSanitizer.sanitizeURLString(browserViewController?.activeTab.url?.absoluteString)
        overlay.updatePanelContent(
            pageURL: pageURL,
            device: device,
            native: native,
            webSummary: latestWebSummary,
            webSnapshot: web,
            isWebUnresponsive: isWebUnresponsive,
            events: currentEvents
        )
    }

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
            try {
                textLen = document.body && document.body.textContent ? document.body.textContent.length : 0;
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
                jsHeapTotalMB: heapTotal,
                performanceBoostActive: !!(window.__simple_perf_boost__ && window.__simple_perf_boost__.active),
                performanceBoostBlockedTelemetry: (window.__simple_perf_boost__ && window.__simple_perf_boost__.blockedTelemetryCount) || 0,
                compatibilityPolyfillsApplied: Array.isArray(window.__simple_compat_applied__) ? window.__simple_compat_applied__.slice() : []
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

final class FloatingDebugOverlayView: UIView {
    private let posXKey = "simple_perf_debug_pill_x_v1"
    private let posYKey = "simple_perf_debug_pill_y_v1"

    private let pillContainer = UIView()
    private let statusDot = UIView()
    private let pillLabel = UILabel()
    private let pillDivider = UIView()
    private let pillCopyButton = TouchButton()

    private let panelContainer = UIView()
    private let panelBackgroundView = UIView()
    private let panelHeaderView = UIView()
    private let panelTitleLabel = UILabel()
    private let refreshButton = TouchButton()
    private let clearButton = TouchButton()
    private let closePanelButton = TouchButton()
    private let segmentControl = UISegmentedControl(items: ["概览", "网页", "网络", "日志"])
    private let contentTextView = UITextView()
    private let copyFullButton = TouchButton()

    private var hasInitializedPositions = false
    private var pillOrigin: CGPoint = .zero
    private var panelOrigin: CGPoint = .zero
    private var dragStartOrigin: CGPoint = .zero
    private var isDraggingPanel = false

    private var lastPageURL = ""
    private var lastDevice: DebugDeviceSnapshot?
    private var lastNative: DebugNativeSnapshot?
    private var lastWebSummary: DebugWebSummary?
    private var lastWebSnapshot: DebugWebSnapshot?
    private var lastWebUnresponsive = false
    private var lastEvents: [DebugEventEntry] = []

    private(set) var isExpanded = false

    var isUserInteracting: Bool {
        contentTextView.isTracking || contentTextView.isDragging || contentTextView.isDecelerating || isDraggingPanel
    }

    var onCopyTapped: ((@escaping (Bool) -> Void) -> Void)?
    var onRefreshTapped: (() -> Void)?
    var onClearTapped: (() -> Void)?
    var onExpandChanged: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        setupPill()
        setupPanel()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isOpaque = false
        setupPill()
        setupPanel()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01 else { return nil }
        if !panelContainer.isHidden {
            let panelPoint = convert(point, to: panelContainer)
            if panelContainer.bounds.contains(panelPoint) {
                return panelContainer.hitTest(panelPoint, with: event)
            }
            return nil
        }
        if !pillContainer.isHidden {
            let pillPoint = convert(point, to: pillContainer)
            if pillContainer.bounds.contains(pillPoint) {
                return pillContainer.hitTest(pillPoint, with: event)
            }
        }
        return nil
    }

    func containsInteractivePoint(_ point: CGPoint) -> Bool {
        if !panelContainer.isHidden {
            return panelContainer.frame.contains(point)
        }
        if !pillContainer.isHidden {
            return pillContainer.frame.contains(point)
        }
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }

        let pillSize = CGSize(width: 176, height: 34)
        let panelWidth = min(bounds.width - 24, 344)
        let panelHeight = min(max(bounds.height * 0.56, 300), 420)
        let panelSize = CGSize(width: panelWidth, height: panelHeight)

        if !hasInitializedPositions {
            hasInitializedPositions = true
            let defaults = UserDefaults.standard
            if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
                pillOrigin = CGPoint(
                    x: CGFloat(defaults.double(forKey: posXKey)),
                    y: CGFloat(defaults.double(forKey: posYKey))
                )
            } else {
                pillOrigin = CGPoint(
                    x: bounds.width - pillSize.width - 10,
                    y: safeAreaInsets.top + 54
                )
            }
            panelOrigin = CGPoint(
                x: (bounds.width - panelSize.width) / 2,
                y: safeAreaInsets.top + 48
            )
        }

        pillOrigin = clampedPillOrigin(pillOrigin, size: pillSize)
        panelOrigin = clampedPanelOrigin(panelOrigin, size: panelSize)
        pillContainer.frame = CGRect(origin: pillOrigin, size: pillSize)
        panelContainer.frame = CGRect(origin: panelOrigin, size: panelSize)
        pillContainer.layer.shadowPath = UIBezierPath(roundedRect: pillContainer.bounds, cornerRadius: 17).cgPath
        panelContainer.layer.shadowPath = UIBezierPath(roundedRect: panelContainer.bounds, cornerRadius: 18).cgPath
    }

    private func setupPill() {
        pillContainer.backgroundColor = UIColor(white: 0.1, alpha: 0.86)
        pillContainer.layer.cornerRadius = 17
        pillContainer.layer.cornerCurve = .continuous
        pillContainer.layer.borderWidth = 0.6
        pillContainer.layer.borderColor = UIColor(white: 1.0, alpha: 0.18).cgColor
        pillContainer.layer.shadowColor = UIColor.black.cgColor
        pillContainer.layer.shadowOpacity = 0.24
        pillContainer.layer.shadowRadius = 8
        pillContainer.layer.shadowOffset = CGSize(width: 0, height: 3)

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.backgroundColor = .systemGreen
        statusDot.layer.cornerRadius = 4
        statusDot.isUserInteractionEnabled = false

        pillLabel.translatesAutoresizingMaskIntoConstraints = false
        pillLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        pillLabel.textColor = .white
        pillLabel.text = "60 FPS · 0M"
        pillLabel.lineBreakMode = .byClipping
        pillLabel.isUserInteractionEnabled = false

        pillDivider.translatesAutoresizingMaskIntoConstraints = false
        pillDivider.backgroundColor = UIColor(white: 1.0, alpha: 0.22)
        pillDivider.isUserInteractionEnabled = false

        pillCopyButton.translatesAutoresizingMaskIntoConstraints = false
        pillCopyButton.tintColor = .white
        pillCopyButton.setImage(
            UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)),
            for: .normal
        )
        pillCopyButton.hitTestInsets = UIEdgeInsets(top: -6, left: -4, bottom: -6, right: -6)
        pillCopyButton.addTarget(self, action: #selector(handleQuickCopy), for: .touchUpInside)

        pillContainer.addSubview(statusDot)
        pillContainer.addSubview(pillLabel)
        pillContainer.addSubview(pillDivider)
        pillContainer.addSubview(pillCopyButton)

        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 10),
            statusDot.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),

            pillLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 6),
            pillLabel.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillLabel.trailingAnchor.constraint(equalTo: pillDivider.leadingAnchor, constant: -6),

            pillDivider.trailingAnchor.constraint(equalTo: pillCopyButton.leadingAnchor, constant: -2),
            pillDivider.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillDivider.widthAnchor.constraint(equalToConstant: 0.7),
            pillDivider.heightAnchor.constraint(equalToConstant: 16),

            pillCopyButton.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -4),
            pillCopyButton.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillCopyButton.widthAnchor.constraint(equalToConstant: 30),
            pillCopyButton.heightAnchor.constraint(equalToConstant: 30)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePillTap))
        pillContainer.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePillPan(_:)))
        pillContainer.addGestureRecognizer(pan)

        addSubview(pillContainer)
    }

    private func setupPanel() {
        panelContainer.isHidden = true
        panelContainer.backgroundColor = .clear
        panelContainer.layer.cornerRadius = 18
        panelContainer.layer.cornerCurve = .continuous
        panelContainer.layer.borderWidth = 0.6
        panelContainer.layer.borderColor = UIColor.separator.cgColor
        panelContainer.layer.shadowColor = UIColor.black.cgColor
        panelContainer.layer.shadowOpacity = 0.22
        panelContainer.layer.shadowRadius = 14
        panelContainer.layer.shadowOffset = CGSize(width: 0, height: 6)

        panelBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        panelBackgroundView.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.96)
        panelBackgroundView.layer.cornerRadius = 18
        panelBackgroundView.layer.cornerCurve = .continuous
        panelBackgroundView.clipsToBounds = true
        panelContainer.addSubview(panelBackgroundView)

        panelHeaderView.translatesAutoresizingMaskIntoConstraints = false
        panelHeaderView.backgroundColor = .clear
        let headerPan = UIPanGestureRecognizer(target: self, action: #selector(handlePanelPan(_:)))
        panelHeaderView.addGestureRecognizer(headerPan)

        panelTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        panelTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        panelTitleLabel.textColor = .label
        panelTitleLabel.text = "性能调试"

        configureHeaderIconButton(refreshButton, symbol: "arrow.clockwise", action: #selector(handleRefresh))
        configureHeaderIconButton(clearButton, symbol: "trash", action: #selector(handleClear))
        configureHeaderIconButton(closePanelButton, symbol: "xmark", action: #selector(handleCollapse))

        let headerButtons = UIStackView(arrangedSubviews: [refreshButton, clearButton, closePanelButton])
        headerButtons.translatesAutoresizingMaskIntoConstraints = false
        headerButtons.axis = .horizontal
        headerButtons.spacing = 6
        headerButtons.alignment = .center

        panelHeaderView.addSubview(panelTitleLabel)
        panelHeaderView.addSubview(headerButtons)

        segmentControl.translatesAutoresizingMaskIntoConstraints = false
        segmentControl.selectedSegmentIndex = 0
        segmentControl.addTarget(self, action: #selector(handleSegmentChanged), for: .valueChanged)

        contentTextView.translatesAutoresizingMaskIntoConstraints = false
        contentTextView.isEditable = false
        contentTextView.isSelectable = true
        contentTextView.backgroundColor = .secondarySystemBackground
        contentTextView.layer.cornerRadius = 12
        contentTextView.layer.cornerCurve = .continuous
        contentTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        contentTextView.textColor = .label
        contentTextView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        contentTextView.alwaysBounceVertical = true
        contentTextView.layoutManager.allowsNonContiguousLayout = true

        copyFullButton.translatesAutoresizingMaskIntoConstraints = false
        var copyConfig = UIButton.Configuration.filled()
        copyConfig.title = "一键复制调试数据"
        copyConfig.image = UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        copyConfig.imagePadding = 6
        copyConfig.cornerStyle = .capsule
        copyConfig.baseBackgroundColor = .systemBlue
        copyConfig.baseForegroundColor = .white
        copyConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 13.5, weight: .semibold)
            return outgoing
        }
        copyFullButton.configuration = copyConfig
        copyFullButton.addTarget(self, action: #selector(handleFullCopy), for: .touchUpInside)

        panelBackgroundView.addSubview(panelHeaderView)
        panelBackgroundView.addSubview(segmentControl)
        panelBackgroundView.addSubview(contentTextView)
        panelBackgroundView.addSubview(copyFullButton)

        NSLayoutConstraint.activate([
            panelBackgroundView.topAnchor.constraint(equalTo: panelContainer.topAnchor),
            panelBackgroundView.leadingAnchor.constraint(equalTo: panelContainer.leadingAnchor),
            panelBackgroundView.trailingAnchor.constraint(equalTo: panelContainer.trailingAnchor),
            panelBackgroundView.bottomAnchor.constraint(equalTo: panelContainer.bottomAnchor),

            panelHeaderView.topAnchor.constraint(equalTo: panelBackgroundView.topAnchor),
            panelHeaderView.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor),
            panelHeaderView.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor),
            panelHeaderView.heightAnchor.constraint(equalToConstant: 40),

            panelTitleLabel.leadingAnchor.constraint(equalTo: panelHeaderView.leadingAnchor, constant: 14),
            panelTitleLabel.centerYAnchor.constraint(equalTo: panelHeaderView.centerYAnchor),

            headerButtons.trailingAnchor.constraint(equalTo: panelHeaderView.trailingAnchor, constant: -8),
            headerButtons.centerYAnchor.constraint(equalTo: panelHeaderView.centerYAnchor),

            segmentControl.topAnchor.constraint(equalTo: panelHeaderView.bottomAnchor, constant: 2),
            segmentControl.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            segmentControl.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            segmentControl.heightAnchor.constraint(equalToConstant: 28),

            contentTextView.topAnchor.constraint(equalTo: segmentControl.bottomAnchor, constant: 8),
            contentTextView.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            contentTextView.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            contentTextView.bottomAnchor.constraint(equalTo: copyFullButton.topAnchor, constant: -10),

            copyFullButton.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            copyFullButton.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            copyFullButton.bottomAnchor.constraint(equalTo: panelBackgroundView.bottomAnchor, constant: -10),
            copyFullButton.heightAnchor.constraint(equalToConstant: 36)
        ])

        addSubview(panelContainer)
    }

    private func configureHeaderIconButton(_ button: TouchButton, symbol: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .secondaryLabel
        button.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)),
            for: .normal
        )
        button.addTarget(self, action: action, for: .touchUpInside)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    func updatePill(text: String, statusColor: UIColor) {
        pillLabel.text = text
        statusDot.backgroundColor = statusColor
    }

    func updatePanelContent(
        pageURL: String,
        device: DebugDeviceSnapshot,
        native: DebugNativeSnapshot,
        webSummary: DebugWebSummary?,
        webSnapshot: DebugWebSnapshot,
        isWebUnresponsive: Bool,
        events: [DebugEventEntry]
    ) {
        lastPageURL = pageURL
        lastDevice = device
        lastNative = native
        lastWebSummary = webSummary
        lastWebSnapshot = webSnapshot
        lastWebUnresponsive = isWebUnresponsive
        lastEvents = events
        renderSelectedSegment()
    }

    private func renderSelectedSegment(resetScroll: Bool = false) {
        if !resetScroll && isUserInteracting {
            return
        }
        guard let device = lastDevice, let native = lastNative, let web = lastWebSnapshot else { return }

        let text: String
        switch segmentControl.selectedSegmentIndex {
        case 0:
            text = formatOverviewText(device: device, native: native, summary: lastWebSummary, web: web)
        case 1:
            text = formatWebText(native: native, web: web)
        case 2:
            text = formatNetworkText(web: web)
        default:
            text = formatLogsText(web: web, events: lastEvents)
        }

        if contentTextView.text == text {
            return
        }
        let savedOffset = resetScroll ? .zero : contentTextView.contentOffset
        contentTextView.text = text
        if savedOffset.y > 0 {
            let maxOffsetY = max(0, contentTextView.contentSize.height - contentTextView.bounds.height)
            contentTextView.setContentOffset(CGPoint(x: 0, y: min(savedOffset.y, maxOffsetY)), animated: false)
        } else if resetScroll {
            contentTextView.setContentOffset(.zero, animated: false)
        }
    }

    private func formatOverviewText(
        device: DebugDeviceSnapshot,
        native: DebugNativeSnapshot,
        summary: DebugWebSummary?,
        web: DebugWebSnapshot
    ) -> String {
        let webFPS = summary?.webFPS ?? web.webFPS
        let webMinFPS = summary?.minWebFPS ?? web.minWebFPS
        let maxRafGap = summary?.maxRafGapMs ?? web.maxRafGapMs
        let loopLag = summary?.eventLoopMaxLagMs ?? web.eventLoopMaxLagMs
        let domNodes = summary?.domNodeCount ?? web.domNodeCount
        let mutRate = summary?.mutationRatePerSec ?? web.mutationRatePerSec
        let longTaskCount = summary?.longTaskCount ?? web.longTaskCount
        let longTaskMax = summary?.longTaskMaxMs ?? web.longTaskMaxMs

        let webStatus = lastWebUnresponsive ? "主线程无响应" : String(format: "%.1f FPS (低 %.1f)", webFPS, webMinFPS)
        let lines = [
            "页面: \(lastPageURL.isEmpty ? "主页" : lastPageURL)",
            "",
            "[设备与系统]",
            "机型: \(device.machine) | \(device.systemName) \(device.systemVersion) (\(device.osBuild))",
            "核心: \(device.activeProcessorCount)/\(device.processorCount) | 屏幕: \(Int(device.screenWidth))x\(Int(device.screenHeight))@\(Int(device.screenScale))x \(device.maxRefreshRateHz)Hz",
            "总内存: \(Int(device.physicalMemoryMB)) MB | 发热: \(device.thermalState) | 低电量: \(device.isLowPowerMode ? "开" : "关")",
            "",
            "[原生 App]",
            "FPS: \(native.currentFPS) | 最低: \(native.minFPS) | 平均: \(native.avgFPS)",
            "最大帧耗: \(native.maxFrameDurationMs) ms | 掉帧>33ms: \(native.jankFramesOver33ms) | 卡顿>100ms: \(native.severeStallsOver100ms) | 冻结>250ms: \(native.freezeStallsOver250ms)",
            "物理内存: \(native.physFootprintMB) MB | 驻留: \(native.residentMemoryMB) MB | 剩余可用: \(native.availableMemoryMB) MB",
            "App CPU: \(native.appCPUUsagePercent)% | 内存警告: \(native.memoryWarningCount) | 渲染进程终止: \(native.webProcessTerminationCount)",
            "标签页: \(native.tabCount) (已加载 \(native.loadedWebTabCount)) | 模式: \(native.userAgentMode) / \(native.preferredContentMode)",
            "",
            "[网页实时]",
            "网页帧率: \(webStatus)",
            "最大rAF间隔: \(maxRafGap) ms | 事件循环最大延迟: \(loopLag) ms",
            "LongTask: \(longTaskCount)次 (最长 \(longTaskMax) ms) | DOM节点: \(domNodes) | DOM变更: \(mutRate)/s",
            "",
            "[拦截与优化]",
            "极速优化: 当前站\(native.performanceBoostEnabledForHost ? "开" : "关") / 全局\(native.performanceBoostGlobalEnabled ? "开" : "关") | 已拦遥测: \(web.performanceBoostBlockedTelemetry)次",
            "广告过滤: 全局\(native.adBlockGlobalEnabled ? "开" : "关") / 当前站\(native.adBlockEnabledForHost ? "开" : "关") | 规则数: \(native.adBlockTotalRuleCount) | 样式脚本: \(native.adBlockCosmeticScriptChars / 1024) KB",
            "WebView脚本数: \(native.activeTabUserScriptCount) (\(native.activeTabUserScriptChars / 1024) KB) | 命中油猴: \(native.matchedUserScripts.count)个",
            "原生桥计数: \(formatCounters(native.nativeCounters))"
        ]
        return lines.joined(separator: "\n")
    }

    private func formatWebText(native: DebugNativeSnapshot, web: DebugWebSnapshot) -> String {
        var lines: [String] = []
        if let err = web.probeError, !err.isEmpty {
            lines.append("探针状态: \(err)")
            lines.append("")
        }
        lines.append(contentsOf: [
            "[页面渲染与卡顿]",
            "状态: \(web.readyState) / \(web.visibilityState) | 视口: \(web.viewportWidth)x\(web.viewportHeight) @\(web.devicePixelRatio)x",
            "网页FPS: \(web.webFPS) (最低 \(web.minWebFPS)) | 最大rAF间隔: \(web.maxRafGapMs) ms",
            "rAF掉帧: >50ms \(web.rafStallsOver50ms)次 | >100ms \(web.rafStallsOver100ms)次 | >250ms \(web.rafStallsOver250ms)次",
            "事件循环延迟: 最大 \(web.eventLoopMaxLagMs) ms | >100ms \(web.eventLoopStallsOver100ms)次",
            "LongTask API: \(web.supportsLongTaskAPI ? "支持" : "不支持") | 次数 \(web.longTaskCount) | 总计 \(web.longTaskTotalMs) ms | 最长 \(web.longTaskMaxMs) ms",
            "",
            "[DOM 与 CSS 复杂度]",
            "DOM节点: \(web.domNodeCount) | 采样最大深度: \(web.maxDomDepthSampled) | 文本字符: \(web.textCharCount)",
            "元素分布: iframe \(web.iframeCount) | canvas \(web.canvasCount) | svg \(web.svgCount) | img \(web.imgCount) | video \(web.videoCount) | script \(web.scriptTagCount)",
            "DOM变更: 当前 \(web.mutationRatePerSec)/s | 峰值 \(web.peakMutationRatePerSec)/s | 累计批次 \(web.totalMutationBatches) | 新增节点 \(web.totalAddedNodes)",
            "样式表: \(web.styleSheetCount) | 可读CSS规则: \(web.accessibleCssRuleCount) | AdBlock样式: \(web.adBlockStyleChars) 字符",
            "CSS :has(): \(web.supportsCssHas ? "支持" : "不支持") | AdBlock回退选择器: \(web.adBlockFallbackSelectorCount)",
            "高开销样式抽样(\(web.sampledElementsCount)个): backdrop-filter \(web.backdropFilterCount) | box-shadow \(web.boxShadowCount) | filter \(web.cssFilterCount) | animation \(web.animatedElementCount) | fixed/sticky \(web.fixedOrStickyCount)",
            "",
            "[运行环境]",
            "极速优化探针: \(web.performanceBoostActive ? "已激活" : "未激活") | 兼容补丁: \(web.compatibilityPolyfillsApplied.isEmpty ? "无" : web.compatibilityPolyfillsApplied.joined(separator: ", "))",
            "ServiceWorker: \(web.hasServiceWorkerController ? "活跃" : "无") | WebGL: \(web.webglRenderer)",
            "命中用户脚本: \(native.matchedUserScripts.isEmpty ? "无" : native.matchedUserScripts.joined(separator: ", "))"
        ])
        if !web.navigationTimingMs.isEmpty {
            let timingPairs = web.navigationTimingMs.keys.sorted().map { "\($0)=\(web.navigationTimingMs[$0] ?? 0)ms" }
            lines.append("")
            lines.append("[加载阶段]")
            lines.append(timingPairs.joined(separator: " | "))
        }
        return lines.joined(separator: "\n")
    }

    private func formatNetworkText(web: DebugWebSnapshot) -> String {
        var lines = [
            "[实时连接]",
            "活跃连接: fetch \(web.activeFetchCount) | xhr \(web.activeXhrCount) | SSE \(web.activeEventSourceCount) | WS \(web.activeWebSocketCount)",
            "累计请求: fetch \(web.totalFetchCount) | xhr \(web.totalXhrCount) | 资源条目 \(web.totalResourceCount) (传输 \(web.totalResourceTransferKB) KB)"
        ]

        if !web.resourceCountsByType.isEmpty {
            let breakdown = web.resourceCountsByType.keys.sorted().map { "\($0):\(web.resourceCountsByType[$0] ?? 0)" }.joined(separator: " ")
            lines.append("资源分类: \(breakdown)")
        }

        lines.append("")
        lines.append("[慢请求 Top]")
        if web.slowResources.isEmpty {
            lines.append("暂无 >300ms 慢资源记录")
        } else {
            for item in web.slowResources {
                lines.append("\(Int(item.durationMs))ms [\(item.initiatorType)] \(item.url)")
            }
        }

        lines.append("")
        lines.append("[失败或超时请求]")
        if web.recentNetworkErrors.isEmpty {
            lines.append("暂无异常网络请求")
        } else {
            for item in web.recentNetworkErrors.reversed() {
                lines.append("[\(item.timestamp)] \(item.kind) \(item.method) \(item.status) \(Int(item.durationMs))ms \(item.error) \(item.url)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private func formatLogsText(web: DebugWebSnapshot, events: [DebugEventEntry]) -> String {
        var lines: [String] = []
        lines.append("[网页错误]")
        if web.recentWebErrors.isEmpty {
            lines.append("暂无网页报错")
        } else {
            lines.append(contentsOf: web.recentWebErrors.reversed())
        }

        lines.append("")
        lines.append("[运行事件]")
        if events.isEmpty {
            lines.append("暂无事件")
        } else {
            for item in events.reversed() {
                lines.append("[\(item.timestamp)] [\(item.category)/\(item.level)] \(item.message)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func formatCounters(_ counters: [String: Int]) -> String {
        guard !counters.isEmpty else { return "无" }
        return counters.keys.sorted().map { "\($0)=\(counters[$0] ?? 0)" }.joined(separator: ", ")
    }

    private func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        pillContainer.isHidden = expanded
        panelContainer.isHidden = !expanded
        onExpandChanged?(expanded)
    }

    @objc private func handlePillTap() {
        setExpanded(true)
    }

    @objc private func handleCollapse() {
        setExpanded(false)
    }

    @objc private func handleRefresh() {
        onRefreshTapped?()
    }

    @objc private func handleClear() {
        onClearTapped?()
    }

    @objc private func handleSegmentChanged() {
        renderSelectedSegment(resetScroll: true)
    }

    @objc private func handleQuickCopy() {
        onCopyTapped? { [weak self] _ in
            guard let self = self else { return }
            self.pillCopyButton.setImage(
                UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)),
                for: .normal
            )
            self.pillCopyButton.tintColor = .systemGreen
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                self.pillCopyButton.setImage(
                    UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)),
                    for: .normal
                )
                self.pillCopyButton.tintColor = .white
            }
        }
    }

    @objc private func handleFullCopy() {
        onCopyTapped? { [weak self] _ in
            guard let self = self else { return }
            var config = self.copyFullButton.configuration
            config?.title = "已复制到剪贴板"
            config?.baseBackgroundColor = .systemGreen
            self.copyFullButton.configuration = config
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                var restored = self.copyFullButton.configuration
                restored?.title = "一键复制调试数据"
                restored?.baseBackgroundColor = .systemBlue
                self.copyFullButton.configuration = restored
            }
        }
    }

    @objc private func handlePillPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            dragStartOrigin = pillContainer.frame.origin
        case .changed:
            let next = CGPoint(x: dragStartOrigin.x + translation.x, y: dragStartOrigin.y + translation.y)
            pillOrigin = clampedPillOrigin(next, size: pillContainer.bounds.size)
            pillContainer.frame.origin = pillOrigin
        case .ended, .cancelled:
            let size = pillContainer.bounds.size
            let snapLeft = (pillContainer.center.x < bounds.midX)
            let snappedX = snapLeft ? 10 : (bounds.width - size.width - 10)
            let target = clampedPillOrigin(CGPoint(x: snappedX, y: pillContainer.frame.origin.y), size: size)
            pillOrigin = target
            UserDefaults.standard.set(Double(target.x), forKey: posXKey)
            UserDefaults.standard.set(Double(target.y), forKey: posYKey)
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.pillContainer.frame.origin = target
            }
        default:
            break
        }
    }

    @objc private func handlePanelPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            isDraggingPanel = true
            dragStartOrigin = panelContainer.frame.origin
        case .changed:
            let next = CGPoint(x: dragStartOrigin.x + translation.x, y: dragStartOrigin.y + translation.y)
            panelOrigin = clampedPanelOrigin(next, size: panelContainer.bounds.size)
            panelContainer.frame.origin = panelOrigin
        case .ended, .cancelled, .failed:
            isDraggingPanel = false
        default:
            break
        }
    }

    private func clampedPillOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
        let minX: CGFloat = 8
        let maxX = max(minX, bounds.width - size.width - 8)
        let minY = safeAreaInsets.top + 8
        let maxY = max(minY, bounds.height - safeAreaInsets.bottom - size.height - 104)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    private func clampedPanelOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
        let minX: CGFloat = 8
        let maxX = max(minX, bounds.width - size.width - 8)
        let minY = safeAreaInsets.top + 8
        let maxY = max(minY, bounds.height - safeAreaInsets.bottom - size.height - 16)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }
}
