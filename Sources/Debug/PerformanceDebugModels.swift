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
    let activeTabIsLoading: Bool
    let activeTabWebViewIsLoading: Bool
    let activeTabEstimatedProgress: Double
    let activeTabHasCommitted: Bool
    let activeTabReloadCoverVisible: Bool
    let activeTabWebViewURL: String
    let isFullscreen: Bool
    let deviceOrientation: String
    let sceneOrientation: String
    let supportedOrientationsMask: String
    let topViewControllerName: String
    let videoPlayerFullscreen: Bool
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
    var headChildCount: Int
    var bodyChildCount: Int
    var bodyHtmlLength: Int
    var bodyChildTags: [String]
    var documentTransferBytes: Int
    var documentEncodedBytes: Int
    var documentDecodedBytes: Int
    var documentResponseStatus: Int?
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
    var totalRemovedNodes: Int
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
            headChildCount: 0,
            bodyChildCount: 0,
            bodyHtmlLength: 0,
            bodyChildTags: [],
            documentTransferBytes: 0,
            documentEncodedBytes: 0,
            documentDecodedBytes: 0,
            documentResponseStatus: nil,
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
            totalRemovedNodes: 0,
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
            jsHeapTotalMB: nil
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
        headChildCount: Int = 0,
        bodyChildCount: Int = 0,
        bodyHtmlLength: Int = 0,
        bodyChildTags: [String] = [],
        documentTransferBytes: Int = 0,
        documentEncodedBytes: Int = 0,
        documentDecodedBytes: Int = 0,
        documentResponseStatus: Int? = nil,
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
        totalRemovedNodes: Int = 0,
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
        jsHeapTotalMB: Double?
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
        self.headChildCount = headChildCount
        self.bodyChildCount = bodyChildCount
        self.bodyHtmlLength = bodyHtmlLength
        self.bodyChildTags = bodyChildTags
        self.documentTransferBytes = documentTransferBytes
        self.documentEncodedBytes = documentEncodedBytes
        self.documentDecodedBytes = documentDecodedBytes
        self.documentResponseStatus = documentResponseStatus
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
        self.totalRemovedNodes = totalRemovedNodes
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
        self.headChildCount = try c.decodeIfPresent(Int.self, forKey: .headChildCount) ?? 0
        self.bodyChildCount = try c.decodeIfPresent(Int.self, forKey: .bodyChildCount) ?? 0
        self.bodyHtmlLength = try c.decodeIfPresent(Int.self, forKey: .bodyHtmlLength) ?? 0
        self.bodyChildTags = try c.decodeIfPresent([String].self, forKey: .bodyChildTags) ?? []
        self.documentTransferBytes = try c.decodeIfPresent(Int.self, forKey: .documentTransferBytes) ?? 0
        self.documentEncodedBytes = try c.decodeIfPresent(Int.self, forKey: .documentEncodedBytes) ?? 0
        self.documentDecodedBytes = try c.decodeIfPresent(Int.self, forKey: .documentDecodedBytes) ?? 0
        self.documentResponseStatus = try c.decodeIfPresent(Int.self, forKey: .documentResponseStatus)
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
        self.totalRemovedNodes = try c.decodeIfPresent(Int.self, forKey: .totalRemovedNodes) ?? 0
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
            "网页: FPS \(webFPSLabel) | 最大rAF间隔 \(Int(web.maxRafGapMs))ms | 事件循环最大延迟 \(Int(web.eventLoopMaxLagMs))ms | DOM \(web.domNodeCount) (head \(web.headChildCount)/body \(web.bodyChildCount), \(web.bodyHtmlLength)字) | 文档 \(web.documentDecodedBytes)B | 变更 \(web.mutationRatePerSec)/s (峰值\(web.peakMutationRatePerSec)/s, 移\(web.totalRemovedNodes)) | 广告过滤 \(native.adBlockEnabledForHost ? "开" : "关") | UA模式 \(native.userAgentMode)",
            "--- JSON ---",
            formattedJSONString()
        ]
        return summaryLines.joined(separator: "\n")
    }
}
