import AVFoundation
import AVKit
import MediaPlayer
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

final class CustomVideoPlayerViewController: UIViewController, UIGestureRecognizerDelegate, AVPictureInPictureControllerDelegate {
    private let renderView = PlayerRenderView()
    private let controlsView = CustomPlayerControlsView()
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))

    private var candidates: [CustomPlayerMediaItem]
    private var currentIndex: Int
    private var currentItem: CustomPlayerMediaItem { candidates[currentIndex] }

    private let cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)?
    var onCloseSyncTime: ((TimeInterval) -> Void)?
    var onSwitchToAudioMode: ((CustomPlayerMediaItem, [CustomPlayerMediaItem]) -> Void)? {
        didSet {
            if isViewLoaded { rebuildMenus() }
        }
    }

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserverToken: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var loadedRangesObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?

    private var isFillMode = false
    private var isLandscape = false
    private var currentRate: Float = CustomPlayerSettings.shared.defaultRate
    private var savedRateBeforeLongPress: Float = 1.0
    private var isLongPressSpeedActive = false
    private var isScrubbing = false
    private var hasAppliedInitialSeek = false
    private var isClosing = false
    private var didAutoRotateForCurrentItem = false

    // Zero-snap-back seek state
    private var pendingSeekTarget: TimeInterval?
    private var seekGeneration: Int = 0
    private var seekFallbackWorkItem: DispatchWorkItem?

    private var autoHideWorkItem: DispatchWorkItem?
    private var currentDuration: TimeInterval = 0
    private var currentTime: TimeInterval = 0

    private enum PanMode {
        case none
        case seek
        case brightness
        case volume
    }

    private var activePanMode: PanMode = .none
    private var panStartPoint: CGPoint = .zero
    private var panStartTime: TimeInterval = 0
    private var panTargetTime: TimeInterval = 0
    private var panStartBrightness: CGFloat = 0.5
    private var panStartVolume: Float = 0.5

    private lazy var volumeSlider: UISlider? = {
        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        volumeView.showsRouteButton = false
        view.addSubview(volumeView)
        return volumeView.subviews.compactMap { $0 as? UISlider }.first
    }()

    private let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    init(
        item: CustomPlayerMediaItem,
        candidates: [CustomPlayerMediaItem] = [],
        cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)? = nil
    ) {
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
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
        overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) { nil }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        controlsView.overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black
        setupLayout()
        setupCallbacks()
        setupGestures()
        setupAudioSession()
        setupNotifications()
        _ = volumeSlider

        controlsView.updateSpeedTitle(currentRate)
        controlsView.updateSourceListVisibility(count: candidates.count)
        controlsView.setControlsVisible(true, animated: false)
        rebuildMenus()

        loadCurrentItem()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let preferred: UIInterfaceOrientationMask?
        if CustomPlayerSettings.shared.autoRotateLandscape && currentItem.isLandscapePreferred && !didAutoRotateForCurrentItem {
            didAutoRotateForCurrentItem = true
            isLandscape = true
            preferred = .landscapeRight
        } else {
            preferred = nil
        }
        CustomPlayerOrientationManager.setPlayerMode(true, preferredMask: preferred, in: self)
        scheduleAutoHide()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        isLandscape = size.width > size.height
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isClosing {
            saveCurrentProgress()
            CustomPlayerOrientationManager.setPlayerMode(false, in: self)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        autoHideWorkItem?.cancel()
        seekFallbackWorkItem?.cancel()
        teardownPlayer()
    }

    private func setupLayout() {
        renderView.translatesAutoresizingMaskIntoConstraints = false
        renderView.backgroundColor = .black
        renderView.playerLayer.videoGravity = .resizeAspect
        view.addSubview(renderView)

        controlsView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controlsView)

        NSLayoutConstraint.activate([
            renderView.topAnchor.constraint(equalTo: view.topAnchor),
            renderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            renderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            renderView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            controlsView.topAnchor.constraint(equalTo: view.topAnchor),
            controlsView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlsView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlsView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func setupCallbacks() {
        controlsView.onClose = { [weak self] in
            self?.closePlayer()
        }
        controlsView.onTogglePlay = { [weak self] in
            self?.togglePlayPause()
        }
        controlsView.onToggleAspect = { [weak self] in
            self?.toggleAspectMode()
        }
        controlsView.onToggleRotate = { [weak self] in
            self?.toggleOrientation()
        }
        controlsView.onTogglePiP = { [weak self] in
            self?.togglePiP()
        }
        controlsView.onToggleLock = { [weak self] in
            guard let self = self else { return }
            self.controlsView.setLocked(!self.controlsView.isLocked)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self.scheduleAutoHide()
        }
        controlsView.onRetry = { [weak self] in
            self?.loadCurrentItem()
        }
        controlsView.onSwitchToAudioMode = { [weak self] in
            self?.switchToAudioPlayer()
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

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.delegate = self

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(longPress)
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
    }

    @objc private func handleAppWillResignActive() {
        saveCurrentProgress()
    }

    @objc private func handleSettingsUpdated() {
        playerItem?.preferredForwardBufferDuration = CustomPlayerSettings.shared.forwardBufferDuration
        rebuildMenus()
    }

    @objc private func handlePlaybackDidEnd(_ notification: Notification) {
        guard let ended = notification.object as? AVPlayerItem, ended === playerItem else { return }
        pendingSeekTarget = nil
        seekFallbackWorkItem?.cancel()
        CustomPlayerProgressStore.shared.saveProgress(0, duration: currentDuration, for: currentItem.url)
        controlsView.updatePlayingState(isPlaying: false, isBuffering: false)
        controlsView.setControlsVisible(true, animated: true)
        cancelAutoHide()
    }

    // MARK: - Playback Loading

    private func teardownPlayer() {
        seekFallbackWorkItem?.cancel()
        seekFallbackWorkItem = nil
        pendingSeekTarget = nil
        seekGeneration += 1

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
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        renderView.player = nil
        player = nil
        playerItem = nil
    }

    private func loadCurrentItem() {
        teardownPlayer()
        hasAppliedInitialSeek = false
        currentDuration = currentItem.duration
        currentTime = 0

        controlsView.titleLabel.text = currentItem.title
        controlsView.subtitleLabel.text = currentItem.metadataSubtitle
        controlsView.updateSourceListVisibility(count: candidates.count)
        controlsView.setAudioModeSuggestionVisible(false)
        controlsView.hideError()
        rebuildMenus()
        controlsView.loadingIndicator.startAnimating()
        controlsView.updatePlayingState(isPlaying: false, isBuffering: true)
        controlsView.slider.value = 0
        controlsView.slider.bufferedValue = 0
        controlsView.currentTimeLabel.text = "00:00"
        controlsView.durationLabel.text = currentItem.isLive ? "直播" : CustomPlayerMediaItem.formatTime(currentItem.duration)

        let itemToLoad = currentItem
        let startPlayback: (String?) -> Void = { [weak self] cookieHeader in
            guard let self = self, !self.isClosing, self.currentItem.url == itemToLoad.url else { return }
            self.startAVPlayer(for: itemToLoad, cookieHeader: cookieHeader)
        }

        if let provider = cookieHeaderProvider, itemToLoad.url.scheme?.lowercased() != "file" {
            provider(itemToLoad.url) { cookieHeader in
                DispatchQueue.main.async {
                    startPlayback(cookieHeader)
                }
            }
        } else {
            startPlayback(nil)
        }
    }

    private func startAVPlayer(for item: CustomPlayerMediaItem, cookieHeader: String?) {
        var headers = item.customHeaders
        if let ua = item.userAgent, !ua.isEmpty, headers["User-Agent"] == nil {
            headers["User-Agent"] = ua
        }
        if let ref = item.referer, !ref.isEmpty, headers["Referer"] == nil {
            headers["Referer"] = ref
        }
        if let origin = item.origin, !origin.isEmpty, headers["Origin"] == nil {
            headers["Origin"] = origin
        }
        if let cookie = cookieHeader, !cookie.isEmpty, headers["Cookie"] == nil {
            headers["Cookie"] = cookie
        }

        let asset: AVURLAsset
        if item.url.isFileURL || headers.isEmpty {
            asset = AVURLAsset(url: item.url)
        } else {
            asset = AVURLAsset(url: item.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        let avItem = AVPlayerItem(asset: asset)
        avItem.preferredForwardBufferDuration = CustomPlayerSettings.shared.forwardBufferDuration
        let avPlayer = AVPlayer(playerItem: avItem)
        avPlayer.automaticallyWaitsToMinimizeStalling = true

        self.playerItem = avItem
        self.player = avPlayer
        renderView.player = avPlayer

        setupPiP()
        bindObservers(player: avPlayer, item: avItem)
        avPlayer.playImmediately(atRate: currentRate)
    }

    private func setupPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            controlsView.pipButton.isHidden = true
            return
        }
        guard let pip = AVPictureInPictureController(playerLayer: renderView.playerLayer) else {
            controlsView.pipButton.isHidden = true
            return
        }
        pip.delegate = self
        self.pipController = pip
        pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            DispatchQueue.main.async {
                self?.controlsView.pipButton.isEnabled = controller.isPictureInPicturePossible
                self?.controlsView.pipButton.alpha = controller.isPictureInPicturePossible ? 1.0 : 0.45
            }
        }
        controlsView.pipButton.isHidden = false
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
                    self.evaluateAudioOnlyStream(for: item)
                    self.applyInitialResumeSeekIfNeeded()
                    self.controlsView.updatePlayingState(isPlaying: player.rate > 0, isBuffering: false)
                    self.scheduleAutoHide()
                case .failed:
                    let msg = self.friendlyErrorMessage(for: item.error)
                    self.controlsView.showError(msg)
                default:
                    break
                }
            }
        }

        presentationSizeObservation = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let size = item.presentationSize
                if size.width > 0 && size.height > 0 {
                    self.controlsView.setAudioModeSuggestionVisible(false)
                    let shortEdge = Int(min(size.width, size.height).rounded())
                    if shortEdge >= 144 {
                        let host = (self.currentItem.pageURL?.host ?? self.currentItem.url.host ?? "").replacingOccurrences(of: "www.", with: "")
                        self.controlsView.subtitleLabel.text = host.isEmpty
                            ? "\(self.currentItem.formatBadgeText) · \(shortEdge)P"
                            : "\(self.currentItem.formatBadgeText) · \(shortEdge)P · \(host)"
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
                }
            }
        }

        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.isPlaybackLikelyToKeepUp {
                    self.controlsView.loadingIndicator.stopAnimating()
                    self.controlsView.updatePlayingState(isPlaying: self.isPlaying, isBuffering: false)
                }
            }
        }

        loadedRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self, self.currentDuration > 0 else { return }
                guard let rangeValue = item.loadedTimeRanges.first?.timeRangeValue else { return }
                let end = rangeValue.start.seconds + rangeValue.duration.seconds
                if end.isFinite && end >= 0 {
                    self.controlsView.slider.bufferedValue = Float(min(max(end / self.currentDuration, 0), 1))
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let playing = player.timeControlStatus == .playing
                if buffering && player.currentItem?.status == .readyToPlay {
                    self.controlsView.loadingIndicator.startAnimating()
                } else if playing || player.timeControlStatus == .paused {
                    self.controlsView.loadingIndicator.stopAnimating()
                }
                self.controlsView.updatePlayingState(isPlaying: playing, isBuffering: buffering)
            }
        }

        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, !self.isScrubbing else { return }
            let sec = time.seconds
            guard sec.isFinite && sec >= 0 else { return }

            // Prevent slider snap-back while AVPlayer is still seeking to a new target
            if let pending = self.pendingSeekTarget {
                if abs(sec - pending) <= 0.75 {
                    self.pendingSeekTarget = nil
                    self.seekFallbackWorkItem?.cancel()
                    self.seekFallbackWorkItem = nil
                } else {
                    return
                }
            }

            self.currentTime = sec
            self.controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(sec)
            if self.currentDuration > 0 {
                self.controlsView.slider.value = Float(min(max(sec / self.currentDuration, 0), 1))
            }
        }
    }

    private func evaluateAudioOnlyStream(for item: AVPlayerItem) {
        let hasVideoSize = item.presentationSize.width > 0 && item.presentationSize.height > 0
        if hasVideoSize {
            controlsView.setAudioModeSuggestionVisible(false)
            return
        }
        let hasVideoTrack = item.tracks.contains { $0.assetTrack?.mediaType == .video }
        let hasAudioTrack = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
        if !hasVideoTrack && hasAudioTrack {
            controlsView.setAudioModeSuggestionVisible(onSwitchToAudioMode != nil)
        }
    }

    private func applyInitialResumeSeekIfNeeded() {
        guard !hasAppliedInitialSeek else { return }
        hasAppliedInitialSeek = true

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
            return "视频加载失败，请重试"
        }
        if nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost {
            return "网络连接异常，请检查网络后重试"
        }
        if nsError.code == -12938 || nsError.code == -12939 || nsError.code == -1100 {
            return "视频链接已失效或无法访问"
        }
        if nsError.code == -11828 || nsError.code == -11850 {
            return "暂不支持该视频格式或编码"
        }
        return "播放失败：\(nsError.localizedDescription)"
    }

    // MARK: - Playback Actions

    private var isPlaying: Bool {
        (player?.timeControlStatus == .playing) || ((player?.rate ?? 0) > 0)
    }

    private func togglePlayPause() {
        guard let player = player else { return }
        if player.rate > 0 {
            player.pause()
            controlsView.updatePlayingState(isPlaying: false, isBuffering: false)
            controlsView.setControlsVisible(true, animated: true)
            cancelAutoHide()
        } else {
            if currentDuration > 0 && currentTime >= currentDuration - 0.5 {
                seek(to: 0)
            }
            player.playImmediately(atRate: currentRate)
            controlsView.updatePlayingState(isPlaying: true, isBuffering: false)
            scheduleAutoHide()
        }
    }

    private func seek(to seconds: TimeInterval) {
        guard let player = player else { return }
        let clamped: TimeInterval
        if currentDuration > 0 {
            clamped = min(max(seconds, 0), max(0, currentDuration - 0.2))
        } else {
            clamped = max(seconds, 0)
        }

        seekGeneration += 1
        let gen = seekGeneration
        pendingSeekTarget = clamped
        currentTime = clamped

        // Pin slider & timestamp immediately so UI never bounces back
        controlsView.currentTimeLabel.text = CustomPlayerMediaItem.formatTime(clamped)
        if currentDuration > 0 {
            controlsView.slider.value = Float(clamped / currentDuration)
        }

        seekFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self = self, self.seekGeneration == gen else { return }
            self.pendingSeekTarget = nil
        }
        seekFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallback)

        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance = currentItem.isLikelyHLS
            ? CMTime(seconds: 0.2, preferredTimescale: 600)
            : .zero

        player.currentItem?.cancelPendingSeeks()
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self, self.seekGeneration == gen else { return }
                if finished {
                    self.pendingSeekTarget = nil
                    self.seekFallbackWorkItem?.cancel()
                    self.seekFallbackWorkItem = nil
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
        controlsView.updateAspectIcon(isFill: isFillMode)
        controlsView.showHUD(
            iconName: isFillMode ? "rectangle.arrowtriangle.2.outward" : "rectangle.arrowtriangle.2.inward",
            text: isFillMode ? "铺满画面" : "适应画面",
            progress: nil,
            autoHideAfter: 0.9
        )
        scheduleAutoHide()
    }

    private func toggleOrientation() {
        isLandscape.toggle()
        let mask: UIInterfaceOrientationMask = isLandscape ? .landscapeRight : .portrait
        CustomPlayerOrientationManager.requestOrientation(mask, in: self)
        scheduleAutoHide()
    }

    private func togglePiP() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    private func switchToAudioPlayer() {
        guard !isClosing, let callback = onSwitchToAudioMode else { return }
        isClosing = true
        let resumeTime = pendingSeekTarget ?? currentTime
        let audioItem = currentItem.withMediaKind(.audio).withInitialTime(resumeTime)
        let list = candidates.map { $0.url == audioItem.url ? audioItem : $0 }
        teardownPlayer()
        CustomPlayerOrientationManager.setPlayerMode(false, in: self)
        dismiss(animated: true) {
            callback(audioItem, list)
        }
    }

    private func saveCurrentProgress() {
        guard CustomPlayerSettings.shared.rememberProgress else { return }
        guard currentItem.url.scheme?.lowercased() != "file" || currentTime > 0 else { return }
        CustomPlayerProgressStore.shared.saveProgress(pendingSeekTarget ?? currentTime, duration: currentDuration, for: currentItem.url)
    }

    private func closePlayer() {
        guard !isClosing else { return }
        isClosing = true
        saveCurrentProgress()
        let finalTime = pendingSeekTarget ?? currentTime
        let syncCallback = CustomPlayerSettings.shared.syncProgressBack ? onCloseSyncTime : nil
        teardownPlayer()
        CustomPlayerOrientationManager.setPlayerMode(false, in: self)
        dismiss(animated: true) {
            syncCallback?(finalTime)
        }
    }

    // MARK: - Native Pull-Down Menus

    private func rebuildMenus() {
        rebuildMoreMenu()
        rebuildSpeedMenu()
        rebuildSourceMenu()
    }

    private func rebuildMoreMenu() {
        var actions: [UIAction] = []

        if onSwitchToAudioMode != nil {
            actions.append(UIAction(
                title: "以纯音频模式播放",
                image: UIImage(systemName: "headphones")
            ) { [weak self] _ in
                self?.switchToAudioPlayer()
            })
        }

        actions.append(UIAction(
            title: "拷贝播放链接",
            image: UIImage(systemName: "doc.on.doc")
        ) { [weak self] _ in
            guard let self = self else { return }
            UIPasteboard.general.string = self.currentItem.url.absoluteString
            self.controlsView.showHUD(iconName: "doc.on.doc", text: "已拷贝链接", progress: nil, autoHideAfter: 1.0)
            self.scheduleAutoHide()
        })

        if !currentItem.isLikelyHLS && currentItem.url.scheme?.lowercased().hasPrefix("http") == true {
            actions.append(UIAction(
                title: "下载视频文件",
                image: UIImage(systemName: "arrow.down.circle")
            ) { [weak self] _ in
                guard let self = self else { return }
                let ext = self.currentItem.url.pathExtension.isEmpty ? "mp4" : self.currentItem.url.pathExtension
                let safeTitle = self.currentItem.title
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let filename = safeTitle.isEmpty ? "video.\(ext)" : (safeTitle.lowercased().hasSuffix(".\(ext.lowercased())") ? safeTitle : "\(safeTitle).\(ext)")
                DownloadCoordinator.shared.startDownload(url: self.currentItem.url, filename: filename)
                self.controlsView.showHUD(iconName: "arrow.down.circle", text: "已加入下载", progress: nil, autoHideAfter: 1.1)
                self.scheduleAutoHide()
            })
        }

        let bufferSeconds = Int(CustomPlayerSettings.shared.forwardBufferDuration.rounded())
        actions.append(UIAction(
            title: "缓存时间（\(bufferSeconds) 秒）",
            image: UIImage(systemName: "timer")
        ) { [weak self] _ in
            guard let self = self else { return }
            self.cancelAutoHide()
            CustomPlayerSettings.shared.presentForwardBufferDurationPrompt(
                from: self,
                userInterfaceStyle: .dark,
                onSaved: { [weak self] seconds in
                    guard let self = self else { return }
                    self.playerItem?.preferredForwardBufferDuration = seconds
                    self.rebuildMoreMenu()
                    self.controlsView.showHUD(
                        iconName: "timer",
                        text: "缓存时间已设为 \(Int(seconds.rounded())) 秒",
                        progress: nil,
                        autoHideAfter: 1.2
                    )
                    self.scheduleAutoHide()
                },
                onInvalid: { [weak self] in
                    guard let self = self else { return }
                    let minVal = Int(CustomPlayerSettings.minForwardBufferDuration.rounded())
                    let maxVal = Int(CustomPlayerSettings.maxForwardBufferDuration.rounded())
                    self.controlsView.showHUD(
                        iconName: "exclamationmark.triangle",
                        text: "请输入 \(minVal)–\(maxVal) 秒",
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

        actions.append(UIAction(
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

        actions.append(UIAction(
            title: "返回原网页继续播放",
            image: UIImage(systemName: "safari")
        ) { [weak self] _ in
            self?.closePlayer()
        })

        controlsView.moreButton.menu = UIMenu(children: actions)
    }

    private func rebuildSpeedMenu() {
        let actions = availableRates.map { rate -> UIAction in
            let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
            let isSelected = abs(rate - currentRate) < 0.01
            return UIAction(
                title: formatted,
                state: isSelected ? .on : .off
            ) { [weak self] _ in
                guard let self = self else { return }
                self.currentRate = rate
                self.controlsView.updateSpeedTitle(rate)
                if self.isPlaying {
                    self.player?.rate = rate
                }
                self.rebuildSpeedMenu()
                self.scheduleAutoHide()
            }
        }
        controlsView.speedButton.menu = UIMenu(title: "播放倍速", children: actions)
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
                if candidate.isAudioOnly, let callback = self.onSwitchToAudioMode {
                    self.saveCurrentProgress()
                    self.isClosing = true
                    let list = self.candidates
                    self.teardownPlayer()
                    CustomPlayerOrientationManager.setPlayerMode(false, in: self)
                    self.dismiss(animated: true) {
                        callback(candidate, list)
                    }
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
        controlsView.setControlsVisible(nextVisible, animated: true)
        if nextVisible {
            scheduleAutoHide()
        } else {
            cancelAutoHide()
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !controlsView.isLocked else { return }
        let x = gesture.location(in: view).x
        let width = max(1, view.bounds.width)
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
        guard !controlsView.isLocked else { return }
        let location = gesture.location(in: view)
        let translation = gesture.translation(in: view)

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
                    controlsView.setControlsVisible(true, animated: true)
                    controlsView.slider.isScrubbing = true
                } else if panStartPoint.x < view.bounds.width * 0.5 {
                    activePanMode = .brightness
                } else {
                    activePanMode = .volume
                }
            }

            switch activePanMode {
            case .seek:
                let width = max(1, view.bounds.width)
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
                controlsView.slider.previewText = "\(CustomPlayerMediaItem.formatTime(target))  (\(sign)\(Int(diff.rounded()))s)"
            case .brightness:
                let height = max(1, view.bounds.height * 0.6)
                let next = min(max(panStartBrightness - translation.y / height, 0), 1)
                setScreenBrightness(next)
                controlsView.showHUD(
                    iconName: next < 0.35 ? "sun.min.fill" : "sun.max.fill",
                    text: "\(Int((next * 100).rounded()))%",
                    progress: Float(next),
                    autoHideAfter: nil
                )
            case .volume:
                let height = max(1, view.bounds.height * 0.6)
                let next = Float(min(max(CGFloat(panStartVolume) - translation.y / height, 0), 1))
                volumeSlider?.value = next
                let icon = next <= 0.01 ? "speaker.slash.fill" : (next < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
                controlsView.showHUD(
                    iconName: icon,
                    text: "\(Int((next * 100).rounded()))%",
                    progress: next,
                    autoHideAfter: nil
                )
            case .none:
                break
            }

        case .ended, .cancelled, .failed:
            if activePanMode == .seek {
                isScrubbing = false
                controlsView.slider.isScrubbing = false
                controlsView.slider.previewText = nil
                seek(to: panTargetTime)
            }
            activePanMode = .none
            controlsView.hideHUD()
            scheduleAutoHide()

        default:
            break
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard !controlsView.isLocked, isPlaying || isLongPressSpeedActive else { return }
        let boostRate = CustomPlayerSettings.shared.longPressRate
        switch gesture.state {
        case .began:
            isLongPressSpeedActive = true
            savedRateBeforeLongPress = currentRate
            player?.rate = boostRate
            controlsView.setSpeedBoostVisible(true, rate: boostRate)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .ended, .cancelled, .failed:
            guard isLongPressSpeedActive else { return }
            isLongPressSpeedActive = false
            player?.rate = savedRateBeforeLongPress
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

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let touchedView = touch.view,
           touchedView is UIControl ||
           touchedView.isDescendant(of: controlsView.topBar) ||
           touchedView.isDescendant(of: controlsView.bottomBar) ||
           touchedView.isDescendant(of: controlsView.lockButton) {
            return false
        }
        return true
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        controlsView.updatePiPIcon(isActive: true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        controlsView.updatePiPIcon(isActive: false)
    }
}
