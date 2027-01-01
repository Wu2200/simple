import AVFoundation
import AVKit
import KSPlayer
import MediaPlayer
import Network
import UIKit

private final class PlayerRenderView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }
}

private final class PlaybackConnectivityProbe: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completion: ((CustomPlayerMediaItem.PlaybackStallDiagnosis) -> Void)?
    private var isFinished = false

    init(url: URL, headers: [String: String], timeout: TimeInterval = 3.0) {
        super.init()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        self.task = session.dataTask(with: request)
    }

    func start(completion: @escaping (CustomPlayerMediaItem.PlaybackStallDiagnosis) -> Void) {
        objc_sync_enter(self)
        if isFinished {
            objc_sync_exit(self)
            return
        }
        self.completion = completion
        let taskToStart = task
        objc_sync_exit(self)
        taskToStart?.resume()
    }

    func cancel() {
        finish(with: .unknown, notify: false)
    }

    private func finish(with diagnosis: CustomPlayerMediaItem.PlaybackStallDiagnosis, notify: Bool) {
        let cb: ((CustomPlayerMediaItem.PlaybackStallDiagnosis) -> Void)?
        let sessionToClose: URLSession?
        let taskToCancel: URLSessionDataTask?

        objc_sync_enter(self)
        if isFinished {
            objc_sync_exit(self)
            return
        }
        isFinished = true
        cb = notify ? completion : nil
        completion = nil
        taskToCancel = task
        task = nil
        sessionToClose = session
        session = nil
        objc_sync_exit(self)

        taskToCancel?.cancel()
        sessionToClose?.invalidateAndCancel()
        if let cb = cb {
            DispatchQueue.main.async {
                cb(diagnosis)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        completionHandler(.cancel)
        if let http = response as? HTTPURLResponse {
            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            let diagnosis = CustomPlayerMediaItem.classifyHTTPProbeResult(
                statusCode: http.statusCode,
                contentType: contentType,
                errorCode: nil
            )
            finish(with: diagnosis, notify: true)
        } else {
            finish(with: .unknown, notify: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let nsError = error as NSError? {
            if nsError.code == NSURLErrorCancelled {
                finish(with: .unknown, notify: false)
                return
            }
            let diagnosis = CustomPlayerMediaItem.classifyHTTPProbeResult(
                statusCode: nil,
                contentType: nil,
                errorCode: nsError.code
            )
            finish(with: diagnosis, notify: true)
        } else {
            finish(with: .unknown, notify: true)
        }
    }
}

private final class VideoPlayerPassThroughView: UIView {
    var shouldPassThrough: Bool = true
    weak var targetCardView: UIView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard shouldPassThrough, let card = targetCardView else {
            return super.hitTest(point, with: event)
        }
        let pointInCard = card.convert(point, from: self)
        if card.bounds.contains(pointInCard) {
            return super.hitTest(point, with: event)
        }
        let dragBorder = card.bounds.insetBy(
            dx: -CustomPlayerWindowLayout.dragEdgeOutset,
            dy: -CustomPlayerWindowLayout.dragEdgeOutset
        )
        if dragBorder.contains(pointInCard) {
            return card
        }
        return nil
    }
}

private final class BrowserKSPlayerOptions: KSOptions {
    var videoDecodeBadge: String?

    override func videoFrameMaxCount(fps _: Float, naturalSize: CGSize, isLive: Bool) -> UInt8 {
        CustomPlayerMediaItem.ksPlayerVideoFrameMaxCount(naturalSize: naturalSize, isLive: isLive)
    }

    override func process(assetTrack: some MediaPlayerTrack) {
        super.process(assetTrack: assetTrack)
        guard assetTrack.mediaType == .video else { return }
        if !hardwareDecode {
            if assetTrack.rotation > 0 {
                videoDecodeBadge = "软解(旋转)"
            } else if [FFmpegFieldOrder.bb, .bt, .tt, .tb].contains(assetTrack.fieldOrder) {
                videoDecodeBadge = "软解(隔行)"
            } else {
                videoDecodeBadge = "软解"
            }
        } else if assetTrack.dovi != nil {
            videoDecodeBadge = "硬解(DoVi)"
        } else {
            videoDecodeBadge = "硬解"
        }
    }

    override func videoClockSync(main: KSClock, nextVideoTime: TimeInterval, fps: Double, frameCount: Int) -> (Double, ClockProcessType) {
        let (diff, action) = super.videoClockSync(main: main, nextVideoTime: nextVideoTime, fps: fps, frameCount: frameCount)
        // Avoid aggressive full-pipeline flush/seek micro-stutters on high-bitrate 4K B-frame/VFR jitter
        if action == .flush && diff > -2.5 {
            return (diff, .dropNextFrame)
        }
        if action == .seek && diff > -12.0 {
            return (diff, .dropNextFrame)
        }
        return (diff, action)
    }
}

final class CustomVideoPlayerViewController: UIViewController, UIGestureRecognizerDelegate, AVPictureInPictureControllerDelegate, MediaPlayerDelegate {
    private let backdropView = UIView()
    private let videoShadowView = UIView()
    private let videoCardView = UIView()
    private let renderView = PlayerRenderView()
    private let controlsView = CustomPlayerControlsView()
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))

    private var windowConstraints: [NSLayoutConstraint] = []
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var windowLeadingConstraint: NSLayoutConstraint?
    private var windowTopConstraint: NSLayoutConstraint?
    private var windowWidthConstraint: NSLayoutConstraint?
    private var windowHeightConstraint: NSLayoutConstraint?
    private var isFullscreen = false
    private var hasUserDraggedWindow = false
    private var currentWindowOrigin: CGPoint = .zero
    private var currentWindowSize: CGSize = CGSize(width: 260, height: 146)
    private var windowDragStartOrigin: CGPoint = .zero
    private var windowDragPan: UIPanGestureRecognizer?
    private var contentPanGesture: UIPanGestureRecognizer?
    private var currentVideoAspectRatio: CGFloat = 16.0 / 9.0

    var isPlayerFullscreen: Bool { isFullscreen }
    let ownerTabID: UUID

    private var candidates: [CustomPlayerMediaItem]
    private var currentIndex: Int
    private var currentItem: CustomPlayerMediaItem { candidates[currentIndex] }

    private let cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)?
    var onCloseSyncTime: ((TimeInterval) -> Void)?
    var onDidClose: (() -> Void)?
    var onSwitchToAudioMode: ((CustomPlayerMediaItem, [CustomPlayerMediaItem]) -> Void)? {
        didSet {
            if isViewLoaded { rebuildMenus() }
        }
    }

    private var activeEngine: CustomVideoPlayerEngine = CustomPlayerSettings.shared.videoPlayerEngine
    private var isUsingKSPlayer: Bool { activeEngine == .ksMEPlayer }
    private var hasActivePlayer: Bool { isUsingKSPlayer ? (ksPlayer != nil) : (player != nil) }
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var ksPlayer: KSMEPlayer?
    private var ksOptions: BrowserKSPlayerOptions?
    private weak var ksRenderView: UIView?
    private var ksTimeTimer: Timer?
    private var ksIsBuffering = false
    private var lastDisplayedKSBadge: String?
    private var timeObserverToken: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var loadedRangesObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var stalledObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var userRequestedPiP = false
    private var isWaitingForManualPiP = false
    private var pipStartTimeoutWorkItem: DispatchWorkItem?
    private var pipPendingStartWorkItem: DispatchWorkItem?
    private var pipStartRetryCount = 0
    private static var activeStatusStripMonitorCount = 0
    private static var savedBatteryMonitoringEnabled: Bool?
    private var pathMonitor: NWPathMonitor?
    private var clockTimer: Timer?
    private var isMonitoringStatusStrip = false
    private let speedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    private var isFillMode = false
    private var currentRate: Float = CustomPlayerSettings.shared.defaultRate
    private var savedRateBeforeLongPress: Float = 1.0
    private var isLongPressSpeedActive = false
    private var isScrubbing = false
    private var hasAppliedInitialSeek = false
    private var hasAutoSwitchedToAudio = false
    private var pendingAutoSwitchToAudio = false
    private var isTransitioningOut = false
    private var didAutoRotateForCurrentItem = false
    private var didForceAutoRotateFromPortrait = false
    private var hasKnownPresentationSize = false
    private var currentPresentationSize: CGSize = .zero
    private var wantsPlayback = false
    private var isSeekInFlight = false
    private var isMemoryPressureBufferCapped = false
    private var cappedForwardBufferDuration: TimeInterval = 12.0
    private var pendingRecoveryResumeTime: TimeInterval?
    private var lastErrorLogHint: String?
    private var lastDiagnosis: CustomPlayerMediaItem.PlaybackStallDiagnosis = .unknown
    private var lastCookieHeader: String?
    private var isNetworkSatisfied = true

    // Stall & 4K decoder-hang recovery state
    private let maxAutoRebuildCount = 2
    private var autoRebuildCount = 0
    private var lastRebuildOriginTime: TimeInterval = 0
    private var isRebuildingPlayer = false
    private var isStallRecovering = false
    private var isProbingConnectivity = false
    private var connectivityProbe: PlaybackConnectivityProbe?
    private var stallRetryCount = 0
    private var stallRecoveryWorkItem: DispatchWorkItem?
    private var playbackHealthTimer: Timer?
    private var lastHealthPlayhead: TimeInterval = -1
    private var lastHealthBufferedAhead: TimeInterval = 0
    private var lastHealthBytesTransferred: Int64 = 0
    private var stallSinceTimestamp: TimeInterval?
    private var lastPlayheadAdvanceTimestamp: TimeInterval = 0

    // Zero-snap-back seek state
    private var pendingSeekTarget: TimeInterval?
    private var seekGeneration: Int = 0
    private var seekFallbackWorkItem: DispatchWorkItem?

    private var autoHideWorkItem: DispatchWorkItem?
    private var networkSpeedTimer: Timer?
    private var lastSampledBytesTransferred: Int64 = 0
    private var lastSpeedSampleTimestamp: TimeInterval = 0
    private var smoothedBytesPerSecond: Double = 0
    private var currentDuration: TimeInterval = 0
    private var currentTime: TimeInterval = 0
    private var lastDisplayedSecond: Int = -1
    private var lastBufferedProgress: Float = 0
    private var isAppInBackground = false
    private var lastVideoShadowBounds: CGRect = .zero

    private enum PanMode {
        case none
        case seek
        case brightness
        case volume
    }

    private var activePanMode: PanMode = .none
    private var panSeekUsesFloatingBar = false
    private var panStartPoint: CGPoint = .zero
    private var panStartTime: TimeInterval = 0
    private var panTargetTime: TimeInterval = 0
    private var panStartBrightness: CGFloat = 0.5
    private var panStartVolume: Float = 0.5
    private var outputVolumeObservation: NSKeyValueObservation?
    private var lastObservedOutputVolume: Float = AVAudioSession.sharedInstance().outputVolume
    private var lastPanVolumeUpdateTimestamp: TimeInterval = 0
    private var cachedVolumeSlider: UISlider?

    private var volumeSlider: UISlider? {
        if let cached = cachedVolumeSlider, volumeView.superview === view {
            return cached
        }
        if volumeView.superview !== view {
            volumeView.alpha = 0.01
            volumeView.isUserInteractionEnabled = false
            volumeView.showsRouteButton = false
            view.addSubview(volumeView)
        }
        cachedVolumeSlider = volumeView.subviews.compactMap { $0 as? UISlider }.first
        return cachedVolumeSlider
    }

    private func attachSystemVolumeInterceptorIfNeeded() {
        guard !isTransitioningOut, !isAppInBackground else { return }
        _ = volumeSlider
        guard outputVolumeObservation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        lastObservedOutputVolume = session.outputVolume
        outputVolumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            let nextVolume = change.newValue ?? AVAudioSession.sharedInstance().outputVolume
            DispatchQueue.main.async {
                guard let self = self,
                      !self.isAppInBackground,
                      !self.isTransitioningOut else { return }
                let clamped = min(max(nextVolume.isFinite ? nextVolume : 0, 0), 1)
                guard abs(clamped - self.lastObservedOutputVolume) > 0.004 else { return }
                self.lastObservedOutputVolume = clamped
                // Avoid double-HUD while vertical pan gesture is actively updating the slider
                guard CACurrentMediaTime() - self.lastPanVolumeUpdateTimestamp > 0.25 else { return }
                let hud = CustomPlayerMediaItem.volumeHUDDescriptor(for: clamped)
                self.controlsView.showHUD(
                    iconName: hud.iconName,
                    text: hud.text,
                    progress: hud.progress,
                    autoHideAfter: 1.2
                )
            }
        }
    }

    private func detachSystemVolumeInterceptor() {
        outputVolumeObservation?.invalidate()
        outputVolumeObservation = nil
        volumeView.removeFromSuperview()
    }

    init(
        item: CustomPlayerMediaItem,
        candidates: [CustomPlayerMediaItem] = [],
        ownerTabID: UUID = UUID(),
        cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)? = nil
    ) {
        self.ownerTabID = ownerTabID
        if candidates.isEmpty {
            self.candidates = [item]
            self.currentIndex = 0
        } else {
            self.candidates = candidates
            if let idx = candidates.firstIndex(where: { $0.url == item.url }) {
                self.currentIndex = idx
            } else {
                self.candidates.insert(item, at: 0)
                self.currentIndex = 0
            }
        }
        self.cookieHeaderProvider = cookieHeaderProvider
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
        overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) { nil }

    override var prefersStatusBarHidden: Bool { isFullscreen }
    override var prefersHomeIndicatorAutoHidden: Bool { isFullscreen }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { isFullscreen ? .bottom : [] }
    override var shouldAutorotate: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        CustomPlayerOrientationManager.supportedOrientations
    }

    override func loadView() {
        let passThrough = VideoPlayerPassThroughView()
        passThrough.shouldPassThrough = true
        passThrough.targetCardView = videoShadowView
        view = passThrough
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        controlsView.overrideUserInterfaceStyle = .dark
        view.backgroundColor = .clear
        if currentItem.width > 0 && currentItem.height > 0 {
            currentVideoAspectRatio = min(max(currentItem.width / currentItem.height, 0.56), 2.1)
        }
        setupLayout()
        setupCallbacks()
        setupGestures()
        setupAudioSession()
        setupNotifications()
        setupStatusStripMonitoring()
        attachSystemVolumeInterceptorIfNeeded()

        controlsView.updateSourceListVisibility(count: candidates.count)
        controlsView.applyLayoutMode(isFullscreen: false)
        controlsView.setControlsVisible(true, animated: false)
        rebuildMenus()

        loadCurrentItem()
    }

    var currentMediaURL: URL { currentItem.url }

    func canReuse(for tabID: UUID, url: URL) -> Bool {
        guard !isTransitioningOut, playerItem?.status != .failed else { return false }
        return currentItem.url == url
    }

    func mergeCandidates(_ incoming: [CustomPlayerMediaItem]) {
        var didAdd = false
        for entry in incoming {
            if !candidates.contains(where: { $0.url == entry.url }) {
                candidates.append(entry)
                didAdd = true
            }
        }
        if didAdd && isViewLoaded {
            rebuildMenus()
        }
    }

    func revealForRepeatedOpen() {
        guard !isTransitioningOut else { return }
        view.isHidden = false
        view.superview?.bringSubviewToFront(view)
        controlsView.setControlsVisible(true, animated: true)
        controlsView.updatePlayingState(
            isPlaying: isPlaying,
            isBuffering: isBufferingNow
        )
        controlsView.showHUD(
            iconName: isPlaying ? "play.fill" : "pause.fill",
            text: isPlaying ? "已在播放当前视频" : "当前视频已暂停",
            progress: nil,
            autoHideAfter: 1.0
        )
        if isPlaying {
            scheduleAutoHide()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !isFullscreen && !isTransitioningOut {
            updateWindowCardLayout()
        }
        updateVideoShadowPath()
    }

    private func updateVideoShadowPath() {
        if isFullscreen {
            if videoShadowView.layer.shadowPath != nil {
                videoShadowView.layer.shadowPath = nil
                lastVideoShadowBounds = .zero
            }
            return
        }
        let bounds = videoShadowView.bounds
        guard bounds.width > 0, bounds.height > 0, bounds != lastVideoShadowBounds else { return }
        lastVideoShadowBounds = bounds
        videoShadowView.layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 16).cgPath
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self = self, !self.isTransitioningOut else { return }
            if !self.isFullscreen {
                self.updateWindowCardLayout(for: size)
            }
            self.view.layoutIfNeeded()
            self.updateVideoShadowPath()
        }, completion: { [weak self] _ in
            guard let self = self, !self.isTransitioningOut else { return }
            if !self.isFullscreen {
                self.updateWindowCardLayout()
                self.view.layoutIfNeeded()
                self.updateVideoShadowPath()
            }
            self.controlsView.setNeedsLayout()
            self.controlsView.layoutIfNeeded()
            self.refreshSystemChromeAppearance()
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pendingAutoSwitchToAudio {
            pendingAutoSwitchToAudio = false
            switchToAudioPlayer(animated: true)
            return
        }
        if isFullscreen {
            CustomPlayerOrientationManager.setPlayerMode(true, preferredMask: nil, in: self)
        } else {
            updateWindowCardLayout()
        }
        scheduleAutoHide()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isTransitioningOut {
            saveCurrentProgress()
            restoreOrientationOnExitIfNeeded()
        }
    }

    func playAppearAnimation() {
        view.layoutIfNeeded()
        videoShadowView.alpha = 0
        videoShadowView.transform = CGAffineTransform(translationX: 16, y: 0).scaledBy(x: 0.90, y: 0.90)
        UIView.animate(
            withDuration: 0.28,
            delay: 0,
            usingSpringWithDamping: 0.86,
            initialSpringVelocity: 0.3,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.videoShadowView.alpha = 1
            self.videoShadowView.transform = .identity
        }
    }

    func removeFromParentHierarchyForReplacement() {
        isTransitioningOut = true
        saveCurrentProgress()
        teardownPlayer()
        stopStatusStripMonitoring()
        detachSystemVolumeInterceptor()
        restoreOrientationOnExitIfNeeded()
        if parent != nil {
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
        } else {
            dismiss(animated: false)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        outputVolumeObservation?.invalidate()
        outputVolumeObservation = nil
        autoHideWorkItem?.cancel()
        seekFallbackWorkItem?.cancel()
        stallRecoveryWorkItem?.cancel()
        connectivityProbe?.cancel()
        playbackHealthTimer?.invalidate()
        pipStartTimeoutWorkItem?.cancel()
        pipPendingStartWorkItem?.cancel()
        stopStatusStripMonitoring()
        teardownPlayer()
    }

    private func setupLayout() {
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.backgroundColor = .clear
        backdropView.isUserInteractionEnabled = false
        view.addSubview(backdropView)

        videoShadowView.translatesAutoresizingMaskIntoConstraints = false
        videoShadowView.backgroundColor = .clear
        videoShadowView.layer.shadowColor = UIColor.black.cgColor
        videoShadowView.layer.shadowOpacity = 0.42
        videoShadowView.layer.shadowRadius = 18
        videoShadowView.layer.shadowOffset = CGSize(width: 0, height: 8)
        view.addSubview(videoShadowView)

        videoCardView.translatesAutoresizingMaskIntoConstraints = false
        videoCardView.backgroundColor = .black
        videoCardView.layer.cornerRadius = 16
        videoCardView.layer.cornerCurve = .continuous
        videoCardView.layer.borderWidth = 0.75
        videoCardView.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
        videoCardView.clipsToBounds = true
        videoShadowView.addSubview(videoCardView)

        renderView.translatesAutoresizingMaskIntoConstraints = false
        renderView.backgroundColor = .black
        renderView.playerLayer.videoGravity = .resizeAspect
        videoCardView.addSubview(renderView)

        controlsView.translatesAutoresizingMaskIntoConstraints = false
        videoCardView.addSubview(controlsView)

        let winLeading = videoShadowView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 120)
        let winTop = videoShadowView.topAnchor.constraint(equalTo: view.topAnchor, constant: 180)
        let winW = videoShadowView.widthAnchor.constraint(equalToConstant: 260)
        let winH = videoShadowView.heightAnchor.constraint(equalToConstant: 146)
        windowLeadingConstraint = winLeading
        windowTopConstraint = winTop
        windowWidthConstraint = winW
        windowHeightConstraint = winH

        windowConstraints = [winLeading, winTop, winW, winH]
        fullscreenConstraints = [
            videoShadowView.topAnchor.constraint(equalTo: view.topAnchor),
            videoShadowView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            videoShadowView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            videoShadowView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ]

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            videoCardView.topAnchor.constraint(equalTo: videoShadowView.topAnchor),
            videoCardView.leadingAnchor.constraint(equalTo: videoShadowView.leadingAnchor),
            videoCardView.trailingAnchor.constraint(equalTo: videoShadowView.trailingAnchor),
            videoCardView.bottomAnchor.constraint(equalTo: videoShadowView.bottomAnchor),

            renderView.topAnchor.constraint(equalTo: videoCardView.topAnchor),
            renderView.leadingAnchor.constraint(equalTo: videoCardView.leadingAnchor),
            renderView.trailingAnchor.constraint(equalTo: videoCardView.trailingAnchor),
            renderView.bottomAnchor.constraint(equalTo: videoCardView.bottomAnchor),

            controlsView.topAnchor.constraint(equalTo: videoCardView.topAnchor),
            controlsView.leadingAnchor.constraint(equalTo: videoCardView.leadingAnchor),
            controlsView.trailingAnchor.constraint(equalTo: videoCardView.trailingAnchor),
            controlsView.bottomAnchor.constraint(equalTo: videoCardView.bottomAnchor)
        ])
        NSLayoutConstraint.activate(windowConstraints)
        updateWindowCardLayout()
    }

    private func updateWindowCardLayout(for targetSize: CGSize? = nil) {
        let boundsSize = targetSize ?? view.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        let safeInsets = view.safeAreaInsets
        let size = CustomPlayerWindowLayout.cardSize(
            containerSize: boundsSize,
            safeInsets: safeInsets,
            aspectRatio: currentVideoAspectRatio
        )
        let origin: CGPoint
        if hasUserDraggedWindow {
            origin = CustomPlayerWindowLayout.clampedOrigin(
                currentWindowOrigin,
                containerSize: boundsSize,
                safeInsets: safeInsets,
                cardSize: size
            )
        } else {
            origin = CustomPlayerWindowLayout.defaultOrigin(
                containerSize: boundsSize,
                safeInsets: safeInsets,
                cardSize: size
            )
        }

        currentWindowSize = size
        currentWindowOrigin = origin
        windowWidthConstraint?.constant = size.width
        windowHeightConstraint?.constant = size.height
        windowLeadingConstraint?.constant = origin.x
        windowTopConstraint?.constant = origin.y
    }

    private func setFullscreen(_ fullscreen: Bool, animated: Bool = true) {
        guard isFullscreen != fullscreen else { return }
        isFullscreen = fullscreen

        if let passView = view as? VideoPlayerPassThroughView {
            passView.shouldPassThrough = !fullscreen
        }
        backdropView.isUserInteractionEnabled = fullscreen

        if fullscreen {
            NSLayoutConstraint.deactivate(windowConstraints)
            NSLayoutConstraint.activate(fullscreenConstraints)
            let isLandscape = currentItem.isLandscapePreferred || (!currentItem.isAudioOnly && hasKnownPresentationSize && currentVideoAspectRatio >= 1.0)
            let alreadyLandscape = CustomPlayerOrientationManager.isSceneLandscape(for: self)
            let shouldAutoRotate = CustomPlayerOrientationManager.resolveShouldAutoRotateToLandscape(
                settingEnabled: CustomPlayerSettings.shared.autoRotateLandscape,
                isLandscapeMedia: isLandscape,
                didAutoRotateForItem: didAutoRotateForCurrentItem,
                isAlreadyLandscape: alreadyLandscape
            )
            let preferredMask: UIInterfaceOrientationMask? = shouldAutoRotate ? .landscapeRight : nil
            if shouldAutoRotate {
                didAutoRotateForCurrentItem = true
                didForceAutoRotateFromPortrait = true
            }
            CustomPlayerOrientationManager.setPlayerMode(true, preferredMask: preferredMask, in: self)
        } else {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            updateWindowCardLayout()
            NSLayoutConstraint.activate(windowConstraints)
            restoreOrientationOnExitIfNeeded()
        }

        let apply = {
            self.videoCardView.layer.cornerRadius = fullscreen ? 0 : 16
            self.videoCardView.layer.borderWidth = fullscreen ? 0 : 0.75
            self.videoShadowView.layer.shadowOpacity = fullscreen ? 0 : 0.42
            self.backdropView.backgroundColor = fullscreen ? .black : .clear
            self.controlsView.hideFloatingSeek(after: 0, animated: false)
            self.controlsView.applyLayoutMode(isFullscreen: fullscreen, forceVisible: fullscreen)
            self.view.layoutIfNeeded()
            self.updateVideoShadowPath()
        }

        let finish: (Bool) -> Void = { [weak self] _ in
            guard let self = self, !self.isTransitioningOut else { return }
            if fullscreen && self.isFullscreen {
                // Re-notify UIKit after transition settles so physical rotation is never stuck on first entry.
                CustomPlayerOrientationManager.notifyOrientationUpdate(in: self)
            }
        }

        if animated {
            UIView.animate(withDuration: 0.30, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.25, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply, completion: finish)
        } else {
            apply()
            finish(true)
        }

        refreshSystemChromeAppearance()
        scheduleAutoHide()
    }

    private func exitOrientationRestoreMask() -> UIInterfaceOrientationMask? {
        let shouldRestore = CustomPlayerOrientationManager.resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: didForceAutoRotateFromPortrait,
            deviceIsLandscape: UIDevice.current.orientation.isLandscape
        )
        return shouldRestore ? .portrait : nil
    }

    private func restoreOrientationOnExitIfNeeded() {
        let restoreMask = exitOrientationRestoreMask()
        didForceAutoRotateFromPortrait = false
        CustomPlayerOrientationManager.setPlayerMode(false, preferredMask: restoreMask, in: self)
    }

    private func refreshSystemChromeAppearance() {
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        parent?.setNeedsStatusBarAppearanceUpdate()
        parent?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            parent?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
    }

    private func setupCallbacks() {
        controlsView.onClose = { [weak self] in
            guard let self = self else { return }
            if self.isFullscreen {
                // Fullscreen back button shrinks back to the floating small window instead of closing video
                self.setFullscreen(false, animated: true)
            } else {
                self.closePlayer()
            }
        }
        controlsView.onCloseWindow = { [weak self] in
            self?.closePlayer()
        }
        controlsView.onControlsVisibilityChanged = { [weak self] visible in
            guard let self = self else { return }
            if visible {
                self.syncVisiblePlaybackTimeUI(force: true)
            }
            self.updateNetworkSpeedSamplingState()
        }
        controlsView.onTogglePlay = { [weak self] in
            self?.togglePlayPause()
        }
        controlsView.onTogglePiP = { [weak self] in
            self?.togglePiP()
        }
        controlsView.onToggleFullscreen = { [weak self] in
            guard let self = self else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
            self.setFullscreen(!self.isFullscreen, animated: true)
        }
        controlsView.onRetry = { [weak self] in
            self?.loadCurrentItem()
        }

        controlsView.slider.onScrubBegan = { [weak self] in
            guard let self = self else { return }
            self.isScrubbing = true
            self.cancelAutoHide()
        }
        controlsView.slider.onScrubChanged = { [weak self] value in
            guard let self = self, self.currentDuration > 0 else { return }
            let target = TimeInterval(value) * self.currentDuration
            let delta = target - self.currentTime
            let sign = delta >= 0 ? "+" : ""
            self.controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(target)
            self.controlsView.slider.previewText = "\(CustomPlayerMediaItem.formatTime(target))  (\(sign)\(Int(delta.rounded()))s)"
        }
        controlsView.slider.onScrubEnded = { [weak self] value in
            guard let self = self else { return }
            self.isScrubbing = false
            if self.currentDuration > 0 {
                let target = TimeInterval(value) * self.currentDuration
                self.seek(to: target)
            }
            self.scheduleAutoHide()
        }
    }

    private func setupGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        singleTap.require(toFail: doubleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        contentPanGesture = pan

        let dragPan = UIPanGestureRecognizer(target: self, action: #selector(handleWindowDragPan(_:)))
        dragPan.maximumNumberOfTouches = 1
        dragPan.delegate = self
        windowDragPan = dragPan

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.delegate = self

        videoShadowView.addGestureRecognizer(dragPan)
        videoCardView.addGestureRecognizer(singleTap)
        videoCardView.addGestureRecognizer(doubleTap)
        videoCardView.addGestureRecognizer(pan)
        videoCardView.addGestureRecognizer(longPress)
    }

    private func setupAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {}
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingsUpdated),
            name: CustomPlayerSettings.didUpdateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePlaybackDidEnd),
            name: .AVPlayerItemDidPlayToEndTime,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBatteryStatusChanged),
            name: UIDevice.batteryLevelDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBatteryStatusChanged),
            name: UIDevice.batteryStateDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesWereReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    private func setupStatusStripMonitoring() {
        if !isMonitoringStatusStrip {
            isMonitoringStatusStrip = true
            if Self.activeStatusStripMonitorCount == 0 {
                Self.savedBatteryMonitoringEnabled = UIDevice.current.isBatteryMonitoringEnabled
            }
            Self.activeStatusStripMonitorCount += 1
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateClockDisplay()
        updateBatteryDisplay()

        clockTimer?.invalidate()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            guard let self = self, !self.isTransitioningOut else { return }
            self.updateClockDisplay()
            self.updateBatteryDisplay()
        }
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer

        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let symbol: String
            if !satisfied {
                symbol = "wifi.slash"
            } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                symbol = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                symbol = "antenna.radiowaves.left.and.right"
            } else {
                symbol = "network"
            }
            DispatchQueue.main.async {
                self?.isNetworkSatisfied = satisfied
                self?.controlsView.updateNetworkConnectionIcon(symbolName: symbol)
            }
        }
        monitor.start(queue: DispatchQueue(label: "SimpleBrowser.PlayerNetworkMonitor"))
        pathMonitor = monitor
    }

    private func stopStatusStripMonitoring() {
        clockTimer?.invalidate()
        clockTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        guard isMonitoringStatusStrip else { return }
        isMonitoringStatusStrip = false
        let release = {
            Self.activeStatusStripMonitorCount = max(0, Self.activeStatusStripMonitorCount - 1)
            if Self.activeStatusStripMonitorCount == 0 {
                UIDevice.current.isBatteryMonitoringEnabled = Self.savedBatteryMonitoringEnabled ?? false
                Self.savedBatteryMonitoringEnabled = nil
            }
        }
        if Thread.isMainThread {
            release()
        } else {
            DispatchQueue.main.async(execute: release)
        }
    }

    private func updateClockDisplay() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        controlsView.updateClockText(formatter.string(from: Date()))
    }

    @objc private func handleBatteryStatusChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isTransitioningOut else { return }
            self.updateBatteryDisplay()
        }
    }

    private func updateBatteryDisplay() {
        let level = UIDevice.current.batteryLevel
        let state = UIDevice.current.batteryState
        let isCharging = (state == .charging || state == .full)
        guard level >= 0 else {
            controlsView.updateBatteryStatus(percentText: "", symbolName: isCharging ? "battery.100.bolt" : "battery.100")
            return
        }
        let pct = Int((level * 100).rounded())
        let symbol: String
        if isCharging {
            symbol = "battery.100.bolt"
        } else if pct >= 88 {
            symbol = "battery.100"
        } else if pct >= 63 {
            symbol = "battery.75"
        } else if pct >= 38 {
            symbol = "battery.50"
        } else if pct >= 15 {
            symbol = "battery.25"
        } else {
            symbol = "battery.0"
        }
        controlsView.updateBatteryStatus(percentText: "\(pct)%", symbolName: symbol)
    }

    @objc private func handleAppWillResignActive() {
        saveCurrentProgress()
        if !userRequestedPiP {
            destroyPiPController()
        }
    }

    @objc private func handleAppDidEnterBackground() {
        isAppInBackground = true
        stopPlaybackHealthTimer()
        detachSystemVolumeInterceptor()
        updateNetworkSpeedSamplingState()
        if !userRequestedPiP {
            destroyPiPController()
        }
    }

    @objc private func handleAppDidBecomeActive() {
        isAppInBackground = false
        attachSystemVolumeInterceptorIfNeeded()
        if isMonitoringStatusStrip {
            UIDevice.current.isBatteryMonitoringEnabled = true
            updateClockDisplay()
            updateBatteryDisplay()
        }
        updateNetworkSpeedSamplingState()
        if !isTransitioningOut, wantsPlayback {
            startPlaybackHealthTimer()
        }
    }

    @objc private func handleMemoryWarning() {
        guard !isTransitioningOut, hasActivePlayer else { return }
        let effectiveCap = CustomPlayerMediaItem.memoryPressureBufferCap(
            configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
            presentationSize: currentPresentationSize
        )
        isMemoryPressureBufferCapped = true
        cappedForwardBufferDuration = effectiveCap
        playerItem?.preferredForwardBufferDuration = effectiveCap
        if let ksOptions = ksOptions {
            let bufferCfg = CustomPlayerMediaItem.ksPlayerBufferDurations(
                configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
                memoryPressureCapped: true,
                cappedSeconds: effectiveCap
            )
            ksOptions.preferredForwardBufferDuration = bufferCfg.preferredForward
            ksOptions.maxBufferDuration = bufferCfg.maxBuffer
        }
    }

    @objc private func handleMediaServicesWereReset() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isTransitioningOut, self.hasActivePlayer else { return }
            self.lastDiagnosis = .mediaServicesReset
            self.setupAudioSession()
            let resumeAt = self.pendingSeekTarget ?? self.currentTime
            let shouldPlay = self.wantsPlayback
            self.rebuildPlayerPreservingPosition(at: resumeAt, autoPlay: shouldPlay, hudText: "媒体服务已重置，正在恢复播放…")
        }
    }

    @objc private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isTransitioningOut else { return }
            switch type {
            case .began:
                break
            case .ended:
                let optVal = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: optVal)
                if options.contains(.shouldResume), self.wantsPlayback, self.hasActivePlayer {
                    self.setupAudioSession()
                    self.resumeActiveEnginePlayback()
                    self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime)
                }
            @unknown default:
                break
            }
        }
    }

    private func effectiveForwardBufferDuration() -> TimeInterval {
        let configured = CustomPlayerSettings.shared.forwardBufferDuration
        if isMemoryPressureBufferCapped {
            return min(configured, cappedForwardBufferDuration)
        }
        return configured
    }

    @objc private func handleSettingsUpdated() {
        playerItem?.preferredForwardBufferDuration = effectiveForwardBufferDuration()
        applyKSPlayerBufferOptions()
        let persistedRate = CustomPlayerSettings.shared.defaultRate
        if abs(currentRate - persistedRate) > 0.001 {
            currentRate = persistedRate
            if isPlaying && !isLongPressSpeedActive {
                applyActiveEngineRate(persistedRate)
            }
        }
        rebuildMenus()
    }

    @objc private func handlePlaybackDidEnd(_ notification: Notification) {
        guard let ended = notification.object as? AVPlayerItem, ended === playerItem else { return }
        wantsPlayback = false
        cancelStallRecovery()
        stopPlaybackHealthTimer()
        isSeekInFlight = false
        pendingSeekTarget = nil
        seekFallbackWorkItem?.cancel()
        seekFallbackWorkItem = nil
        CustomPlayerProgressStore.shared.saveProgress(0, duration: currentDuration, for: currentItem.url)
        controlsView.updatePlayingState(isPlaying: false, isBuffering: false)
        controlsView.setControlsVisible(true, animated: true)
        cancelAutoHide()
    }

    // MARK: - Playback Loading

    private func teardownPlayer() {
        cancelStallRecovery()
        stopPlaybackHealthTimer()
        wantsPlayback = false
        isSeekInFlight = false
        isStallRecovering = false
        isProbingConnectivity = false
        connectivityProbe?.cancel()
        connectivityProbe = nil
        stallRetryCount = 0
        stallSinceTimestamp = nil
        lastPlayheadAdvanceTimestamp = 0
        lastHealthPlayhead = -1
        lastHealthBufferedAhead = 0
        lastHealthBytesTransferred = 0

        networkSpeedTimer?.invalidate()
        networkSpeedTimer = nil
        lastSampledBytesTransferred = 0
        lastSpeedSampleTimestamp = 0
        smoothedBytesPerSecond = 0
        lastDisplayedSecond = -1
        lastBufferedProgress = 0

        seekFallbackWorkItem?.cancel()
        seekFallbackWorkItem = nil
        pendingSeekTarget = nil
        seekGeneration += 1

        if let observer = stalledObserver {
            NotificationCenter.default.removeObserver(observer)
            stalledObserver = nil
        }
        if let observer = failedToEndObserver {
            NotificationCenter.default.removeObserver(observer)
            failedToEndObserver = nil
        }
        if let observer = errorLogObserver {
            NotificationCenter.default.removeObserver(observer)
            errorLogObserver = nil
        }

        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
        statusObservation?.invalidate()
        statusObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        likelyToKeepUpObservation?.invalidate()
        likelyToKeepUpObservation = nil
        loadedRangesObservation?.invalidate()
        loadedRangesObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
        destroyPiPController()
        ksTimeTimer?.invalidate()
        ksTimeTimer = nil
        ksIsBuffering = false
        lastDisplayedKSBadge = nil
        if let ks = ksPlayer {
            ks.delegate = nil
            ks.shutdown()
        }
        ksPlayer = nil
        ksOptions = nil
        ksRenderView?.removeFromSuperview()
        ksRenderView = nil
        renderView.isHidden = false

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        renderView.player = nil
        player = nil
        playerItem = nil
    }

    private func loadCurrentItem() {
        teardownPlayer()
        hasAppliedInitialSeek = false
        hasAutoSwitchedToAudio = false
        pendingAutoSwitchToAudio = false
        didAutoRotateForCurrentItem = false
        didForceAutoRotateFromPortrait = false
        hasKnownPresentationSize = false
        currentPresentationSize = .zero
        isMemoryPressureBufferCapped = false
        pendingRecoveryResumeTime = nil
        autoRebuildCount = 0
        lastRebuildOriginTime = 0
        isRebuildingPlayer = false
        lastErrorLogHint = nil
        lastDiagnosis = .unknown
        lastCookieHeader = nil
        currentDuration = currentItem.duration
        currentTime = 0
        currentRate = CustomPlayerSettings.shared.defaultRate

        controlsView.titleLabel.text = currentItem.title
        controlsView.subtitleLabel.text = currentItem.metadataSubtitle
        controlsView.updateSourceListVisibility(count: candidates.count)
        controlsView.hideError()
        rebuildMenus()
        controlsView.loadingIndicator.startAnimating()
        controlsView.updatePlayingState(isPlaying: false, isBuffering: true)
        controlsView.slider.value = 0
        controlsView.slider.bufferedValue = 0
        controlsView.currentTimeLabel.text = "00:00"
        controlsView.durationLabel.text = currentItem.isLive ? "直播" : CustomPlayerMediaItem.formatTime(currentItem.duration)
        controlsView.updateNetworkSpeed(bytesPerSecond: 0, isHidden: currentItem.isLocalPlaybackURL)
        controlsView.updateResolution("")

        let itemToLoad = currentItem
        activeEngine = CustomPlayerSettings.shared.videoPlayerEngine
        let startPlayback: (String?) -> Void = { [weak self] cookieHeader in
            guard let self = self, !self.isTransitioningOut, self.currentItem.url == itemToLoad.url else { return }
            self.startActiveEngine(for: itemToLoad, cookieHeader: cookieHeader, autoPlay: true)
        }

        if let provider = cookieHeaderProvider, !itemToLoad.isLocalPlaybackURL {
            provider(itemToLoad.url) { cookieHeader in
                DispatchQueue.main.async {
                    startPlayback(cookieHeader)
                }
            }
        } else {
            startPlayback(nil)
        }
    }

    private func rebuildPlayerPreservingPosition(at targetTime: TimeInterval, autoPlay: Bool, hudText: String) {
        guard !isTransitioningOut, !isRebuildingPlayer else { return }
        isRebuildingPlayer = true
        let clamped = currentDuration > 0 ? min(max(targetTime, 0), max(0, currentDuration - 0.5)) : max(targetTime, 0)
        let itemToLoad = currentItem
        lastRebuildOriginTime = clamped

        // Shrink forward buffer slightly on rebuild of high-res media to avoid repeating memory/decoder stalls
        if currentPresentationSize.width > 0 && currentPresentationSize.height > 0 {
            let cap = CustomPlayerMediaItem.memoryPressureBufferCap(
                configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
                presentationSize: currentPresentationSize
            )
            isMemoryPressureBufferCapped = true
            cappedForwardBufferDuration = cap
        }

        teardownPlayer()
        hasAppliedInitialSeek = false
        pendingRecoveryResumeTime = clamped
        currentTime = clamped
        controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(clamped)
        if currentDuration > 0 {
            controlsView.slider.value = Float(clamped / currentDuration)
        }
        controlsView.hideError()
        controlsView.loadingIndicator.startAnimating()
        controlsView.updatePlayingState(isPlaying: false, isBuffering: autoPlay)
        controlsView.showHUD(iconName: "arrow.clockwise", text: hudText, progress: nil, autoHideAfter: 1.6)

        let finishRebuild: (String?) -> Void = { [weak self] cookieHeader in
            guard let self = self, !self.isTransitioningOut, self.currentItem.url == itemToLoad.url else {
                self?.isRebuildingPlayer = false
                return
            }
            self.isRebuildingPlayer = false
            self.startActiveEngine(for: itemToLoad, cookieHeader: cookieHeader, autoPlay: autoPlay)
        }

        if let provider = cookieHeaderProvider, !itemToLoad.isLocalPlaybackURL {
            provider(itemToLoad.url) { cookieHeader in
                DispatchQueue.main.async {
                    finishRebuild(cookieHeader)
                }
            }
        } else {
            finishRebuild(nil)
        }
    }

    private func startActiveEngine(for item: CustomPlayerMediaItem, cookieHeader: String?, autoPlay: Bool = true) {
        if isUsingKSPlayer {
            startKSMEPlayer(for: item, cookieHeader: cookieHeader, autoPlay: autoPlay)
        } else {
            startAVPlayer(for: item, cookieHeader: cookieHeader, autoPlay: autoPlay)
        }
    }

    private func applyActiveEngineRate(_ rate: Float) {
        if isUsingKSPlayer {
            ksPlayer?.playbackRate = rate
        } else {
            player?.rate = rate
        }
    }

    private func resumeActiveEnginePlayback() {
        if isUsingKSPlayer {
            guard let ks = ksPlayer else { return }
            ks.playbackRate = currentRate
            ks.play()
        } else {
            player?.playImmediately(atRate: currentRate)
        }
    }

    private func applyKSPlayerBufferOptions() {
        guard let ksOptions = ksOptions else { return }
        let bufferCfg = CustomPlayerMediaItem.ksPlayerBufferDurations(
            configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
            memoryPressureCapped: isMemoryPressureBufferCapped,
            cappedSeconds: cappedForwardBufferDuration
        )
        ksOptions.preferredForwardBufferDuration = bufferCfg.preferredForward
        ksOptions.maxBufferDuration = bufferCfg.maxBuffer
    }

    private func startKSMEPlayer(for item: CustomPlayerMediaItem, cookieHeader: String?, autoPlay: Bool = true) {
        lastCookieHeader = cookieHeader
        let headers = item.isLocalPlaybackURL ? [:] : item.buildRequestHeaders(cookieHeader: cookieHeader)

        KSOptions.isPipPopViewController = false
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = false
        KSOptions.isAutoPlay = autoPlay

        let options = BrowserKSPlayerOptions()
        options.registerRemoteControll = false
        options.canStartPictureInPictureAutomaticallyFromInline = false
        options.hardwareDecode = true
        options.videoAdaptable = false
        options.isSecondOpen = true
        options.isSeekedAutoPlay = false
        options.isLoopPlay = false
        options.formatContextOptions["rw_timeout"] = 15_000_000
        options.startPlayRate = currentRate

        let bufferCfg = CustomPlayerMediaItem.ksPlayerBufferDurations(
            configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
            memoryPressureCapped: isMemoryPressureBufferCapped,
            cappedSeconds: cappedForwardBufferDuration
        )
        options.preferredForwardBufferDuration = bufferCfg.preferredForward
        options.maxBufferDuration = bufferCfg.maxBuffer

        let headerCfg = CustomPlayerMediaItem.buildKSPlayerHeaderConfiguration(from: headers)
        if let ua = headerCfg.userAgent {
            options.userAgent = ua
        }
        if !headerCfg.extraHeaders.isEmpty {
            options.appendHeader(headerCfg.extraHeaders)
        }

        let mp = KSMEPlayer(url: item.url, options: options)
        mp.delegate = self
        mp.playbackRate = currentRate
        mp.contentMode = isFillMode ? .scaleAspectFill : .scaleAspectFit

        if let ksView = mp.view {
            ksView.translatesAutoresizingMaskIntoConstraints = false
            ksView.backgroundColor = .black
            ksView.contentMode = isFillMode ? .scaleAspectFill : .scaleAspectFit
            videoCardView.insertSubview(ksView, belowSubview: controlsView)
            NSLayoutConstraint.activate([
                ksView.topAnchor.constraint(equalTo: videoCardView.topAnchor),
                ksView.leadingAnchor.constraint(equalTo: videoCardView.leadingAnchor),
                ksView.trailingAnchor.constraint(equalTo: videoCardView.trailingAnchor),
                ksView.bottomAnchor.constraint(equalTo: videoCardView.bottomAnchor)
            ])
            ksRenderView = ksView
        }
        renderView.isHidden = true

        self.ksOptions = options
        self.ksPlayer = mp
        self.ksIsBuffering = true
        self.wantsPlayback = autoPlay

        setupPiP()
        startKSTimeTimer()
        resetNetworkSpeedCounters()
        updateNetworkSpeedSamplingState()
        mp.prepareToPlay()
        if autoPlay {
            startPlaybackHealthTimer()
            scheduleStallRecoveryIfNeeded(targetTime: pendingRecoveryResumeTime ?? currentTime, delay: 8.0)
        }
    }

    private func startKSTimeTimer() {
        ksTimeTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.handleKSTimeTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        ksTimeTimer = timer
    }

    private func handleKSTimeTick() {
        guard let mp = ksPlayer else { return }
        if !isScrubbing {
            let sec = mp.currentPlaybackTime
            if sec.isFinite && sec >= 0 {
                if let pending = pendingSeekTarget {
                    if abs(sec - pending) <= CustomPlayerMediaItem.seekLandingTolerance {
                        isSeekInFlight = false
                        pendingSeekTarget = nil
                        seekFallbackWorkItem?.cancel()
                        seekFallbackWorkItem = nil
                    }
                } else {
                    if lastHealthPlayhead < 0 || abs(sec - lastHealthPlayhead) >= 0.25 {
                        lastHealthPlayhead = sec
                        lastPlayheadAdvanceTimestamp = CACurrentMediaTime()
                        stallSinceTimestamp = nil
                        if autoRebuildCount > 0 && abs(sec - lastRebuildOriginTime) >= 3.0 {
                            autoRebuildCount = 0
                            lastDiagnosis = .unknown
                            lastErrorLogHint = nil
                        } else if autoRebuildCount == 0 && stallRetryCount == 0 {
                            lastDiagnosis = .unknown
                            lastErrorLogHint = nil
                        }
                    }
                    currentTime = sec
                    syncVisiblePlaybackTimeUI()
                }
            }
        }

        let dur = mp.duration
        if dur.isFinite && dur > 0 && abs(dur - currentDuration) > 0.5 {
            currentDuration = dur
            controlsView.durationLabel.text = CustomPlayerMediaItem.formatTime(dur)
        }

        updateBufferedProgressUI(for: pendingSeekTarget ?? currentTime)
        if mp.isReadyToPlay {
            updateVideoMetadataFromKSPlayer(mp)
        }
    }

    private func updateVideoMetadataFromKSPlayer(_ mp: KSMEPlayer) {
        let size = mp.naturalSize
        guard size.width > 0 && size.height > 0 else { return }
        let decodeBadge = ksOptions?.videoDecodeBadge
        let sizeUnchanged = abs(size.width - currentPresentationSize.width) < 1
            && abs(size.height - currentPresentationSize.height) < 1
            && hasKnownPresentationSize
        if sizeUnchanged && decodeBadge == lastDisplayedKSBadge {
            return
        }
        hasKnownPresentationSize = true
        currentPresentationSize = size
        lastDisplayedKSBadge = decodeBadge
        if isMemoryPressureBufferCapped {
            let cap = CustomPlayerMediaItem.memoryPressureBufferCap(
                configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
                presentationSize: size
            )
            cappedForwardBufferDuration = cap
            applyKSPlayerBufferOptions()
        }
        let ratio = min(max(size.width / size.height, 0.56), 2.1)
        if abs(ratio - currentVideoAspectRatio) > 0.08 {
            currentVideoAspectRatio = ratio
            if !isFullscreen && !isTransitioningOut {
                updateWindowCardLayout()
                UIView.animate(withDuration: 0.25) {
                    self.view.layoutIfNeeded()
                }
            }
        }
        let resText = CustomPlayerMediaItem.formatResolution(size: size)
        controlsView.updateResolution(resText)
        let host = (currentItem.pageURL?.host ?? currentItem.url.host ?? "").replacingOccurrences(of: "www.", with: "")
        var parts: [String] = [currentItem.formatBadgeText]
        if !resText.isEmpty {
            parts.append(resText)
        }
        if let badge = decodeBadge, !badge.isEmpty {
            parts.append("FFmpeg \(badge)")
        } else {
            parts.append("FFmpeg")
        }
        if !host.isEmpty {
            parts.append(host)
        }
        controlsView.subtitleLabel.text = parts.joined(separator: " · ")
    }

    private func startAVPlayer(for item: CustomPlayerMediaItem, cookieHeader: String?, autoPlay: Bool = true) {
        renderView.isHidden = false
        self.lastCookieHeader = cookieHeader
        let headers = item.buildRequestHeaders(cookieHeader: cookieHeader)

        let asset: AVURLAsset
        if item.isLocalPlaybackURL || headers.isEmpty {
            asset = AVURLAsset(url: item.url)
        } else {
            asset = AVURLAsset(url: item.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        let avItem = AVPlayerItem(asset: asset)
        avItem.preferredForwardBufferDuration = effectiveForwardBufferDuration()
        // Keep resolution/bitrate uncapped for highest available quality; avoid paused live-stream churn
        avItem.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        let avPlayer = AVPlayer(playerItem: avItem)
        avPlayer.automaticallyWaitsToMinimizeStalling = true

        self.playerItem = avItem
        self.player = avPlayer
        self.wantsPlayback = autoPlay
        renderView.player = avPlayer

        setupPiP()
        bindObservers(player: avPlayer, item: avItem)
        resetNetworkSpeedCounters()
        updateNetworkSpeedSamplingState()
        if autoPlay {
            startPlaybackHealthTimer()
            avPlayer.playImmediately(atRate: currentRate)
            scheduleStallRecoveryIfNeeded(targetTime: pendingRecoveryResumeTime ?? currentTime, delay: 6.0)
        }
    }

    private func resetNetworkSpeedCounters() {
        lastSampledBytesTransferred = 0
        lastSpeedSampleTimestamp = CACurrentMediaTime()
        smoothedBytesPerSecond = 0
        guard !currentItem.isLocalPlaybackURL else {
            controlsView.updateNetworkSpeed(bytesPerSecond: 0, isHidden: true)
            return
        }
        controlsView.updateNetworkSpeed(bytesPerSecond: 0, isHidden: false)
    }

    private func updateNetworkSpeedSamplingState() {
        let isBuffering = isBufferingNow
        let shouldRun = hasActivePlayer
            && !isTransitioningOut
            && !isAppInBackground
            && !currentItem.isLocalPlaybackURL
            && controlsView.areControlsVisible
            && (isPlaying || isBuffering)

        if shouldRun {
            if networkSpeedTimer == nil {
                lastSpeedSampleTimestamp = CACurrentMediaTime()
                lastSampledBytesTransferred = currentAccessLogTotalBytes()
                let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
                    self?.sampleNetworkSpeed()
                }
                RunLoop.main.add(timer, forMode: .common)
                networkSpeedTimer = timer
            }
        } else {
            networkSpeedTimer?.invalidate()
            networkSpeedTimer = nil
        }
    }

    private func currentAccessLogTotalBytes() -> Int64 {
        if isUsingKSPlayer {
            return max(0, ksPlayer?.dynamicInfo?.bytesRead ?? 0)
        }
        guard let events = playerItem?.accessLog()?.events else { return 0 }
        var totalBytes: Int64 = 0
        for event in events where event.numberOfBytesTransferred > 0 {
            totalBytes += event.numberOfBytesTransferred
        }
        return totalBytes
    }

    private func loadedRangeTuples(from item: AVPlayerItem?) -> [(start: TimeInterval, duration: TimeInterval)] {
        guard let item = item else { return [] }
        return item.loadedTimeRanges.map { value in
            let range = value.timeRangeValue
            return (start: range.start.seconds, duration: range.duration.seconds)
        }
    }

    private func currentBufferedAhead(for playhead: TimeInterval) -> TimeInterval {
        if isUsingKSPlayer {
            guard let mp = ksPlayer else { return 0 }
            let playable = mp.playableTime
            guard playable.isFinite, playable > 0 else { return 0 }
            return max(0, playable - max(0, playhead))
        }
        return CustomPlayerMediaItem.bufferedDurationAhead(
            ranges: loadedRangeTuples(from: playerItem),
            playhead: playhead
        )
    }

    private func updateBufferedProgressUI(for playhead: TimeInterval) {
        guard currentDuration > 0 else { return }
        if isUsingKSPlayer {
            guard let mp = ksPlayer else { return }
            let playable = mp.playableTime
            guard playable.isFinite, playable > 0 else { return }
            let progress = Float(min(max(playable / currentDuration, 0), 1))
            lastBufferedProgress = progress
            if controlsView.areControlsVisible {
                controlsView.slider.bufferedValue = progress
            }
            return
        }
        let ranges = loadedRangeTuples(from: playerItem)
        if let end = CustomPlayerMediaItem.effectiveBufferedEnd(ranges: ranges, playhead: playhead) {
            let progress = Float(min(max(end / currentDuration, 0), 1))
            lastBufferedProgress = progress
            if controlsView.areControlsVisible {
                controlsView.slider.bufferedValue = progress
            }
        }
    }

    private func startPlaybackHealthTimer() {
        playbackHealthTimer?.invalidate()
        lastHealthPlayhead = isUsingKSPlayer ? (ksPlayer?.currentPlaybackTime ?? -1) : (player?.currentTime().seconds ?? -1)
        let playhead = pendingSeekTarget ?? currentTime
        lastHealthBufferedAhead = currentBufferedAhead(for: playhead)
        lastHealthBytesTransferred = currentAccessLogTotalBytes()
        stallSinceTimestamp = nil
        lastPlayheadAdvanceTimestamp = CACurrentMediaTime()

        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.evaluatePlaybackHealth()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        playbackHealthTimer = timer
    }

    private func stopPlaybackHealthTimer() {
        playbackHealthTimer?.invalidate()
        playbackHealthTimer = nil
    }

    private func cancelStallRecovery() {
        stallRecoveryWorkItem?.cancel()
        stallRecoveryWorkItem = nil
        isStallRecovering = false
    }

    private func evaluatePlaybackHealth() {
        guard wantsPlayback,
              !isTransitioningOut,
              !isAppInBackground,
              !isScrubbing,
              !isRebuildingPlayer else {
            return
        }

        let isEngineReady: Bool
        let isWaiting: Bool
        let isActivelyPlaying: Bool
        let rawPlayhead: TimeInterval

        if isUsingKSPlayer {
            guard let mp = ksPlayer, mp.isReadyToPlay else { return }
            isEngineReady = true
            isWaiting = mp.loadState == .loading || ksIsBuffering
            isActivelyPlaying = mp.playbackState == .playing && mp.loadState == .playable
            rawPlayhead = mp.currentPlaybackTime
        } else {
            guard let player = player, let item = playerItem, item.status == .readyToPlay else { return }
            isEngineReady = true
            let status = player.timeControlStatus
            isWaiting = status == .waitingToPlayAtSpecifiedRate
            isActivelyPlaying = status == .playing
            rawPlayhead = player.currentTime().seconds
        }

        guard isEngineReady, isWaiting || isActivelyPlaying else {
            stallSinceTimestamp = nil
            return
        }

        let now = CACurrentMediaTime()
        let enginePlayhead = (rawPlayhead.isFinite && rawPlayhead >= 0) ? rawPlayhead : currentTime
        let uiPlayhead = pendingSeekTarget ?? currentTime
        let bufferedAhead = currentBufferedAhead(for: uiPlayhead)
        let totalBytes = currentAccessLogTotalBytes()

        if lastHealthPlayhead >= 0 && abs(enginePlayhead - lastHealthPlayhead) >= 0.25 {
            lastHealthPlayhead = enginePlayhead
            lastHealthBufferedAhead = bufferedAhead
            lastHealthBytesTransferred = totalBytes
            lastPlayheadAdvanceTimestamp = now
            stallSinceTimestamp = nil
            stallRetryCount = 0
            if autoRebuildCount > 0 && abs(enginePlayhead - lastRebuildOriginTime) >= 3.0 {
                autoRebuildCount = 0
                lastDiagnosis = .unknown
                lastErrorLogHint = nil
            }
            return
        }

        // Still actively downloading 4K segments or growing buffer ahead -> allow normal buffering briefly,
        // but don't stay silent forever if bytes only trickle in while playhead stays frozen for 12s+
        let bytesGrew = totalBytes > lastHealthBytesTransferred + 65_536
        let bufferGrew = bufferedAhead > lastHealthBufferedAhead + 0.3
        let frozenDuration = lastPlayheadAdvanceTimestamp > 0 ? (now - lastPlayheadAdvanceTimestamp) : 0
        if bytesGrew || bufferGrew {
            lastHealthBufferedAhead = bufferedAhead
            lastHealthBytesTransferred = max(lastHealthBytesTransferred, totalBytes)
            if isWaiting && bufferedAhead < 10.0 && frozenDuration < 12.0 {
                stallSinceTimestamp = nil
                return
            }
        }

        if stallSinceTimestamp == nil {
            stallSinceTimestamp = now
            lastHealthPlayhead = enginePlayhead
            return
        }

        let stalledFor = now - (stallSinceTimestamp ?? now)
        if stalledFor >= 3.0 && !isSeekInFlight && stallRecoveryWorkItem == nil && !isProbingConnectivity {
            // Decoder hang (has buffer ahead and still frozen) or network stall with zero progress
            let isLikelyDecoderFreeze = (isActivelyPlaying && bufferedAhead >= 6.0 && stalledFor >= 6.0)
            if isLikelyDecoderFreeze {
                lastDiagnosis = .decoderFreeze
                triggerStallRecoveryStep(targetTime: uiPlayhead, forceRebuild: true)
            } else {
                scheduleStallRecoveryIfNeeded(targetTime: uiPlayhead, delay: 1.0)
            }
        }
    }

    private func scheduleStallRecoveryIfNeeded(targetTime: TimeInterval, delay: TimeInterval = 4.0) {
        cancelStallRecovery()
        guard wantsPlayback, !isTransitioningOut, !isRebuildingPlayer, !isProbingConnectivity, hasActivePlayer else { return }
        let snapshotAhead = currentBufferedAhead(for: targetTime)
        let snapshotBytes = currentAccessLogTotalBytes()
        let gen = seekGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.seekGeneration == gen,
                  self.wantsPlayback,
                  !self.isTransitioningOut,
                  !self.isRebuildingPlayer,
                  !self.isProbingConnectivity,
                  self.hasActivePlayer else {
                return
            }
            self.stallRecoveryWorkItem = nil

            let isWaiting: Bool
            let isActivelyPlaying: Bool
            let enginePlayhead: TimeInterval
            let isBufferEmpty: Bool
            if self.isUsingKSPlayer {
                guard let mp = self.ksPlayer else { return }
                isWaiting = mp.loadState == .loading || self.ksIsBuffering
                isActivelyPlaying = mp.playbackState == .playing && mp.loadState == .playable
                enginePlayhead = mp.currentPlaybackTime
                isBufferEmpty = self.currentBufferedAhead(for: self.pendingSeekTarget ?? self.currentTime) < 0.5
            } else {
                guard let player = self.player, let item = self.playerItem else { return }
                let status = player.timeControlStatus
                isWaiting = status == .waitingToPlayAtSpecifiedRate
                isActivelyPlaying = status == .playing
                enginePlayhead = player.currentTime().seconds
                isBufferEmpty = item.isPlaybackBufferEmpty
            }

            guard isWaiting || isActivelyPlaying else {
                return
            }
            if isActivelyPlaying && self.lastHealthPlayhead >= 0 {
                if enginePlayhead.isFinite && abs(enginePlayhead - self.lastHealthPlayhead) >= 0.3 {
                    return
                }
            }

            let playhead = self.pendingSeekTarget ?? self.currentTime
            let currentAhead = self.currentBufferedAhead(for: playhead)
            let currentBytes = self.currentAccessLogTotalBytes()
            let frozenDuration = self.lastPlayheadAdvanceTimestamp > 0 ? (CACurrentMediaTime() - self.lastPlayheadAdvanceTimestamp) : 0
            if (currentAhead > snapshotAhead + 0.5 || currentBytes > snapshotBytes + 65_536)
                && !isBufferEmpty
                && isWaiting
                && frozenDuration < 12.0 {
                self.scheduleStallRecoveryIfNeeded(targetTime: playhead, delay: 4.5)
                return
            }

            self.triggerStallRecoveryStep(targetTime: playhead, forceRebuild: false)
        }
        stallRecoveryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func triggerStallRecoveryStep(targetTime: TimeInterval, forceRebuild: Bool) {
        guard wantsPlayback, !isTransitioningOut, !isRebuildingPlayer, !isProbingConnectivity, hasActivePlayer else { return }

        if !forceRebuild && !currentItem.isLocalPlaybackURL && !isNetworkSatisfied {
            lastDiagnosis = .noNetwork
            failPlaybackWithCurrentDiagnosis()
            return
        }

        if !forceRebuild && CustomPlayerMediaItem.isFatalNetworkDiagnosis(lastDiagnosis) {
            failPlaybackWithCurrentDiagnosis()
            return
        }

        if forceRebuild || stallRetryCount >= 2 {
            if !forceRebuild && !currentItem.isLocalPlaybackURL {
                probeConnectivityAndContinueRebuild(targetTime: targetTime)
            } else {
                performRebuildOrFail(targetTime: targetTime)
            }
            return
        }

        stallRetryCount += 1
        isStallRecovering = true
        if stallRetryCount == 1 {
            if !isSeekInFlight {
                resumeActiveEnginePlayback()
            }
            scheduleStallRecoveryIfNeeded(targetTime: targetTime, delay: 4.5)
        } else {
            let clampedTarget = currentDuration > 0
                ? min(max(targetTime, 0), max(0, currentDuration - 0.5))
                : max(targetTime, 0)
            seekGeneration += 1
            let retryGen = seekGeneration
            pendingSeekTarget = clampedTarget
            currentTime = clampedTarget
            isSeekInFlight = true
            scheduleSeekSafetyFallback(for: retryGen)

            if isUsingKSPlayer, let mp = ksPlayer {
                mp.seek(time: clampedTarget) { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.seekGeneration == retryGen else { return }
                        self.isSeekInFlight = false
                        self.pendingSeekTarget = nil
                        self.seekFallbackWorkItem?.cancel()
                        self.seekFallbackWorkItem = nil
                        if self.wantsPlayback {
                            self.resumeActiveEnginePlayback()
                            self.scheduleStallRecoveryIfNeeded(targetTime: clampedTarget, delay: 6.0)
                        }
                    }
                }
            } else if let player = player, let item = playerItem {
                let cmTarget = CMTime(seconds: clampedTarget, preferredTimescale: 600)
                let relaxed = CMTime(seconds: 1.0, preferredTimescale: 600)
                item.cancelPendingSeeks()
                player.seek(to: cmTarget, toleranceBefore: relaxed, toleranceAfter: relaxed) { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.seekGeneration == retryGen else { return }
                        self.isSeekInFlight = false
                        self.pendingSeekTarget = nil
                        self.seekFallbackWorkItem?.cancel()
                        self.seekFallbackWorkItem = nil
                        if self.wantsPlayback, let p = self.player {
                            p.playImmediately(atRate: self.currentRate)
                            self.scheduleStallRecoveryIfNeeded(targetTime: clampedTarget, delay: 6.0)
                        }
                    }
                }
            }
        }
    }

    private func recordDiagnosis(_ diagnosis: CustomPlayerMediaItem.PlaybackStallDiagnosis) {
        guard diagnosis != .unknown else { return }
        if CustomPlayerMediaItem.isFatalNetworkDiagnosis(lastDiagnosis) && !CustomPlayerMediaItem.isFatalNetworkDiagnosis(diagnosis) {
            return
        }
        lastDiagnosis = diagnosis
    }

    private func probeConnectivityAndContinueRebuild(targetTime: TimeInterval) {
        connectivityProbe?.cancel()
        isProbingConnectivity = true
        let headers = currentItem.buildRequestHeaders(cookieHeader: lastCookieHeader)
        let probe = PlaybackConnectivityProbe(url: currentItem.url, headers: headers, timeout: 3.0)
        connectivityProbe = probe
        probe.start { [weak self] diagnosis in
            guard let self = self else { return }
            self.connectivityProbe = nil
            self.isProbingConnectivity = false
            guard self.wantsPlayback, !self.isTransitioningOut, !self.isRebuildingPlayer else { return }

            self.recordDiagnosis(diagnosis)
            if CustomPlayerMediaItem.isFatalNetworkDiagnosis(self.lastDiagnosis) {
                self.failPlaybackWithCurrentDiagnosis()
                return
            }
            if diagnosis == .networkTimeout || diagnosis == .cannotConnect {
                self.performRebuildOrFail(targetTime: targetTime, maxAttempts: 1)
                return
            }
            self.performRebuildOrFail(targetTime: targetTime)
        }
    }

    private func performRebuildOrFail(targetTime: TimeInterval, maxAttempts: Int? = nil) {
        let limit = maxAttempts ?? maxAutoRebuildCount
        if autoRebuildCount < limit {
            autoRebuildCount += 1
            isStallRecovering = true
            let hudText = (lastDiagnosis == .decoderFreeze)
                ? "疑似解码卡住，正在恢复…"
                : "播放卡住，正在恢复…"
            rebuildPlayerPreservingPosition(at: targetTime, autoPlay: true, hudText: hudText)
        } else {
            failPlaybackWithCurrentDiagnosis()
        }
    }

    private func failPlaybackWithCurrentDiagnosis() {
        wantsPlayback = false
        cancelStallRecovery()
        stopPlaybackHealthTimer()
        connectivityProbe?.cancel()
        connectivityProbe = nil
        isProbingConnectivity = false
        controlsView.showError(exhaustedRecoveryErrorMessage())
    }

    private func exhaustedRecoveryErrorMessage() -> String {
        CustomPlayerMediaItem.diagnosisMessage(for: lastDiagnosis, fallbackHint: lastErrorLogHint)
    }

    private func scheduleSeekSafetyFallback(for generation: Int) {
        seekFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self = self, self.seekGeneration == generation else { return }
            self.isSeekInFlight = false
            let stuckTarget = self.pendingSeekTarget ?? self.currentTime
            self.pendingSeekTarget = nil
            self.seekFallbackWorkItem = nil
            if self.wantsPlayback && !self.isTransitioningOut && !self.isRebuildingPlayer {
                self.scheduleStallRecoveryIfNeeded(targetTime: stuckTarget, delay: 1.5)
            }
        }
        seekFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + CustomPlayerMediaItem.seekSafetyTimeout, execute: fallback)
    }

    private func syncVisiblePlaybackTimeUI(force: Bool = false) {
        guard controlsView.areControlsVisible else { return }
        let sec = max(0, currentTime)
        let wholeSec = Int(sec)
        if force || wholeSec != lastDisplayedSecond {
            lastDisplayedSecond = wholeSec
            controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(sec)
        }
        if currentDuration > 0 {
            controlsView.slider.value = Float(min(max(sec / currentDuration, 0), 1))
            if force {
                controlsView.slider.bufferedValue = lastBufferedProgress
            }
        }
    }

    private func sampleNetworkSpeed() {
        guard hasActivePlayer, !currentItem.isLocalPlaybackURL else {
            controlsView.updateNetworkSpeed(bytesPerSecond: 0, isHidden: true)
            return
        }

        let now = CACurrentMediaTime()
        let elapsed = max(0.1, now - lastSpeedSampleTimestamp)
        lastSpeedSampleTimestamp = now

        var totalBytes: Int64 = 0
        var lastObservedBitrate: Double = 0
        var likelyToKeepUp = true
        if isUsingKSPlayer {
            totalBytes = max(0, ksPlayer?.dynamicInfo?.bytesRead ?? 0)
            likelyToKeepUp = ksPlayer?.loadState == .playable
        } else if let item = playerItem {
            likelyToKeepUp = item.isPlaybackLikelyToKeepUp
            if let events = item.accessLog()?.events {
                for event in events {
                    if event.numberOfBytesTransferred > 0 {
                        totalBytes += event.numberOfBytesTransferred
                    }
                }
                if let last = events.last, last.observedBitrate.isFinite, last.observedBitrate > 0 {
                    lastObservedBitrate = last.observedBitrate
                }
            }
        }

        var instantBytesPerSec: Double = 0
        if totalBytes > lastSampledBytesTransferred {
            instantBytesPerSec = Double(totalBytes - lastSampledBytesTransferred) / elapsed
            lastSampledBytesTransferred = totalBytes
        } else if totalBytes < lastSampledBytesTransferred {
            lastSampledBytesTransferred = totalBytes
        } else if !likelyToKeepUp && lastObservedBitrate > 0 {
            instantBytesPerSec = lastObservedBitrate / 8.0
        }

        if instantBytesPerSec > 0 {
            if smoothedBytesPerSecond <= 0 {
                smoothedBytesPerSecond = instantBytesPerSec
            } else {
                smoothedBytesPerSecond = smoothedBytesPerSecond * 0.35 + instantBytesPerSec * 0.65
            }
        } else {
            smoothedBytesPerSecond *= 0.4
            if smoothedBytesPerSecond < 1024 {
                smoothedBytesPerSecond = 0
            }
        }

        controlsView.updateNetworkSpeed(bytesPerSecond: smoothedBytesPerSecond, isHidden: false)
    }

    private func setupPiP() {
        destroyPiPController()
        controlsView.pipButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()
        controlsView.pipButton.isEnabled = true
        controlsView.pipButton.alpha = 1.0
    }

    @discardableResult
    private func ensurePiPControllerPrepared() -> AVPictureInPictureController? {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        // Hard guard: never attach AVPictureInPictureController until the user explicitly taps PiP,
        // otherwise iOS SpringBoard auto-starts PiP when swiping Home from a fullscreen AVPlayerLayer.
        guard userRequestedPiP, !isAppInBackground, !isTransitioningOut else { return nil }
        if let existing = pipController {
            return existing
        }
        let pip: AVPictureInPictureController
        if isUsingKSPlayer {
            guard let ksPip = ksPlayer?.pipController else { return nil }
            pip = ksPip
        } else {
            guard let avPip = AVPictureInPictureController(playerLayer: renderView.playerLayer) else {
                return nil
            }
            pip = avPip
        }
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = pip
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            DispatchQueue.main.async {
                guard let self = self, self.isWaitingForManualPiP, self.userRequestedPiP else { return }
                if controller.isPictureInPicturePossible {
                    self.scheduleManualPiPStart(on: controller, delay: 0.18)
                }
            }
        }
        return pip
    }

    private func scheduleManualPiPStart(on controller: AVPictureInPictureController, delay: TimeInterval) {
        pipPendingStartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak controller] in
            guard let self = self, let controller = controller,
                  self.isWaitingForManualPiP, self.userRequestedPiP, !self.isTransitioningOut,
                  controller === self.pipController,
                  controller.isPictureInPicturePossible else { return }
            self.isWaitingForManualPiP = false
            self.pipStartTimeoutWorkItem?.cancel()
            self.pipStartTimeoutWorkItem = nil
            self.pipPendingStartWorkItem = nil
            controller.startPictureInPicture()
        }
        pipPendingStartWorkItem = work
        if delay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func schedulePiPStartTimeout() {
        pipStartTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.isWaitingForManualPiP else { return }
            self.destroyPiPController()
            self.controlsView.showHUD(iconName: "pip.enter", text: "当前暂不支持画中画", progress: nil, autoHideAfter: 1.2)
        }
        pipStartTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: timeout)
    }

    private func destroyPiPController() {
        pipStartTimeoutWorkItem?.cancel()
        pipStartTimeoutWorkItem = nil
        pipPendingStartWorkItem?.cancel()
        pipPendingStartWorkItem = nil
        pipStartRetryCount = 0
        isWaitingForManualPiP = false
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        if let pip = pipController {
            if pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            }
            pip.canStartPictureInPictureAutomaticallyFromInline = false
            pip.delegate = nil
        }
        pipController = nil
        userRequestedPiP = false
        controlsView.updatePiPIcon(isActive: false)
    }

    private func bindObservers(player: AVPlayer, item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch item.status {
                case .readyToPlay:
                    self.controlsView.hideError()
                    self.controlsView.loadingIndicator.stopAnimating()
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.currentDuration = dur
                        self.controlsView.durationLabel.text = CustomPlayerMediaItem.formatTime(dur)
                    } else if dur.isInfinite || self.currentItem.isLive {
                        self.currentDuration = 0
                        self.controlsView.durationLabel.text = "直播"
                    }
                    if self.evaluateAudioOnlyStream(for: item) {
                        return
                    }
                    self.applyInitialResumeSeekIfNeeded()
                    self.controlsView.updatePlayingState(isPlaying: player.rate > 0, isBuffering: false)
                    self.scheduleAutoHide()
                case .failed:
                    let nsError = item.error as NSError?
                    if let nsError = nsError {
                        let diag = CustomPlayerMediaItem.classifyErrorCode(nsError.code, domain: nsError.domain)
                        self.recordDiagnosis(diag)
                        if CustomPlayerMediaItem.isRecoverableDecoderErrorCode(nsError.code),
                           self.autoRebuildCount < self.maxAutoRebuildCount,
                           self.currentTime > 0.5 {
                            self.autoRebuildCount += 1
                            self.rebuildPlayerPreservingPosition(at: self.pendingSeekTarget ?? self.currentTime, autoPlay: self.wantsPlayback, hudText: "解码异常，正在恢复播放…")
                            return
                        }
                    }
                    self.wantsPlayback = false
                    self.cancelStallRecovery()
                    self.stopPlaybackHealthTimer()
                    let msg = self.friendlyErrorMessage(for: item.error)
                    self.controlsView.showError(msg)
                default:
                    break
                }
            }
        }

        presentationSizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let size = item.presentationSize
                if size.width > 0 && size.height > 0 {
                    self.hasKnownPresentationSize = true
                    self.currentPresentationSize = size
                    if self.isMemoryPressureBufferCapped {
                        let cap = CustomPlayerMediaItem.memoryPressureBufferCap(
                            configuredSeconds: CustomPlayerSettings.shared.forwardBufferDuration,
                            presentationSize: size
                        )
                        self.cappedForwardBufferDuration = cap
                        item.preferredForwardBufferDuration = cap
                    }
                    let ratio = min(max(size.width / size.height, 0.56), 2.1)
                    if abs(ratio - self.currentVideoAspectRatio) > 0.08 {
                        self.currentVideoAspectRatio = ratio
                        if !self.isFullscreen && !self.isTransitioningOut {
                            self.updateWindowCardLayout()
                            UIView.animate(withDuration: 0.25) {
                                self.view.layoutIfNeeded()
                            }
                        }
                    }
                    let resText = CustomPlayerMediaItem.formatResolution(size: size)
                    self.controlsView.updateResolution(resText)
                    if !resText.isEmpty {
                        let host = (self.currentItem.pageURL?.host ?? self.currentItem.url.host ?? "").replacingOccurrences(of: "www.", with: "")
                        self.controlsView.subtitleLabel.text = host.isEmpty
                            ? "\(self.currentItem.formatBadgeText) · \(resText)"
                            : "\(self.currentItem.formatBadgeText) · \(resText) · \(host)"
                    }
                }
            }
        }

        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.isPlaybackBufferEmpty {
                    self.controlsView.loadingIndicator.startAnimating()
                    self.controlsView.updatePlayingState(isPlaying: self.isPlaying, isBuffering: true)
                    if self.wantsPlayback {
                        self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime)
                    }
                }
            }
        }

        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.isPlaybackLikelyToKeepUp {
                    self.stallRetryCount = 0
                    self.isStallRecovering = false
                    self.cancelStallRecovery()
                    self.controlsView.loadingIndicator.stopAnimating()
                    self.controlsView.updatePlayingState(isPlaying: self.isPlaying, isBuffering: false)
                }
            }
        }

        loadedRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self, self.currentDuration > 0 else { return }
                let playhead = self.pendingSeekTarget ?? self.currentTime
                self.updateBufferedProgressUI(for: playhead)
            }
        }

        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.wantsPlayback, !self.isTransitioningOut, let p = self.player else { return }
            self.controlsView.loadingIndicator.startAnimating()
            p.playImmediately(atRate: self.currentRate)
            self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime, delay: 3.0)
        }

        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            guard let self = self, !self.isTransitioningOut else { return }
            let nsError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            var diagnosis: CustomPlayerMediaItem.PlaybackStallDiagnosis = .unknown
            if let nsError = nsError {
                diagnosis = CustomPlayerMediaItem.classifyErrorCode(nsError.code, domain: nsError.domain)
                self.recordDiagnosis(diagnosis)
                self.lastErrorLogHint = CustomPlayerMediaItem.formatErrorLogHint(statusCode: nsError.code, domain: nsError.domain)
            }
            let offlineRemote = !self.currentItem.isLocalPlaybackURL && !self.isNetworkSatisfied
            if offlineRemote {
                self.recordDiagnosis(.noNetwork)
            }
            if !offlineRemote,
               !CustomPlayerMediaItem.isFatalNetworkDiagnosis(diagnosis),
               self.wantsPlayback,
               self.autoRebuildCount < self.maxAutoRebuildCount {
                self.autoRebuildCount += 1
                self.rebuildPlayerPreservingPosition(
                    at: self.pendingSeekTarget ?? self.currentTime,
                    autoPlay: true,
                    hudText: "播放中断，正在恢复…"
                )
            } else {
                self.wantsPlayback = false
                self.cancelStallRecovery()
                self.stopPlaybackHealthTimer()
                self.controlsView.showError(self.friendlyErrorMessage(for: nsError))
            }
        }

        errorLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, let event = self.playerItem?.errorLog()?.events.last else { return }
            if let hint = CustomPlayerMediaItem.formatErrorLogHint(
                statusCode: event.errorStatusCode,
                domain: event.errorDomain,
                comment: event.errorComment
            ) {
                self.lastErrorLogHint = hint
            }
            let codeDiag = CustomPlayerMediaItem.classifyErrorCode(event.errorStatusCode, domain: event.errorDomain)
            if codeDiag != .unknown {
                self.recordDiagnosis(codeDiag)
            } else if let commentDiag = CustomPlayerMediaItem.classifyErrorComment(event.errorComment) {
                self.recordDiagnosis(commentDiag)
            }
            if self.wantsPlayback && !self.isRebuildingPlayer && !self.isProbingConnectivity && self.stallRecoveryWorkItem == nil {
                self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime, delay: 4.5)
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let status = player.timeControlStatus
                let buffering = status == .waitingToPlayAtSpecifiedRate
                let playing = status == .playing
                if buffering && player.currentItem?.status == .readyToPlay {
                    self.controlsView.loadingIndicator.startAnimating()
                    if self.wantsPlayback {
                        self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime)
                    }
                } else if playing || status == .paused {
                    self.controlsView.loadingIndicator.stopAnimating()
                }
                if playing {
                    self.isStallRecovering = false
                    if !self.hasAutoSwitchedToAudio, let currentItem = player.currentItem {
                        if self.evaluateAudioOnlyStream(for: currentItem) {
                            return
                        }
                    }
                } else if status == .paused && !self.isSeekInFlight && !self.isStallRecovering && !self.isRebuildingPlayer {
                    if let curItem = player.currentItem, curItem.isPlaybackLikelyToKeepUp, curItem.error == nil, player.error == nil {
                        self.wantsPlayback = false
                        self.cancelStallRecovery()
                        self.stopPlaybackHealthTimer()
                    }
                }
                self.controlsView.updatePlayingState(isPlaying: playing, isBuffering: buffering)
                self.updateNetworkSpeedSamplingState()
            }
        }

        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, !self.isScrubbing else { return }
            let sec = time.seconds
            guard sec.isFinite && sec >= 0 else { return }

            // Prevent slider snap-back while AVPlayer is still seeking to a new target
            if let pending = self.pendingSeekTarget {
                if abs(sec - pending) <= CustomPlayerMediaItem.seekLandingTolerance {
                    self.isSeekInFlight = false
                    self.pendingSeekTarget = nil
                    self.seekFallbackWorkItem?.cancel()
                    self.seekFallbackWorkItem = nil
                } else {
                    return
                }
            }

            if self.lastHealthPlayhead < 0 || abs(sec - self.lastHealthPlayhead) >= 0.25 {
                self.lastHealthPlayhead = sec
                self.lastPlayheadAdvanceTimestamp = CACurrentMediaTime()
                self.stallSinceTimestamp = nil
                if self.autoRebuildCount > 0 && abs(sec - self.lastRebuildOriginTime) >= 3.0 {
                    self.autoRebuildCount = 0
                    self.lastDiagnosis = .unknown
                    self.lastErrorLogHint = nil
                } else if self.autoRebuildCount == 0 && self.stallRetryCount == 0 {
                    self.lastDiagnosis = .unknown
                    self.lastErrorLogHint = nil
                }
            }

            self.currentTime = sec
            self.syncVisiblePlaybackTimeUI()
        }
    }

    @discardableResult
    private func evaluateAudioOnlyStream(for item: AVPlayerItem) -> Bool {
        guard !isTransitioningOut, !hasAutoSwitchedToAudio, onSwitchToAudioMode != nil else { return false }
        let hasVideoSize = item.presentationSize.width > 0 && item.presentationSize.height > 0
        if hasVideoSize {
            return false
        }
        let hasVideoTrack = item.tracks.contains { $0.assetTrack?.mediaType == .video }
        let hasAudioTrack = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
        if !hasVideoTrack && hasAudioTrack {
            hasAutoSwitchedToAudio = true
            switchToAudioPlayer(animated: true)
            return true
        }
        return false
    }

    private func applyInitialResumeSeekIfNeeded() {
        guard !hasAppliedInitialSeek else { return }
        hasAppliedInitialSeek = true

        if let recoveryTime = pendingRecoveryResumeTime {
            pendingRecoveryResumeTime = nil
            if recoveryTime >= 0.5 && (currentDuration <= 0 || recoveryTime < currentDuration - 0.5) {
                seek(to: recoveryTime, toleranceOverride: 0.5)
            }
            return
        }

        var resumeTime: TimeInterval = 0
        if currentItem.initialTime >= 2 {
            resumeTime = currentItem.initialTime
        } else if CustomPlayerSettings.shared.rememberProgress,
                  let saved = CustomPlayerProgressStore.shared.savedProgress(for: currentItem.url) {
            resumeTime = saved
        }

        if resumeTime >= 2 && (currentDuration <= 0 || resumeTime < currentDuration - 4) {
            seek(to: resumeTime)
            controlsView.showHUD(
                iconName: "clock.arrow.circlepath",
                text: "已续播至 \(CustomPlayerMediaItem.formatTime(resumeTime))",
                progress: nil,
                autoHideAfter: 1.4
            )
        }
    }

    private func friendlyErrorMessage(for error: Error?) -> String {
        guard let nsError = error as NSError? else {
            return CustomPlayerMediaItem.diagnosisMessage(for: lastDiagnosis, fallbackHint: lastErrorLogHint)
        }
        let codeDiag = CustomPlayerMediaItem.classifyErrorCode(nsError.code, domain: nsError.domain)
        if codeDiag != .unknown {
            if codeDiag == .decoderFreeze {
                return "视频解码异常（\(nsError.code)），请点击重试"
            }
            return CustomPlayerMediaItem.diagnosisMessage(for: codeDiag, fallbackHint: lastErrorLogHint)
        }
        if nsError.code == -12938 || nsError.code == -12939 || nsError.code == -1100 {
            return "视频链接已失效或无法访问"
        }
        if nsError.code == -11828 || nsError.code == -11850 {
            if !isUsingKSPlayer {
                return "暂不支持该视频格式或编码，可在右上角切换为 FFmpeg 内核"
            }
            return "暂不支持该视频格式或编码"
        }
        if lastDiagnosis != .unknown {
            return CustomPlayerMediaItem.diagnosisMessage(for: lastDiagnosis, fallbackHint: lastErrorLogHint)
        }
        if let hint = lastErrorLogHint, !hint.isEmpty {
            return "播放失败（\(hint)）：\(nsError.localizedDescription)"
        }
        return "播放失败：\(nsError.localizedDescription)"
    }

    // MARK: - Playback Actions

    private var isPlaying: Bool {
        if isUsingKSPlayer {
            return ksPlayer?.isPlaying == true
        }
        return (player?.timeControlStatus == .playing) || ((player?.rate ?? 0) > 0)
    }

    private var isBufferingNow: Bool {
        if isUsingKSPlayer {
            return ksPlayer != nil && (ksIsBuffering || ksPlayer?.loadState == .loading)
        }
        return player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    private func togglePlayPause() {
        guard hasActivePlayer else { return }
        let currentlyActive: Bool
        if isUsingKSPlayer {
            currentlyActive = wantsPlayback && (ksPlayer?.isPlaying == true || ksPlayer?.loadState == .loading)
        } else {
            currentlyActive = wantsPlayback && ((player?.rate ?? 0) > 0 || player?.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        }

        if currentlyActive {
            wantsPlayback = false
            cancelStallRecovery()
            stopPlaybackHealthTimer()
            if isUsingKSPlayer {
                ksPlayer?.pause()
            } else {
                player?.pause()
            }
            controlsView.updatePlayingState(isPlaying: false, isBuffering: false)
            controlsView.setControlsVisible(true, animated: true)
            cancelAutoHide()
        } else {
            if currentDuration > 0 && currentTime >= currentDuration - 0.5 {
                seek(to: 0)
            }
            wantsPlayback = true
            stallRetryCount = 0
            stallSinceTimestamp = nil
            startPlaybackHealthTimer()
            resumeActiveEnginePlayback()
            scheduleStallRecoveryIfNeeded(targetTime: pendingSeekTarget ?? currentTime)
            controlsView.updatePlayingState(isPlaying: true, isBuffering: false)
            scheduleAutoHide()
        }
    }

    private func seek(to seconds: TimeInterval, toleranceOverride: TimeInterval? = nil) {
        guard hasActivePlayer else { return }
        let clamped: TimeInterval
        if currentDuration > 0 {
            clamped = min(max(seconds, 0), max(0, currentDuration - 0.2))
        } else {
            clamped = max(seconds, 0)
        }

        seekGeneration += 1
        stallRetryCount = 0
        stallSinceTimestamp = nil
        let gen = seekGeneration
        pendingSeekTarget = clamped
        currentTime = clamped
        isSeekInFlight = true
        updateBufferedProgressUI(for: clamped)

        // Pin slider & timestamp immediately so UI never bounces back
        controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(clamped)
        if currentDuration > 0 {
            controlsView.slider.value = Float(clamped / currentDuration)
        }

        scheduleSeekSafetyFallback(for: gen)

        if isUsingKSPlayer, let mp = ksPlayer {
            mp.seek(time: clamped) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.seekGeneration == gen else { return }
                    self.isSeekInFlight = false
                    self.pendingSeekTarget = nil
                    self.seekFallbackWorkItem?.cancel()
                    self.seekFallbackWorkItem = nil
                    if self.wantsPlayback {
                        self.resumeActiveEnginePlayback()
                        self.scheduleStallRecoveryIfNeeded(targetTime: clamped, delay: 5.0)
                    } else {
                        self.ksPlayer?.pause()
                    }
                }
            }
            return
        }

        guard let player = player else { return }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let toleranceSeconds = toleranceOverride ?? CustomPlayerMediaItem.preferredSeekToleranceSeconds(
            isHLS: currentItem.isLikelyHLS,
            isLocal: currentItem.isLocalPlaybackURL,
            presentationSize: currentPresentationSize
        )
        let tolerance = toleranceSeconds <= 0
            ? CMTime.zero
            : CMTime(seconds: toleranceSeconds, preferredTimescale: 600)

        player.currentItem?.cancelPendingSeeks()
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self, self.seekGeneration == gen else { return }
                self.isSeekInFlight = false
                self.pendingSeekTarget = nil
                self.seekFallbackWorkItem?.cancel()
                self.seekFallbackWorkItem = nil
                if self.wantsPlayback {
                    if finished && player.timeControlStatus == .paused {
                        player.playImmediately(atRate: self.currentRate)
                    }
                    self.scheduleStallRecoveryIfNeeded(targetTime: clamped, delay: 4.5)
                }
            }
        }
    }

    private func seekBy(seconds: TimeInterval, showRipple: Bool) {
        let baseTime = pendingSeekTarget ?? currentTime
        let target = baseTime + seconds
        seek(to: target)
        if showRipple {
            controlsView.showSeekRipple(forward: seconds >= 0, seconds: Int(abs(seconds.rounded())))
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
        }
        scheduleAutoHide()
    }

    private func toggleAspectMode() {
        isFillMode.toggle()
        renderView.playerLayer.videoGravity = isFillMode ? .resizeAspectFill : .resizeAspect
        let ksContentMode: UIView.ContentMode = isFillMode ? .scaleAspectFill : .scaleAspectFit
        ksPlayer?.contentMode = ksContentMode
        ksRenderView?.contentMode = ksContentMode
        rebuildMoreMenu()
        controlsView.showHUD(
            iconName: isFillMode ? "rectangle.arrowtriangle.2.outward" : "rectangle.arrowtriangle.2.inward",
            text: isFillMode ? "铺满画面" : "适应画面",
            progress: nil,
            autoHideAfter: 0.9
        )
        scheduleAutoHide()
    }

    private func togglePiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if let pip = pipController, pip.isPictureInPictureActive {
            userRequestedPiP = false
            pip.stopPictureInPicture()
            return
        }

        let wasCold = (pipController == nil)
        userRequestedPiP = true
        isWaitingForManualPiP = true
        pipStartRetryCount = 0
        guard let pip = ensurePiPControllerPrepared() else {
            userRequestedPiP = false
            isWaitingForManualPiP = false
            return
        }

        if pip.isPictureInPicturePossible {
            scheduleManualPiPStart(on: pip, delay: wasCold ? 0.18 : 0)
            return
        }

        schedulePiPStartTimeout()
    }

    private func dismissMenusAndPresented(completion: @escaping () -> Void) {
        controlsView.moreButton.contextMenuInteraction?.dismissMenu()
        controlsView.sourceListButton.contextMenuInteraction?.dismissMenu()
        if let presented = presentedViewController {
            presented.dismiss(animated: false) {
                completion()
            }
        } else {
            completion()
        }
    }

    private func removeSelfFromContainer(animated: Bool, completion: @escaping () -> Void) {
        if parent != nil && presentingViewController == nil {
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
            onDidClose?()
            completion()
            return
        }
        if let presenter = presentingViewController {
            presenter.dismiss(animated: animated) { [weak self] in
                self?.onDidClose?()
                completion()
            }
        } else if parent != nil {
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
            onDidClose?()
            completion()
        } else {
            isTransitioningOut = false
            dismiss(animated: animated) { [weak self] in
                self?.onDidClose?()
                completion()
            }
        }
    }

    private func switchToAudioPlayer(targetItem: CustomPlayerMediaItem? = nil, animated: Bool = true) {
        guard !isTransitioningOut, let callback = onSwitchToAudioMode else { return }
        if parent == nil && (isBeingPresented || presentingViewController == nil) {
            pendingAutoSwitchToAudio = true
            teardownPlayer()
            return
        }
        isTransitioningOut = true
        let resumeTime = targetItem?.initialTime ?? (pendingSeekTarget ?? currentTime)
        let baseItem = targetItem ?? currentItem
        let audioItem = baseItem.withMediaKind(.audio).withInitialTime(resumeTime)
        let list = candidates.map { $0.url == audioItem.url ? audioItem : $0 }
        teardownPlayer()
        stopStatusStripMonitoring()
        detachSystemVolumeInterceptor()
        restoreOrientationOnExitIfNeeded()

        dismissMenusAndPresented { [weak self] in
            guard let self = self else { return }
            let finishDismiss = {
                self.removeSelfFromContainer(animated: false) {
                    callback(audioItem, list)
                }
            }

            if animated {
                let targetY = self.view.bounds.height - self.videoShadowView.frame.midY - 64
                let targetX = self.view.bounds.midX - self.videoShadowView.frame.midX
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    options: [.curveEaseIn, .beginFromCurrentState],
                    animations: {
                        self.videoShadowView.transform = CGAffineTransform(translationX: targetX, y: max(120, targetY)).scaledBy(x: 0.26, y: 0.16)
                        self.videoShadowView.alpha = 0
                        self.backdropView.alpha = 0
                    },
                    completion: { _ in
                        finishDismiss()
                    }
                )
            } else {
                finishDismiss()
            }
        }
    }

    private func saveCurrentProgress() {
        guard CustomPlayerSettings.shared.rememberProgress else { return }
        guard currentItem.url.scheme?.lowercased() != "file" || currentTime > 0 else { return }
        CustomPlayerProgressStore.shared.saveProgress(pendingSeekTarget ?? currentTime, duration: currentDuration, for: currentItem.url)
    }

    private func closePlayer(animated: Bool = true) {
        if isTransitioningOut {
            // Failsafe: never trap the user on the player screen even if an auto-switch was interrupted
            controlsView.moreButton.contextMenuInteraction?.dismissMenu()
            controlsView.sourceListButton.contextMenuInteraction?.dismissMenu()
            if parent != nil && presentingViewController == nil {
                willMove(toParent: nil)
                view.removeFromSuperview()
                removeFromParent()
                onDidClose?()
            } else {
                presentingViewController?.dismiss(animated: animated) { [weak self] in
                    self?.onDidClose?()
                }
            }
            return
        }
        isTransitioningOut = true
        saveCurrentProgress()
        let finalTime = pendingSeekTarget ?? currentTime
        let syncCallback = CustomPlayerSettings.shared.syncProgressBack ? onCloseSyncTime : nil
        teardownPlayer()
        stopStatusStripMonitoring()
        detachSystemVolumeInterceptor()
        restoreOrientationOnExitIfNeeded()
        dismissMenusAndPresented { [weak self] in
            guard let self = self else { return }
            if self.parent != nil && self.presentingViewController == nil {
                if animated {
                    UIView.animate(
                        withDuration: 0.20,
                        delay: 0,
                        options: [.curveEaseIn, .beginFromCurrentState],
                        animations: {
                            self.videoShadowView.alpha = 0
                            self.videoShadowView.transform = CGAffineTransform(scaleX: 0.90, y: 0.90)
                            self.backdropView.alpha = 0
                        },
                        completion: { _ in
                            self.removeSelfFromContainer(animated: false) {
                                syncCallback?(finalTime)
                            }
                        }
                    )
                } else {
                    self.removeSelfFromContainer(animated: false) {
                        syncCallback?(finalTime)
                    }
                }
            } else {
                self.removeSelfFromContainer(animated: animated) {
                    syncCallback?(finalTime)
                }
            }
        }
    }

    // MARK: - Native Pull-Down Menus

    private func rebuildMenus() {
        rebuildMoreMenu()
        rebuildSourceMenu()
    }

    private func formatRate(_ rate: Float) -> String {
        abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
    }

    private func switchPlaybackEngine(to engine: CustomVideoPlayerEngine) {
        guard engine != activeEngine else { return }
        let resumeTime = pendingSeekTarget ?? currentTime
        let shouldPlay = wantsPlayback || isPlaying
        activeEngine = engine
        CustomPlayerSettings.shared.videoPlayerEngine = engine
        autoRebuildCount = 0
        lastDiagnosis = .unknown
        lastErrorLogHint = nil
        isMemoryPressureBufferCapped = false
        rebuildMoreMenu()
        rebuildPlayerPreservingPosition(
            at: resumeTime,
            autoPlay: shouldPlay,
            hudText: "已切换至 \(engine.displayName)"
        )
        scheduleAutoHide()
    }

    private func rebuildMoreMenu() {
        var elements: [UIMenuElement] = []

        let engineActions = CustomVideoPlayerEngine.allCases.map { engine -> UIAction in
            UIAction(
                title: engine.menuTitle,
                state: activeEngine == engine ? .on : .off
            ) { [weak self] _ in
                self?.switchPlaybackEngine(to: engine)
            }
        }
        elements.append(UIMenu(
            title: "播放内核（\(activeEngine.shortName)）",
            image: UIImage(systemName: "cpu"),
            children: engineActions
        ))

        let speedActions = speedRates.map { rate -> UIAction in
            UIAction(
                title: formatRate(rate),
                state: abs(currentRate - rate) < 0.01 ? .on : .off
            ) { [weak self] _ in
                guard let self = self else { return }
                self.currentRate = rate
                CustomPlayerSettings.shared.defaultRate = rate
                if self.isPlaying && !self.isLongPressSpeedActive {
                    self.applyActiveEngineRate(rate)
                }
                self.rebuildMoreMenu()
                self.controlsView.showHUD(
                    iconName: "gauge.with.dots.needle.67percent",
                    text: "倍速 \(self.formatRate(rate))",
                    progress: nil,
                    autoHideAfter: 1.0
                )
                self.scheduleAutoHide()
            }
        }
        elements.append(UIMenu(
            title: "倍速（\(formatRate(currentRate))）",
            image: UIImage(systemName: "speedometer"),
            children: speedActions
        ))

        elements.append(UIAction(
            title: isFillMode ? "适应画面" : "铺满画面",
            image: UIImage(systemName: isFillMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        ) { [weak self] _ in
            self?.toggleAspectMode()
        })

        if onSwitchToAudioMode != nil {
            elements.append(UIAction(
                title: "以纯音频模式播放",
                image: UIImage(systemName: "headphones")
            ) { [weak self] _ in
                self?.switchToAudioPlayer()
            })
        }

        elements.append(UIAction(
            title: "拷贝播放链接",
            image: UIImage(systemName: "doc.on.doc")
        ) { [weak self] _ in
            guard let self = self else { return }
            UIPasteboard.general.string = self.currentItem.url.absoluteString
            self.controlsView.showHUD(iconName: "doc.on.doc", text: "已拷贝链接", progress: nil, autoHideAfter: 1.0)
            self.scheduleAutoHide()
        })

        if currentItem.canDownload {
            if currentItem.isLikelyHLS {
                elements.append(UIAction(
                    title: "离线下载视频",
                    image: UIImage(systemName: "arrow.down.circle")
                ) { [weak self] _ in
                    guard let self = self else { return }
                    let targetItem = self.currentItem
                    let targetDuration = self.currentDuration > 0 ? self.currentDuration : targetItem.duration
                    let enqueueDownload: (String?) -> Void = { [weak self] cookieHeader in
                        let headers = targetItem.buildRequestHeaders(cookieHeader: cookieHeader)
                        DownloadCoordinator.shared.startHLSDownload(
                            url: targetItem.url,
                            title: targetItem.title,
                            headers: headers,
                            isAudioOnly: false,
                            duration: targetDuration,
                            width: targetItem.width,
                            height: targetItem.height,
                            artist: targetItem.artist,
                            album: targetItem.album
                        )
                        self?.controlsView.showHUD(iconName: "arrow.down.circle", text: "已加入离线下载", progress: nil, autoHideAfter: 1.2)
                        self?.scheduleAutoHide()
                    }
                    if let provider = self.cookieHeaderProvider {
                        provider(targetItem.url) { cookieHeader in
                            DispatchQueue.main.async {
                                enqueueDownload(cookieHeader)
                            }
                        }
                    } else {
                        enqueueDownload(nil)
                    }
                })
            } else {
                elements.append(UIAction(
                    title: "下载视频文件",
                    image: UIImage(systemName: "arrow.down.circle")
                ) { [weak self] _ in
                    guard let self = self else { return }
                    let filename = CustomPlayerMediaItem.sanitizedDownloadFilename(
                        title: self.currentItem.title,
                        url: self.currentItem.url,
                        defaultExt: "mp4"
                    )
                    DownloadCoordinator.shared.startDownload(url: self.currentItem.url, filename: filename)
                    self.controlsView.showHUD(iconName: "arrow.down.circle", text: "已加入下载", progress: nil, autoHideAfter: 1.1)
                    self.scheduleAutoHide()
                })
            }
        }

        let bufferText = CustomPlayerSettings.formatForwardBufferMinutes(CustomPlayerSettings.shared.forwardBufferDuration)
        elements.append(UIAction(
            title: "预载时间（\(bufferText)）",
            image: UIImage(systemName: "timer")
        ) { [weak self] _ in
            guard let self = self else { return }
            self.cancelAutoHide()
            CustomPlayerSettings.shared.presentForwardBufferDurationPrompt(
                from: self,
                userInterfaceStyle: .dark,
                onSaved: { [weak self] seconds in
                    guard let self = self else { return }
                    self.isMemoryPressureBufferCapped = false
                    self.playerItem?.preferredForwardBufferDuration = seconds
                    self.applyKSPlayerBufferOptions()
                    self.rebuildMoreMenu()
                    self.controlsView.showHUD(
                        iconName: "timer",
                        text: "预载时间已设为 \(CustomPlayerSettings.formatForwardBufferMinutes(seconds))",
                        progress: nil,
                        autoHideAfter: 1.2
                    )
                    self.scheduleAutoHide()
                },
                onInvalid: { [weak self] in
                    guard let self = self else { return }
                    self.controlsView.showHUD(
                        iconName: "exclamationmark.triangle",
                        text: "请输入 0.1–30 分钟",
                        progress: nil,
                        autoHideAfter: 1.5
                    )
                    self.scheduleAutoHide()
                },
                onCancel: { [weak self] in
                    self?.scheduleAutoHide()
                }
            )
        })

        elements.append(UIAction(
            title: "播放器设置",
            image: UIImage(systemName: "slider.horizontal.3")
        ) { [weak self] _ in
            guard let self = self else { return }
            let settingsVC = CustomPlayerSettingsViewController()
            let nav = UINavigationController(rootViewController: settingsVC)
            nav.overrideUserInterfaceStyle = .dark
            nav.modalPresentationStyle = .pageSheet
            self.present(nav, animated: true)
        })

        controlsView.moreButton.menu = UIMenu(children: elements)
    }

    private func rebuildSourceMenu() {
        guard candidates.count > 1 else {
            controlsView.sourceListButton.menu = nil
            return
        }
        let actions = candidates.enumerated().map { idx, candidate -> UIAction in
            let kindText = candidate.isAudioOnly ? "音频" : "视频"
            let durText = candidate.isLive ? "直播" : (candidate.duration > 0 ? CustomPlayerMediaItem.formatTime(candidate.duration) : "")
            let label = durText.isEmpty ? "\(kindText) \(idx + 1)" : "\(kindText) \(idx + 1)（\(durText)）"
            return UIAction(
                title: label,
                image: UIImage(systemName: candidate.isAudioOnly ? "waveform" : "film"),
                state: idx == currentIndex ? .on : .off
            ) { [weak self] _ in
                guard let self = self, idx != self.currentIndex else { return }
                if candidate.isAudioOnly, self.onSwitchToAudioMode != nil {
                    self.saveCurrentProgress()
                    self.switchToAudioPlayer(targetItem: candidate, animated: true)
                    return
                }
                self.saveCurrentProgress()
                self.currentIndex = idx
                self.loadCurrentItem()
            }
        }
        controlsView.sourceListButton.menu = UIMenu(title: "切换媒体", children: actions)
    }

    // MARK: - Auto Hide

    private func scheduleAutoHide() {
        autoHideWorkItem?.cancel()
        guard isPlaying, !isScrubbing else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPlaying, !self.isScrubbing else { return }
            self.controlsView.setControlsVisible(false, animated: true)
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }

    private func cancelAutoHide() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
    }

    // MARK: - Gestures

    @objc private func handleSingleTap() {
        let nextVisible = !controlsView.areControlsVisible
        if nextVisible {
            updateClockDisplay()
            updateBatteryDisplay()
        }
        controlsView.setControlsVisible(nextVisible, animated: true)
        if nextVisible {
            scheduleAutoHide()
        } else {
            cancelAutoHide()
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let x = gesture.location(in: videoCardView).x
        let width = max(1, videoCardView.bounds.width)
        let skip = CustomPlayerSettings.shared.skipSeconds
        if x < width * 0.33 {
            seekBy(seconds: -skip, showRipple: true)
        } else if x > width * 0.67 {
            seekBy(seconds: skip, showRipple: true)
        } else {
            togglePlayPause()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: videoCardView)
        let translation = gesture.translation(in: videoCardView)

        switch gesture.state {
        case .began:
            panStartPoint = location
            panStartTime = pendingSeekTarget ?? currentTime
            panTargetTime = panStartTime
            panStartBrightness = currentScreenBrightness()
            panStartVolume = volumeSlider?.value ?? AVAudioSession.sharedInstance().outputVolume
            activePanMode = .none
            cancelAutoHide()

        case .changed:
            if activePanMode == .none {
                guard abs(translation.x) > 10 || abs(translation.y) > 10 else { return }
                if abs(translation.x) >= abs(translation.y) {
                    activePanMode = .seek
                    isScrubbing = true
                    panSeekUsesFloatingBar = !controlsView.areControlsVisible
                    if !panSeekUsesFloatingBar {
                        controlsView.slider.isScrubbing = true
                    }
                } else if panStartPoint.x < videoCardView.bounds.width * 0.5 {
                    activePanMode = .brightness
                } else {
                    activePanMode = .volume
                }
            }

            switch activePanMode {
            case .seek:
                let width = max(1, videoCardView.bounds.width)
                let scale = min(max(currentDuration, 60), 300)
                let delta = TimeInterval(translation.x / width) * scale
                let target = currentDuration > 0
                    ? min(max(panStartTime + delta, 0), max(0, currentDuration - 0.2))
                    : max(panStartTime + delta, 0)
                panTargetTime = target
                let diff = target - panStartTime
                let sign = diff >= 0 ? "+" : ""
                controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(target)
                if currentDuration > 0 {
                    controlsView.slider.value = Float(target / currentDuration)
                }
                if panSeekUsesFloatingBar {
                    controlsView.updateFloatingSeek(
                        targetTime: target,
                        startTime: panStartTime,
                        duration: currentDuration
                    )
                } else {
                    controlsView.slider.previewText = "\(CustomPlayerMediaItem.formatTime(target))  (\(sign)\(Int(diff.rounded()))s)"
                }
            case .brightness:
                let height = max(1, videoCardView.bounds.height * 0.7)
                let next = min(max(panStartBrightness - translation.y / height, 0), 1)
                setScreenBrightness(next)
                controlsView.showHUD(
                    iconName: next < 0.35 ? "sun.min.fill" : "sun.max.fill",
                    text: "\(Int((next * 100).rounded()))%",
                    progress: Float(next),
                    autoHideAfter: nil
                )
            case .volume:
                let height = max(1, videoCardView.bounds.height * 0.7)
                let next = Float(min(max(CGFloat(panStartVolume) - translation.y / height, 0), 1))
                lastPanVolumeUpdateTimestamp = CACurrentMediaTime()
                lastObservedOutputVolume = next
                volumeSlider?.value = next
                let hud = CustomPlayerMediaItem.volumeHUDDescriptor(for: next)
                controlsView.showHUD(
                    iconName: hud.iconName,
                    text: hud.text,
                    progress: hud.progress,
                    autoHideAfter: nil
                )
            case .none:
                break
            }

        case .ended, .cancelled, .failed:
            let usedFloatingBar = panSeekUsesFloatingBar
            if activePanMode == .seek {
                isScrubbing = false
                if usedFloatingBar {
                    controlsView.hideFloatingSeek(after: 0.45, animated: true)
                } else {
                    controlsView.slider.isScrubbing = false
                    controlsView.slider.previewText = nil
                }
                seek(to: panTargetTime)
            }
            panSeekUsesFloatingBar = false
            activePanMode = .none
            controlsView.hideHUD()
            if !usedFloatingBar {
                scheduleAutoHide()
            }

        default:
            break
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard isPlaying || isLongPressSpeedActive else { return }
        let boostRate = CustomPlayerSettings.shared.longPressRate
        switch gesture.state {
        case .began:
            isLongPressSpeedActive = true
            savedRateBeforeLongPress = currentRate
            applyActiveEngineRate(boostRate)
            controlsView.setSpeedBoostVisible(true, rate: boostRate)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .ended, .cancelled, .failed:
            guard isLongPressSpeedActive else { return }
            isLongPressSpeedActive = false
            applyActiveEngineRate(savedRateBeforeLongPress)
            controlsView.setSpeedBoostVisible(false, rate: boostRate)
        default:
            break
        }
    }

    private func currentScreenBrightness() -> CGFloat {
        view.window?.windowScene?.screen.brightness ?? UIScreen.main.brightness
    }

    private func setScreenBrightness(_ value: CGFloat) {
        if let screen = view.window?.windowScene?.screen {
            screen.brightness = value
        } else {
            UIScreen.main.brightness = value
        }
    }

    @objc private func handleWindowDragPan(_ gesture: UIPanGestureRecognizer) {
        guard !isFullscreen else { return }
        let translation = gesture.translation(in: view)

        switch gesture.state {
        case .began:
            windowDragStartOrigin = currentWindowOrigin
            hasUserDraggedWindow = true
            cancelAutoHide()

        case .changed:
            let nextOrigin = CGPoint(
                x: windowDragStartOrigin.x + translation.x,
                y: windowDragStartOrigin.y + translation.y
            )
            // Allow slight elastic resistance beyond edges while dragging
            let clamped = CustomPlayerWindowLayout.clampedOrigin(
                nextOrigin,
                containerSize: view.bounds.size,
                safeInsets: view.safeAreaInsets,
                cardSize: currentWindowSize
            )
            currentWindowOrigin = nextOrigin
            windowLeadingConstraint?.constant = round((nextOrigin.x - clamped.x) * 0.25 + clamped.x)
            windowTopConstraint?.constant = round((nextOrigin.y - clamped.y) * 0.25 + clamped.y)
            view.layoutIfNeeded()

        case .ended, .cancelled, .failed:
            let clamped = CustomPlayerWindowLayout.clampedOrigin(
                currentWindowOrigin,
                containerSize: view.bounds.size,
                safeInsets: view.safeAreaInsets,
                cardSize: currentWindowSize
            )
            currentWindowOrigin = clamped
            windowLeadingConstraint?.constant = clamped.x
            windowTopConstraint?.constant = clamped.y
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                usingSpringWithDamping: 0.85,
                initialSpringVelocity: 0.3,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.view.layoutIfNeeded()
            }
            scheduleAutoHide()

        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === windowDragPan {
            guard !isFullscreen else { return false }
            if let touchedView = touch.view {
                if touchedView is UIControl || touchedView.isDescendant(of: controlsView.slider) {
                    return false
                }
            }
            let pt = touch.location(in: videoCardView)
            return CustomPlayerWindowLayout.isPointInDragEdge(pt, bounds: videoCardView.bounds)
        }

        if let touchedView = touch.view, touchedView is UIControl {
            return false
        }

        if isFullscreen, let touchedView = touch.view,
           touchedView.isDescendant(of: controlsView.topBar) ||
           touchedView.isDescendant(of: controlsView.bottomBar) {
            return false
        }

        if (gestureRecognizer === contentPanGesture || gestureRecognizer is UILongPressGestureRecognizer) && !isFullscreen {
            let pt = touch.location(in: videoCardView)
            if CustomPlayerWindowLayout.isPointInDragEdge(pt, bounds: videoCardView.bounds) {
                return false
            }
        }
        return true
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if !userRequestedPiP {
            pictureInPictureController.stopPictureInPicture()
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipStartTimeoutWorkItem?.cancel()
        pipStartTimeoutWorkItem = nil
        pipPendingStartWorkItem?.cancel()
        pipPendingStartWorkItem = nil
        pipStartRetryCount = 0
        isWaitingForManualPiP = false
        controlsView.updatePiPIcon(isActive: true)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pipPendingStartWorkItem?.cancel()
        pipPendingStartWorkItem = nil
        guard pictureInPictureController === pipController else { return }
        if userRequestedPiP && !isAppInBackground && !isTransitioningOut && pipStartRetryCount < 1 {
            pipStartRetryCount += 1
            isWaitingForManualPiP = true
            if pictureInPictureController.isPictureInPicturePossible {
                scheduleManualPiPStart(on: pictureInPictureController, delay: 0.25)
            } else {
                schedulePiPStartTimeout()
            }
            return
        }
        destroyPiPController()
        controlsView.showHUD(iconName: "pip.enter", text: "画中画启动失败，请重试", progress: nil, autoHideAfter: 1.2)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        // Keep PiP controller destroyed after stop so subsequent swipe-Home from fullscreen never auto-starts PiP.
        destroyPiPController()
    }

    // MARK: - MediaPlayerDelegate (KSPlayer / FFmpeg)

    func readyToPlay(player: some MediaPlayerProtocol) {
        guard let mp = ksPlayer, player === mp, !isTransitioningOut else { return }
        controlsView.hideError()
        controlsView.loadingIndicator.stopAnimating()

        let dur = mp.duration
        if dur.isFinite && dur > 0 {
            currentDuration = dur
            controlsView.durationLabel.text = CustomPlayerMediaItem.formatTime(dur)
        } else if currentItem.isLive {
            currentDuration = 0
            controlsView.durationLabel.text = "直播"
        }

        let videoTracks = mp.tracks(mediaType: .video)
        let audioTracks = mp.tracks(mediaType: .audio)
        if !hasAutoSwitchedToAudio, onSwitchToAudioMode != nil, videoTracks.isEmpty, !audioTracks.isEmpty {
            hasAutoSwitchedToAudio = true
            switchToAudioPlayer(animated: true)
            return
        }

        updateVideoMetadataFromKSPlayer(mp)
        applyInitialResumeSeekIfNeeded()
        if wantsPlayback && !isSeekInFlight {
            mp.playbackRate = currentRate
            mp.play()
        }
        controlsView.updatePlayingState(isPlaying: wantsPlayback, isBuffering: ksIsBuffering)
        scheduleAutoHide()
    }

    func changeLoadState(player: some MediaPlayerProtocol) {
        guard let mp = ksPlayer, player === mp, !isTransitioningOut else { return }
        let loading = mp.loadState == .loading
        ksIsBuffering = loading
        if loading {
            controlsView.loadingIndicator.startAnimating()
            if wantsPlayback {
                scheduleStallRecoveryIfNeeded(targetTime: pendingSeekTarget ?? currentTime)
            }
        } else if mp.loadState == .playable {
            stallRetryCount = 0
            isStallRecovering = false
            cancelStallRecovery()
            controlsView.loadingIndicator.stopAnimating()
        }
        controlsView.updatePlayingState(isPlaying: mp.isPlaying, isBuffering: loading)
        updateNetworkSpeedSamplingState()
    }

    func changeBuffering(player: some MediaPlayerProtocol, progress: Int) {
        guard let mp = ksPlayer, player === mp, !isTransitioningOut else { return }
        if progress < 100 && wantsPlayback {
            ksIsBuffering = true
            controlsView.loadingIndicator.startAnimating()
        } else if progress >= 100 {
            ksIsBuffering = false
            controlsView.loadingIndicator.stopAnimating()
        }
        updateBufferedProgressUI(for: pendingSeekTarget ?? currentTime)
    }

    func playBack(player: some MediaPlayerProtocol, loopCount: Int) {
        guard let mp = ksPlayer, player === mp else { return }
        _ = loopCount
    }

    func finish(player: some MediaPlayerProtocol, error: Error?) {
        guard let mp = ksPlayer, player === mp, !isTransitioningOut else { return }
        if let error = error {
            let nsError = error as NSError
            let diagnosis = CustomPlayerMediaItem.classifyErrorCode(nsError.code, domain: nsError.domain)
            recordDiagnosis(diagnosis)
            lastErrorLogHint = CustomPlayerMediaItem.formatErrorLogHint(statusCode: nsError.code, domain: nsError.domain)
            let offlineRemote = !currentItem.isLocalPlaybackURL && !isNetworkSatisfied
            if offlineRemote {
                recordDiagnosis(.noNetwork)
            }
            if !offlineRemote,
               !CustomPlayerMediaItem.isFatalNetworkDiagnosis(diagnosis),
               wantsPlayback,
               autoRebuildCount < maxAutoRebuildCount {
                autoRebuildCount += 1
                rebuildPlayerPreservingPosition(
                    at: pendingSeekTarget ?? currentTime,
                    autoPlay: true,
                    hudText: "播放中断，正在恢复…"
                )
            } else {
                wantsPlayback = false
                cancelStallRecovery()
                stopPlaybackHealthTimer()
                controlsView.showError(friendlyErrorMessage(for: nsError))
            }
            return
        }

        wantsPlayback = false
        cancelStallRecovery()
        stopPlaybackHealthTimer()
        isSeekInFlight = false
        pendingSeekTarget = nil
        seekFallbackWorkItem?.cancel()
        seekFallbackWorkItem = nil
        CustomPlayerProgressStore.shared.saveProgress(0, duration: currentDuration, for: currentItem.url)
        controlsView.updatePlayingState(isPlaying: false, isBuffering: false)
        controlsView.setControlsVisible(true, animated: true)
        cancelAutoHide()
    }
}
