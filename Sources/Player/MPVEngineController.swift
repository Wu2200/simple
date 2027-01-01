import Foundation
import Libmpv
import QuartzCore
import UIKit

final class MPVMetalLayer: CAMetalLayer {
    // Workaround for MoltenVK setting drawableSize to 1x1 during presentation
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync {
                    super.wantsExtendedDynamicRangeContent = newValue
                }
            }
        }
    }
}

final class MPVMetalContainerView: UIView {
    let metalLayer = MPVMetalLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.contentsScale = UIScreen.main.nativeScale
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(metalLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        metalLayer.contentsScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()
    }
}

struct MPVPlaybackSnapshot {
    let timePos: TimeInterval
    let duration: TimeInterval
    let cacheTime: TimeInterval
    let cacheDuration: TimeInterval
    let cacheSpeedBytesPerSec: Double
    let videoSize: CGSize
    let videoCodec: String?
    let hwdecCurrent: String?
    let isPaused: Bool
    let isPausedForCache: Bool
    let isCoreIdle: Bool
    let hasVideoTrack: Bool
    let hasAudioTrack: Bool
    let trackCount: Int
}

private final class MPVWakeupBridge {
    weak var owner: MPVEngineController?
}

final class MPVEngineController {
    let renderView = MPVMetalContainerView()

    var onFileLoaded: (() -> Void)?
    var onPlaybackRestart: (() -> Void)?
    var onPausedForCacheChanged: ((Bool) -> Void)?
    var onEndOfFile: ((Int32, String?) -> Void)?

    private let eventQueue = DispatchQueue(label: "simple.browser.mpv.events", qos: .userInitiated)
    private let stateLock = NSLock()
    private var mpv: OpaquePointer?
    private var wakeupBridge: MPVWakeupBridge?
    private var isDestroyed = false

    private(set) var isReady = false
    private(set) var isPausedForCache = false
    private(set) var isPausedFlag = false

    @discardableResult
    func start(
        url: URL,
        headers: [String: String],
        cacheConfig: (readaheadSeconds: Int, maxBytes: Int, maxBackBytes: Int),
        initialRate: Float,
        isFillMode: Bool,
        autoPlay: Bool
    ) -> Bool {
        shutdown()

        guard let handle = mpv_create() else {
            return false
        }

        isDestroyed = false
        isReady = false
        isPausedForCache = false
        isPausedFlag = !autoPlay

        mpv_request_log_messages(handle, "no")

        var layerPtr = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(renderView.metalLayer).toOpaque())))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerPtr)

        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "hwdec-codecs", "all")
        mpv_set_option_string(handle, "profile", "fast")
        mpv_set_option_string(handle, "video-sync", "audio")
        mpv_set_option_string(handle, "keepaspect", "yes")
        mpv_set_option_string(handle, "panscan", isFillMode ? "1.0" : "0.0")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "cache-pause", "yes")
        mpv_set_option_string(handle, "cache-pause-initial", "no")
        mpv_set_option_string(handle, "demuxer-readahead-secs", "\(cacheConfig.readaheadSeconds)")
        mpv_set_option_string(handle, "demuxer-max-bytes", "\(cacheConfig.maxBytes)")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "\(cacheConfig.maxBackBytes)")
        mpv_set_option_string(handle, "network-timeout", "15")
        mpv_set_option_string(handle, "speed", String(format: "%.3f", initialRate))
        mpv_set_option_string(handle, "pause", autoPlay ? "no" : "yes")
        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        mpv_set_option_string(handle, "subs-fallback", "yes")
        mpv_set_option_string(handle, "terminal", "no")

        let headerCfg = CustomPlayerMediaItem.buildMPVHeaderConfiguration(from: headers)
        if let ua = headerCfg.userAgent {
            mpv_set_option_string(handle, "user-agent", ua)
        }
        if let ref = headerCfg.referer {
            mpv_set_option_string(handle, "referrer", ref)
        }
        if !headerCfg.extraFields.isEmpty {
            setStringListOption(handle, name: "http-header-fields", values: headerCfg.extraFields)
        }

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            return false
        }

        stateLock.lock()
        self.mpv = handle
        let bridge = MPVWakeupBridge()
        bridge.owner = self
        self.wakeupBridge = bridge
        stateLock.unlock()

        mpv_observe_property(handle, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)

        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx = ctx else { return }
            let bridge = Unmanaged<MPVWakeupBridge>.fromOpaque(ctx).takeUnretainedValue()
            bridge.owner?.drainEvents()
        }, Unmanaged.passUnretained(bridge).toOpaque())

        command("loadfile", args: [url.absoluteString, "replace"])
        return true
    }

    func play() {
        isPausedFlag = false
        setFlag("pause", false)
    }

    func pause() {
        isPausedFlag = true
        setFlag("pause", true)
    }

    func setRate(_ rate: Float) {
        setDouble("speed", Double(rate))
    }

    func setFillMode(_ isFillMode: Bool) {
        setString("panscan", isFillMode ? "1.0" : "0.0")
    }

    func updateCacheConfig(_ cacheConfig: (readaheadSeconds: Int, maxBytes: Int, maxBackBytes: Int)) {
        setString("demuxer-readahead-secs", "\(cacheConfig.readaheadSeconds)")
        setString("demuxer-max-bytes", "\(cacheConfig.maxBytes)")
        setString("demuxer-max-back-bytes", "\(cacheConfig.maxBackBytes)")
    }

    func seek(to seconds: TimeInterval, exact: Bool) {
        let clamped = max(0, seconds)
        let mode = exact ? "absolute+exact" : "absolute+keyframes"
        command("seek", args: [String(format: "%.3f", clamped), mode])
    }

    func enterBackground() {
        setString("vid", "no")
    }

    func enterForeground() {
        setString("vid", "auto")
    }

    func snapshot() -> MPVPlaybackSnapshot {
        stateLock.lock()
        guard let handle = mpv, !isDestroyed else {
            stateLock.unlock()
            return MPVPlaybackSnapshot(
                timePos: 0, duration: 0, cacheTime: 0, cacheDuration: 0,
                cacheSpeedBytesPerSec: 0, videoSize: .zero, videoCodec: nil,
                hwdecCurrent: nil, isPaused: isPausedFlag, isPausedForCache: isPausedForCache,
                isCoreIdle: true, hasVideoTrack: true, hasAudioTrack: false, trackCount: 0
            )
        }
        let timePos = getDouble(handle, "time-pos")
        let duration = getDouble(handle, "duration")
        let cacheTime = getDouble(handle, "demuxer-cache-time")
        let cacheDuration = getDouble(handle, "demuxer-cache-duration")
        let cacheSpeed = getDouble(handle, "cache-speed")
        let dwidth = getDouble(handle, "dwidth")
        let dheight = getDouble(handle, "dheight")
        let videoCodec = getString(handle, "video-params/codec")
        let videoCodecDesc = getString(handle, "video-codec")
        let hwdecCurrent = getString(handle, "hwdec-current")
        let paused = getFlag(handle, "pause")
        let pausedCache = getFlag(handle, "paused-for-cache")
        let coreIdle = getFlag(handle, "core-idle")
        let audioCodec = getString(handle, "audio-codec-name")

        let trackCount = Int(max(0, min(getInt64(handle, "track-list/count"), 64)))
        var trackListHasVideo = false
        var trackListHasAudio = false
        if trackCount > 0 {
            for idx in 0..<trackCount {
                let type = getString(handle, "track-list/\(idx)/type")
                if type == "video" {
                    let isAlbumArt = getFlag(handle, "track-list/\(idx)/albumart")
                    if !isAlbumArt {
                        trackListHasVideo = true
                    }
                } else if type == "audio" {
                    trackListHasAudio = true
                }
            }
        }
        stateLock.unlock()

        let hasVideo = trackListHasVideo || (dwidth > 0 && dheight > 0) || !(videoCodec ?? "").isEmpty || !(videoCodecDesc ?? "").isEmpty
        let hasAudio = trackListHasAudio || !(audioCodec ?? "").isEmpty
        return MPVPlaybackSnapshot(
            timePos: timePos.isFinite && timePos >= 0 ? timePos : 0,
            duration: duration.isFinite && duration > 0 ? duration : 0,
            cacheTime: cacheTime.isFinite && cacheTime > 0 ? cacheTime : 0,
            cacheDuration: cacheDuration.isFinite && cacheDuration > 0 ? cacheDuration : 0,
            cacheSpeedBytesPerSec: cacheSpeed.isFinite && cacheSpeed > 0 ? cacheSpeed : 0,
            videoSize: (dwidth > 0 && dheight > 0) ? CGSize(width: dwidth, height: dheight) : .zero,
            videoCodec: videoCodec,
            hwdecCurrent: hwdecCurrent,
            isPaused: paused,
            isPausedForCache: pausedCache,
            isCoreIdle: coreIdle,
            hasVideoTrack: hasVideo,
            hasAudioTrack: hasAudio,
            trackCount: trackCount
        )
    }

    func shutdown() {
        stateLock.lock()
        guard let handle = mpv else {
            stateLock.unlock()
            return
        }
        isDestroyed = true
        self.mpv = nil
        let bridge = self.wakeupBridge
        self.wakeupBridge = nil
        stateLock.unlock()

        mpv_set_wakeup_callback(handle, nil, nil)
        // Drain any in-flight eventQueue work before terminating the handle
        eventQueue.sync {
            mpv_terminate_destroy(handle)
        }
        _ = bridge
        isReady = false
        isPausedForCache = false
    }

    deinit {
        shutdown()
    }

    // MARK: - Private helpers

    private func drainEvents() {
        eventQueue.async { [weak self] in
            guard let self = self else { return }
            while true {
                self.stateLock.lock()
                guard let handle = self.mpv, !self.isDestroyed else {
                    self.stateLock.unlock()
                    return
                }
                guard let event = mpv_wait_event(handle, 0) else {
                    self.stateLock.unlock()
                    return
                }
                let eventID = event.pointee.event_id
                if eventID == MPV_EVENT_NONE {
                    self.stateLock.unlock()
                    return
                }

                var propertyName: String?
                var flagValue: Bool?
                var endReason: Int32?
                var endErrorString: String?

                switch eventID {
                case MPV_EVENT_PROPERTY_CHANGE:
                    if let prop = event.pointee.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                       let namePtr = prop.name {
                        propertyName = String(cString: namePtr)
                        if prop.format == MPV_FORMAT_FLAG,
                           let flagPtr = prop.data?.assumingMemoryBound(to: Int32.self) {
                            flagValue = flagPtr.pointee != 0
                        }
                    }
                case MPV_EVENT_END_FILE:
                    if let endFile = event.pointee.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                        endReason = Int32(endFile.reason.rawValue)
                        if endFile.error < 0, let errCStr = mpv_error_string(endFile.error) {
                            endErrorString = String(cString: errCStr)
                        }
                    }
                default:
                    break
                }
                self.stateLock.unlock()

                switch eventID {
                case MPV_EVENT_FILE_LOADED:
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, !self.isDestroyed else { return }
                        self.isReady = true
                        self.onFileLoaded?()
                    }
                case MPV_EVENT_PLAYBACK_RESTART:
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, !self.isDestroyed else { return }
                        self.onPlaybackRestart?()
                    }
                case MPV_EVENT_PROPERTY_CHANGE:
                    if propertyName == "paused-for-cache", let value = flagValue {
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, !self.isDestroyed else { return }
                            self.isPausedForCache = value
                            self.onPausedForCacheChanged?(value)
                        }
                    } else if propertyName == "pause", let value = flagValue {
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, !self.isDestroyed else { return }
                            self.isPausedFlag = value
                        }
                    }
                case MPV_EVENT_END_FILE:
                    if let reason = endReason {
                        // Ignore MPV_END_FILE_REASON_STOP (2) and MPV_END_FILE_REASON_REDIRECT (4)
                        if reason == Int32(MPV_END_FILE_REASON_EOF.rawValue) || reason == Int32(MPV_END_FILE_REASON_ERROR.rawValue) {
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, !self.isDestroyed else { return }
                                self.onEndOfFile?(reason, endErrorString)
                            }
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    private func setStringListOption(_ handle: OpaquePointer, name: String, values: [String]) {
        guard !values.isEmpty else { return }
        let duped = values.map { strdup($0) }
        defer {
            for ptr in duped where ptr != nil {
                free(ptr)
            }
        }
        var nodes = duped.map { ptr -> mpv_node in
            var node = mpv_node()
            node.format = MPV_FORMAT_STRING
            node.u.string = ptr
            return node
        }
        nodes.withUnsafeMutableBufferPointer { buffer in
            var list = mpv_node_list(num: Int32(buffer.count), values: buffer.baseAddress, keys: nil)
            withUnsafeMutablePointer(to: &list) { listPtr in
                var rootNode = mpv_node()
                rootNode.format = MPV_FORMAT_NODE_ARRAY
                rootNode.u.list = listPtr
                mpv_set_option(handle, name, MPV_FORMAT_NODE, &rootNode)
            }
        }
    }

    private func command(_ command: String, args: [String]) {
        stateLock.lock()
        guard let handle = mpv, !isDestroyed else {
            stateLock.unlock()
            return
        }
        var all = [command] + args
        var cargs: [UnsafePointer<CChar>?] = all.map { UnsafePointer<CChar>(strdup($0)) }
        cargs.append(nil)
        _ = mpv_command_async(handle, 0, &cargs)
        stateLock.unlock()
        for ptr in cargs where ptr != nil {
            free(UnsafeMutablePointer(mutating: ptr))
        }
    }

    private func setFlag(_ name: String, _ flag: Bool) {
        stateLock.lock()
        guard let handle = mpv, !isDestroyed else {
            stateLock.unlock()
            return
        }
        var val: Int32 = flag ? 1 : 0
        mpv_set_property(handle, name, MPV_FORMAT_FLAG, &val)
        stateLock.unlock()
    }

    private func setDouble(_ name: String, _ value: Double) {
        stateLock.lock()
        guard let handle = mpv, !isDestroyed else {
            stateLock.unlock()
            return
        }
        var val = value
        mpv_set_property(handle, name, MPV_FORMAT_DOUBLE, &val)
        stateLock.unlock()
    }

    private func setString(_ name: String, _ value: String) {
        stateLock.lock()
        guard let handle = mpv, !isDestroyed else {
            stateLock.unlock()
            return
        }
        mpv_set_property_string(handle, name, value)
        stateLock.unlock()
    }

    private func getInt64(_ handle: OpaquePointer, _ name: String) -> Int64 {
        var val: Int64 = 0
        let status = mpv_get_property(handle, name, MPV_FORMAT_INT64, &val)
        return status >= 0 ? val : 0
    }

    private func getDouble(_ handle: OpaquePointer, _ name: String) -> Double {
        var val: Double = 0
        let status = mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &val)
        return status >= 0 ? val : 0
    }

    private func getFlag(_ handle: OpaquePointer, _ name: String) -> Bool {
        var val: Int32 = 0
        let status = mpv_get_property(handle, name, MPV_FORMAT_FLAG, &val)
        return status >= 0 && val != 0
    }

    private func getString(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let cstr = mpv_get_property_string(handle, name) else { return nil }
        let str = String(cString: cstr)
        mpv_free(cstr)
        return str
    }
}
