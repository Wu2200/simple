import AVFoundation
import AVKit
import MediaPlayer
import UIKit

final class AudioPlaybackManager {
    static let shared = AudioPlaybackManager()

    static let didUpdateStateNotification = Notification.Name("SimpleAudioPlaybackDidUpdateState")
    static let didUpdateProgressNotification = Notification.Name("SimpleAudioPlaybackDidUpdateProgress")

    enum SleepTimerOption: Equatable {
        case off
        case minutes(Int)
        case endOfTrack
    }

    private(set) var candidates: [CustomPlayerMediaItem] = []
    private var sessionHistoryByTab: [UUID: [CustomPlayerMediaItem]] = [:]
    private(set) var currentIndex: Int = 0
    private(set) var ownerTabID: UUID?
    var currentItem: CustomPlayerMediaItem? {
        candidates.indices.contains(currentIndex) ? candidates[currentIndex] : nil
    }
    var sessionHistory: [CustomPlayerMediaItem] {
        if let tabID = ownerTabID, let list = sessionHistoryByTab[tabID], !list.isEmpty {
            return list
        }
        return candidates
    }

    func clearSessionHistory(for tabID: UUID) {
        sessionHistoryByTab.removeValue(forKey: tabID)
        if ownerTabID == tabID {
            if let current = currentItem {
                candidates = [current]
                currentIndex = 0
            } else {
                candidates = []
                currentIndex = 0
            }
            notifyState()
        }
    }

    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var bufferedFraction: Float = 0
    private(set) var isPlaying: Bool = false
    private(set) var isBuffering: Bool = false
    private(set) var currentRate: Float = CustomPlayerSettings.shared.defaultRate
    private let volumeBoostStorageKey = "simple_audio_volume_boost_v1"
    private(set) var volumeBoostMultiplier: Float = 1.0
    private(set) var artworkImage: UIImage?
    private(set) var errorMessage: String?
    private(set) var sleepOption: SleepTimerOption = .off
    private(set) var sleepEndDate: Date?

    var onCloseSyncTime: ((TimeInterval) -> Void)?
    private var cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)?

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserverToken: Any?
    private var statusObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var loadedRangesObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var stalledObserver: NSObjectProtocol?

    private var wantsPlayback = false
    private var pendingSeekTarget: TimeInterval?
    private var isSeekInFlight = false
    private var seekGeneration: Int = 0
    private var seekFallbackWorkItem: DispatchWorkItem?
    private var stallRecoveryWorkItem: DispatchWorkItem?
    private var stallRetryCount: Int = 0
    private var hasAppliedInitialSeek = false
    private var sleepTimer: Timer?
    private var remoteCommandsConfigured = false
    private var artworkTask: URLSessionDataTask?

    private init() {
        if let stored = UserDefaults.standard.object(forKey: volumeBoostStorageKey) as? NSNumber {
            volumeBoostMultiplier = AudioVolumeBoostProcessor.clampedMultiplier(stored.floatValue)
        }
        AudioVolumeBoostProcessor.shared.boostMultiplier = volumeBoostMultiplier
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePlaybackDidEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: nil
        )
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
    }

    @objc private func handleSettingsUpdated() {
        playerItem?.preferredForwardBufferDuration = CustomPlayerSettings.shared.forwardBufferDuration
    }

    func canReuse(for tabID: UUID, url: URL) -> Bool {
        CustomPlayerMediaItem.isSameActivePlayback(
            existingTabID: ownerTabID,
            existingURL: currentItem?.url,
            existingFailed: playerItem?.status == .failed,
            requestedTabID: tabID,
            requestedURL: url
        )
    }

    func mergeCandidates(_ incoming: [CustomPlayerMediaItem], for tabID: UUID) {
        guard !incoming.isEmpty else { return }
        var history = sessionHistoryByTab[tabID] ?? candidates
        var didChange = false
        for entry in incoming {
            if !history.contains(where: { $0.url == entry.url }) {
                history.append(entry)
                didChange = true
            }
        }
        if didChange {
            sessionHistoryByTab[tabID] = history
            candidates = history
            if let activeURL = currentItem?.url,
               let idx = candidates.firstIndex(where: { $0.url == activeURL }) {
                currentIndex = idx
            }
        }
    }

    func play(
        item: CustomPlayerMediaItem,
        candidates: [CustomPlayerMediaItem] = [],
        ownerTabID: UUID? = nil,
        cookieHeaderProvider: ((URL, @escaping (String?) -> Void) -> Void)? = nil
    ) {
        self.ownerTabID = ownerTabID
        self.cookieHeaderProvider = cookieHeaderProvider

        var incoming: [CustomPlayerMediaItem] = candidates.isEmpty ? [item] : candidates
        if !incoming.contains(where: { $0.url == item.url }) {
            incoming.insert(item, at: 0)
        }

        if let tabID = ownerTabID {
            var history = sessionHistoryByTab[tabID] ?? []
            for entry in incoming {
                if let existingIdx = history.firstIndex(where: { $0.url == entry.url }) {
                    history[existingIdx] = entry
                } else {
                    history.append(entry)
                }
            }
            sessionHistoryByTab[tabID] = history
            self.candidates = history
            self.currentIndex = history.firstIndex(where: { $0.url == item.url }) ?? 0
        } else {
            self.candidates = incoming
            self.currentIndex = incoming.firstIndex(where: { $0.url == item.url }) ?? 0
        }
        setupAudioSessionAndRemoteCommands()
        loadCurrentItem()
    }

    func selectTrack(at index: Int) {
        guard candidates.indices.contains(index), index != currentIndex else { return }
        saveCurrentProgress()
        currentIndex = index
        loadCurrentItem()
    }

    func playNextTrack() {
        guard candidates.count > 1 else { return }
        let next = (currentIndex + 1) % candidates.count
        selectTrack(at: next)
    }

    func playPreviousTrack() {
        guard candidates.count > 1 else {
            seek(to: 0)
            return
        }
        if currentTime > 4 {
            seek(to: 0)
            return
        }
        let prev = (currentIndex - 1 + candidates.count) % candidates.count
        selectTrack(at: prev)
    }

    func togglePlayPause() {
        guard let player = player else { return }
        if wantsPlayback && (player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate) {
            wantsPlayback = false
            cancelStallRecovery()
            player.pause()
            isPlaying = false
            isBuffering = false
        } else {
            if duration > 0 && currentTime >= duration - 0.5 {
                seek(to: 0)
            }
            wantsPlayback = true
            stallRetryCount = 0
            player.playImmediately(atRate: currentRate)
            isPlaying = true
            scheduleStallRecoveryIfNeeded(targetTime: pendingSeekTarget ?? currentTime)
        }
        updateNowPlayingInfo()
        notifyState()
    }

    func setRate(_ rate: Float) {
        currentRate = rate
        if isPlaying {
            player?.rate = rate
        }
        updateNowPlayingInfo()
        notifyState()
    }

    func setVolumeBoostMultiplier(_ multiplier: Float) {
        let clamped = AudioVolumeBoostProcessor.clampedMultiplier(multiplier)
        volumeBoostMultiplier = clamped
        UserDefaults.standard.set(clamped, forKey: volumeBoostStorageKey)
        AudioVolumeBoostProcessor.shared.boostMultiplier = clamped
        if clamped > 1.001, let item = playerItem {
            AudioVolumeBoostProcessor.shared.attach(to: item)
        }
        notifyState()
    }

    private func loadedRangeTuples(from item: AVPlayerItem?) -> [(start: TimeInterval, duration: TimeInterval)] {
        guard let item = item else { return [] }
        return item.loadedTimeRanges.map { value in
            let range = value.timeRangeValue
            return (start: range.start.seconds, duration: range.duration.seconds)
        }
    }

    private func updateBufferedFraction(for playhead: TimeInterval) {
        guard duration > 0 else { return }
        let ranges = loadedRangeTuples(from: playerItem)
        if let end = CustomPlayerMediaItem.effectiveBufferedEnd(ranges: ranges, playhead: playhead) {
            bufferedFraction = Float(min(max(end / duration, 0), 1))
        } else {
            bufferedFraction = Float(min(max(playhead / duration, 0), 1))
        }
        notifyProgress()
    }

    private func cancelStallRecovery() {
        stallRecoveryWorkItem?.cancel()
        stallRecoveryWorkItem = nil
    }

    private func scheduleStallRecoveryIfNeeded(targetTime: TimeInterval, delay: TimeInterval = 4.0) {
        cancelStallRecovery()
        guard wantsPlayback, stallRetryCount < 2, let item = playerItem else { return }
        let snapshotAhead = CustomPlayerMediaItem.bufferedDurationAhead(
            ranges: loadedRangeTuples(from: item),
            playhead: targetTime
        )
        let gen = seekGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.seekGeneration == gen,
                  self.wantsPlayback,
                  let player = self.player,
                  let item = self.playerItem,
                  player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                  !item.isPlaybackLikelyToKeepUp else {
                return
            }

            let playhead = self.pendingSeekTarget ?? self.currentTime
            let currentAhead = CustomPlayerMediaItem.bufferedDurationAhead(
                ranges: self.loadedRangeTuples(from: item),
                playhead: playhead
            )
            if currentAhead > snapshotAhead + 0.5 {
                self.stallRetryCount = 0
                self.scheduleStallRecoveryIfNeeded(targetTime: playhead, delay: 4.0)
                return
            }

            self.stallRetryCount += 1
            if self.stallRetryCount == 1 {
                if !self.isSeekInFlight {
                    player.playImmediately(atRate: self.currentRate)
                }
                self.scheduleStallRecoveryIfNeeded(targetTime: playhead, delay: 4.5)
            } else {
                let cmTarget = CMTime(seconds: playhead, preferredTimescale: 600)
                let relaxed = CMTime(seconds: 0.5, preferredTimescale: 600)
                self.seekGeneration += 1
                let retryGen = self.seekGeneration
                self.pendingSeekTarget = playhead
                self.currentTime = playhead
                self.isSeekInFlight = true
                self.scheduleSeekSafetyFallback(for: retryGen)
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
                        }
                        self.updateNowPlayingInfo()
                    }
                }
            }
        }
        stallRecoveryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func scheduleSeekSafetyFallback(for generation: Int) {
        seekFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self = self, self.seekGeneration == generation else { return }
            self.isSeekInFlight = false
            self.pendingSeekTarget = nil
        }
        seekFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + CustomPlayerMediaItem.seekSafetyTimeout, execute: fallback)
    }

    func seek(to seconds: TimeInterval) {
        guard let player = player else { return }
        let clamped: TimeInterval
        if duration > 0 {
            clamped = min(max(seconds, 0), max(0, duration - 0.2))
        } else {
            clamped = max(seconds, 0)
        }

        seekGeneration += 1
        stallRetryCount = 0
        let gen = seekGeneration
        pendingSeekTarget = clamped
        currentTime = clamped
        isSeekInFlight = true
        updateBufferedFraction(for: clamped)

        scheduleSeekSafetyFallback(for: gen)

        let cmTarget = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance: CMTime
        if let media = currentItem {
            if media.isLocalPlaybackURL {
                tolerance = .zero
            } else if media.isLikelyHLS {
                tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
            } else {
                tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
            }
        } else {
            tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        }

        player.currentItem?.cancelPendingSeeks()
        player.seek(to: cmTarget, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self, self.seekGeneration == gen else { return }
                self.isSeekInFlight = false
                self.pendingSeekTarget = nil
                self.seekFallbackWorkItem?.cancel()
                self.seekFallbackWorkItem = nil
                if finished {
                    if self.wantsPlayback && player.timeControlStatus == .paused {
                        player.playImmediately(atRate: self.currentRate)
                    }
                    self.scheduleStallRecoveryIfNeeded(targetTime: clamped)
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    func seekBy(_ delta: TimeInterval) {
        seek(to: (pendingSeekTarget ?? currentTime) + delta)
    }

    func retryCurrentItem() {
        loadCurrentItem()
    }

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepOption = option
        sleepEndDate = nil

        if case .minutes(let mins) = option, mins > 0 {
            let interval = TimeInterval(mins * 60)
            sleepEndDate = Date().addingTimeInterval(interval)
            sleepTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.wantsPlayback = false
                self.cancelStallRecovery()
                self.player?.pause()
                self.isPlaying = false
                self.sleepOption = .off
                self.sleepEndDate = nil
                self.updateNowPlayingInfo()
                self.notifyState()
            }
        }
        notifyState()
    }

    func pause() {
        guard let player = player, wantsPlayback || player.rate > 0 || isPlaying else { return }
        wantsPlayback = false
        cancelStallRecovery()
        player.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingInfo()
        notifyState()
    }

    func stopIfOwned(by tabID: UUID) {
        guard ownerTabID == tabID else { return }
        stop()
    }

    func stop() {
        saveCurrentProgress()
        let finalTime = pendingSeekTarget ?? currentTime
        let syncCallback = CustomPlayerSettings.shared.syncProgressBack ? onCloseSyncTime : nil
        onCloseSyncTime = nil
        teardownPlayer()
        ownerTabID = nil
        candidates = []
        currentIndex = 0
        currentTime = 0
        duration = 0
        bufferedFraction = 0
        isPlaying = false
        isBuffering = false
        errorMessage = nil
        artworkImage = nil
        setSleepTimer(.off)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        notifyState()
        syncCallback?(finalTime)
    }

    // MARK: - Internals

    private func setupAudioSessionAndRemoteCommands() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {}

        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            if !self.isPlaying { self.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            if self.isPlaying { self.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            self.togglePlayPause()
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            self.seekBy(15)
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            self.seekBy(-15)
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self,
                  self.currentItem != nil,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .noSuchContent }
            self.seek(to: posEvent.positionTime)
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self = self, self.candidates.count > 1 else { return .noSuchContent }
            self.playNextTrack()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self, self.currentItem != nil else { return .noSuchContent }
            self.playPreviousTrack()
            return .success
        }
    }

    private func teardownPlayer() {
        cancelStallRecovery()
        stallRetryCount = 0
        wantsPlayback = false
        seekFallbackWorkItem?.cancel()
        seekFallbackWorkItem = nil
        isSeekInFlight = false
        pendingSeekTarget = nil
        seekGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil

        if let observer = stalledObserver {
            NotificationCenter.default.removeObserver(observer)
            stalledObserver = nil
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
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playerItem = nil
    }

    private func loadCurrentItem() {
        teardownPlayer()
        guard let item = currentItem else {
            notifyState()
            return
        }

        hasAppliedInitialSeek = false
        errorMessage = nil
        currentTime = 0
        duration = item.duration
        bufferedFraction = 0
        isPlaying = false
        isBuffering = true
        artworkImage = nil
        notifyState()
        loadArtwork(for: item)

        let startPlayback: (String?) -> Void = { [weak self] cookieHeader in
            guard let self = self, self.currentItem?.url == item.url else { return }
            self.startAVPlayer(for: item, cookieHeader: cookieHeader)
        }

        if let provider = cookieHeaderProvider, !item.isLocalPlaybackURL {
            provider(item.url) { cookieHeader in
                DispatchQueue.main.async {
                    startPlayback(cookieHeader)
                }
            }
        } else {
            startPlayback(nil)
        }
    }

    func fetchCookieHeader(for url: URL, completion: @escaping (String?) -> Void) {
        let host = url.host?.lowercased() ?? ""
        let isLocal = url.isFileURL || host == "127.0.0.1" || host == "localhost"
        if let provider = cookieHeaderProvider, !isLocal {
            provider(url) { cookieHeader in
                DispatchQueue.main.async {
                    completion(cookieHeader)
                }
            }
        } else {
            completion(nil)
        }
    }

    private func startAVPlayer(for item: CustomPlayerMediaItem, cookieHeader: String?) {
        let headers = item.buildRequestHeaders(cookieHeader: cookieHeader)

        let asset: AVURLAsset
        if item.isLocalPlaybackURL || headers.isEmpty {
            asset = AVURLAsset(url: item.url)
        } else {
            asset = AVURLAsset(url: item.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        let avItem = AVPlayerItem(asset: asset)
        avItem.preferredForwardBufferDuration = CustomPlayerSettings.shared.forwardBufferDuration
        avItem.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        AudioVolumeBoostProcessor.shared.boostMultiplier = volumeBoostMultiplier
        if volumeBoostMultiplier > 1.001 {
            AudioVolumeBoostProcessor.shared.attach(to: avItem)
        }
        let avPlayer = AVPlayer(playerItem: avItem)
        avPlayer.automaticallyWaitsToMinimizeStalling = true

        playerItem = avItem
        player = avPlayer
        wantsPlayback = true

        bindObservers(player: avPlayer, item: avItem, mediaItem: item)
        avPlayer.playImmediately(atRate: currentRate)
        scheduleStallRecoveryIfNeeded(targetTime: 0)
    }

    private func bindObservers(player: AVPlayer, item: AVPlayerItem, mediaItem: CustomPlayerMediaItem) {
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch item.status {
                case .readyToPlay:
                    self.errorMessage = nil
                    self.isBuffering = false
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    } else if dur.isInfinite || mediaItem.isLive {
                        self.duration = 0
                    }
                    self.applyInitialResumeSeekIfNeeded(for: mediaItem)
                    self.isPlaying = player.rate > 0
                    self.updateNowPlayingInfo()
                    self.notifyState()
                case .failed:
                    self.wantsPlayback = false
                    self.cancelStallRecovery()
                    self.isBuffering = false
                    self.isPlaying = false
                    self.errorMessage = item.error?.localizedDescription ?? "音频加载失败，请重试"
                    self.notifyState()
                default:
                    break
                }
            }
        }

        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.isPlaybackBufferEmpty {
                    self.isBuffering = true
                    self.notifyState()
                }
            }
        }

        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if item.isPlaybackLikelyToKeepUp {
                    self.stallRetryCount = 0
                    self.cancelStallRecovery()
                    self.isBuffering = false
                    self.notifyState()
                }
            }
        }

        loadedRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let playhead = self.pendingSeekTarget ?? self.currentTime
                self.updateBufferedFraction(for: playhead)
            }
        }

        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.wantsPlayback, let p = self.player else { return }
            p.playImmediately(atRate: self.currentRate)
            self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime, delay: 2.5)
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let status = player.timeControlStatus
                self.isBuffering = (status == .waitingToPlayAtSpecifiedRate)
                self.isPlaying = (status == .playing)
                if status == .playing {
                    self.stallRetryCount = 0
                    self.cancelStallRecovery()
                } else if status == .waitingToPlayAtSpecifiedRate && self.wantsPlayback {
                    self.scheduleStallRecoveryIfNeeded(targetTime: self.pendingSeekTarget ?? self.currentTime)
                }
                self.updateNowPlayingInfo()
                self.notifyState()
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let sec = time.seconds
            guard sec.isFinite && sec >= 0 else { return }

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

            self.currentTime = sec
            self.notifyProgress()
        }
    }

    private func applyInitialResumeSeekIfNeeded(for mediaItem: CustomPlayerMediaItem) {
        guard !hasAppliedInitialSeek else { return }
        hasAppliedInitialSeek = true
        var resumeTime: TimeInterval = 0
        if mediaItem.initialTime >= 2 {
            resumeTime = mediaItem.initialTime
        } else if CustomPlayerSettings.shared.rememberProgress,
                  let saved = CustomPlayerProgressStore.shared.savedProgress(for: mediaItem.url) {
            resumeTime = saved
        }
        if resumeTime >= 2 && (duration <= 0 || resumeTime < duration - 4) {
            seek(to: resumeTime)
        }
    }

    private func loadArtwork(for item: CustomPlayerMediaItem) {
        guard let posterURL = item.posterURL else { return }
        var request = URLRequest(url: posterURL, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        if let ua = item.userAgent, !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let ref = item.referer, !ref.isEmpty {
            request.setValue(ref, forHTTPHeaderField: "Referer")
        }
        artworkTask = URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let data = data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.currentItem?.url == item.url else { return }
                self.artworkImage = image
                self.updateNowPlayingInfo()
                self.notifyState()
            }
        }
        artworkTask?.resume()
    }

    private func updateNowPlayingInfo() {
        guard let item = currentItem else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.artist ?? (item.pageURL?.host ?? item.url.host ?? "浏览器音频"),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: pendingSeekTarget ?? currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? currentRate : 0.0
        ]
        if let album = item.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func saveCurrentProgress() {
        guard CustomPlayerSettings.shared.rememberProgress, let item = currentItem else { return }
        CustomPlayerProgressStore.shared.saveProgress(pendingSeekTarget ?? currentTime, duration: duration, for: item.url)
    }

    @objc private func handleAppWillResignActive() {
        saveCurrentProgress()
    }

    @objc private func handlePlaybackDidEnd(_ notification: Notification) {
        guard let ended = notification.object as? AVPlayerItem, ended === playerItem else { return }
        if let item = currentItem {
            CustomPlayerProgressStore.shared.saveProgress(0, duration: duration, for: item.url)
        }
        if sleepOption == .endOfTrack {
            setSleepTimer(.off)
            isPlaying = false
            updateNowPlayingInfo()
            notifyState()
            return
        }
        if candidates.count > 1 && currentIndex < candidates.count - 1 {
            playNextTrack()
        } else {
            isPlaying = false
            updateNowPlayingInfo()
            notifyState()
        }
    }

    private func notifyState() {
        NotificationCenter.default.post(name: Self.didUpdateStateNotification, object: nil)
    }

    private func notifyProgress() {
        NotificationCenter.default.post(name: Self.didUpdateProgressNotification, object: nil)
    }
}

final class CustomMiniAudioBarView: UIVisualEffectView, UIGestureRecognizerDelegate {
    var onTapExpand: (() -> Void)?
    var onTapClose: (() -> Void)?
    var onDragStateChanged: ((UIPanGestureRecognizer) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private let artworkView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let back15Button = UIButton(type: .system)
    private let playPauseButton = UIButton(type: .system)
    private let forward15Button = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private let slider = CustomPlayerSlider()
    private let elapsedLabel = UILabel()
    private let remainingLabel = UILabel()
    private var isScrubbing = false
    private var activeTabID: UUID?

    func setActiveTabID(_ tabID: UUID?) {
        activeTabID = tabID
        syncState()
    }

    func playAppearAnimation() {
        guard !isHidden else { return }
        layer.removeAllAnimations()
        alpha = 0
        transform = CGAffineTransform(translationX: 0, y: 20).scaledBy(x: 0.94, y: 0.94)
        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.35, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = 1
            self.transform = .identity
        }
    }

    init() {
        super.init(effect: UIBlurEffect(style: .systemChromeMaterialLight))
        layer.cornerRadius = 20
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.black.withAlphaComponent(0.10).cgColor
        clipsToBounds = true
        isHidden = true

        setupUI()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syncState),
            name: AudioPlaybackManager.didUpdateStateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syncProgress),
            name: AudioPlaybackManager.didUpdateProgressNotification,
            object: nil
        )
        syncState()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupUI() {
        artworkView.translatesAutoresizingMaskIntoConstraints = false
        artworkView.contentMode = .scaleAspectFill
        artworkView.backgroundColor = UIColor.black.withAlphaComponent(0.06)
        artworkView.layer.cornerRadius = 10
        artworkView.layer.cornerCurve = .continuous
        artworkView.clipsToBounds = true
        artworkView.tintColor = UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        artworkView.image = UIImage(systemName: "waveform")

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 1

        back15Button.translatesAutoresizingMaskIntoConstraints = false
        back15Button.setImage(
            UIImage(systemName: "gobackward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
            for: .normal
        )
        back15Button.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
            AudioPlaybackManager.shared.seekBy(-15)
        }, for: .touchUpInside)

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
            AudioPlaybackManager.shared.togglePlayPause()
        }, for: .touchUpInside)

        forward15Button.translatesAutoresizingMaskIntoConstraints = false
        forward15Button.setImage(
            UIImage(systemName: "goforward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
            for: .normal
        )
        forward15Button.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
            AudioPlaybackManager.shared.seekBy(15)
        }, for: .touchUpInside)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)),
            for: .normal
        )
        closeButton.addAction(UIAction { [weak self] _ in
            AudioPlaybackManager.shared.stop()
            self?.onTapClose?()
        }, for: .touchUpInside)

        let controlsStack = UIStackView(arrangedSubviews: [back15Button, playPauseButton, forward15Button, closeButton])
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.axis = .horizontal
        controlsStack.alignment = .center
        controlsStack.spacing = 2

        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false
        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        elapsedLabel.text = "00:00"
        elapsedLabel.textAlignment = .left
        elapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        elapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        remainingLabel.translatesAutoresizingMaskIntoConstraints = false
        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        remainingLabel.text = "00:00"
        remainingLabel.textAlignment = .right
        remainingLabel.setContentHuggingPriority(.required, for: .horizontal)
        remainingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.showsPreviewPill = false
        slider.onScrubBegan = { [weak self] in
            self?.isScrubbing = true
        }
        slider.onScrubChanged = { [weak self] value in
            guard let self = self else { return }
            let dur = AudioPlaybackManager.shared.duration
            guard dur > 0 else { return }
            let target = TimeInterval(value) * dur
            self.elapsedLabel.text = CustomPlayerMediaItem.formatTime(target)
            self.remainingLabel.text = "-\(CustomPlayerMediaItem.formatTime(max(0, dur - target)))"
        }
        slider.onScrubEnded = { [weak self] value in
            guard let self = self else { return }
            self.isScrubbing = false
            let dur = AudioPlaybackManager.shared.duration
            if dur > 0 {
                AudioPlaybackManager.shared.seek(to: TimeInterval(value) * dur)
            }
        }

        let progressRow = UIStackView(arrangedSubviews: [elapsedLabel, slider, remainingLabel])
        progressRow.translatesAutoresizingMaskIntoConstraints = false
        progressRow.axis = .horizontal
        progressRow.alignment = .center
        progressRow.spacing = 8

        contentView.addSubview(artworkView)
        contentView.addSubview(textStack)
        contentView.addSubview(controlsStack)
        contentView.addSubview(progressRow)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBarTap))
        tap.delegate = self
        contentView.addGestureRecognizer(tap)

        let dragPan = UIPanGestureRecognizer(target: self, action: #selector(handleBarPan(_:)))
        dragPan.maximumNumberOfTouches = 1
        dragPan.delegate = self
        contentView.addGestureRecognizer(dragPan)
        tap.require(toFail: dragPan)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 84),

            artworkView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            artworkView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            artworkView.widthAnchor.constraint(equalToConstant: 36),
            artworkView.heightAnchor.constraint(equalToConstant: 36),

            textStack.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 9),
            textStack.centerYAnchor.constraint(equalTo: artworkView.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: controlsStack.leadingAnchor, constant: -6),

            controlsStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
            controlsStack.centerYAnchor.constraint(equalTo: artworkView.centerYAnchor),

            back15Button.widthAnchor.constraint(equalToConstant: 30),
            back15Button.heightAnchor.constraint(equalToConstant: 32),
            playPauseButton.widthAnchor.constraint(equalToConstant: 34),
            playPauseButton.heightAnchor.constraint(equalToConstant: 34),
            forward15Button.widthAnchor.constraint(equalToConstant: 30),
            forward15Button.heightAnchor.constraint(equalToConstant: 32),
            closeButton.widthAnchor.constraint(equalToConstant: 28),
            closeButton.heightAnchor.constraint(equalToConstant: 32),

            progressRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            progressRow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            progressRow.topAnchor.constraint(equalTo: artworkView.bottomAnchor, constant: 6),
            progressRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),

            slider.heightAnchor.constraint(equalToConstant: 24),
            elapsedLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 34),
            remainingLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38)
        ])
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let touched = touch.view,
           touched is UIControl || touched.isDescendant(of: slider) {
            return false
        }
        return true
    }

    @objc private func handleBarTap() {
        onTapExpand?()
    }

    @objc private func handleBarPan(_ gesture: UIPanGestureRecognizer) {
        onDragStateChanged?(gesture)
    }

    @objc private func syncState() {
        let mgr = AudioPlaybackManager.shared
        guard let item = mgr.currentItem,
              let ownerID = mgr.ownerTabID,
              let activeID = activeTabID,
              ownerID == activeID else {
            let wasVisible = !isHidden
            isHidden = true
            if wasVisible {
                onVisibilityChanged?(false)
            }
            return
        }
        let wasHidden = isHidden
        isHidden = false
        if wasHidden {
            onVisibilityChanged?(true)
        }
        let isDark = item.prefersDarkAudioTheme
        overrideUserInterfaceStyle = isDark ? .dark : .light
        effect = UIBlurEffect(style: isDark ? .systemChromeMaterialDark : .systemChromeMaterialLight)
        layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.16) : UIColor.black.withAlphaComponent(0.10)).cgColor
        let primary = isDark ? UIColor.white : UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        let secondary = isDark ? UIColor.white.withAlphaComponent(0.68) : UIColor.black.withAlphaComponent(0.56)
        titleLabel.textColor = primary
        subtitleLabel.textColor = secondary
        artworkView.tintColor = primary
        artworkView.backgroundColor = isDark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.06)
        back15Button.tintColor = primary
        playPauseButton.tintColor = primary
        forward15Button.tintColor = primary
        closeButton.tintColor = secondary
        elapsedLabel.textColor = primary.withAlphaComponent(0.84)
        remainingLabel.textColor = secondary
        slider.applyTheme(isDark: isDark)

        titleLabel.text = item.title
        subtitleLabel.text = item.metadataSubtitle
        if let img = mgr.artworkImage {
            artworkView.image = img
            artworkView.contentMode = .scaleAspectFill
        } else {
            artworkView.image = UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
            artworkView.contentMode = .center
        }
        let icon = mgr.isPlaying ? "pause.fill" : "play.fill"
        playPauseButton.setImage(
            UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold)),
            for: .normal
        )
        syncProgress()
    }

    @objc private func syncProgress() {
        guard !isScrubbing else { return }
        let mgr = AudioPlaybackManager.shared
        slider.bufferedValue = mgr.bufferedFraction
        if mgr.duration > 0 {
            slider.value = Float(min(max(mgr.currentTime / mgr.duration, 0), 1))
            elapsedLabel.text = CustomPlayerMediaItem.formatTime(mgr.currentTime)
            remainingLabel.text = "-\(CustomPlayerMediaItem.formatTime(max(0, mgr.duration - mgr.currentTime)))"
        } else {
            slider.value = 0
            elapsedLabel.text = CustomPlayerMediaItem.formatTime(mgr.currentTime)
            remainingLabel.text = mgr.currentItem?.isLive == true ? "直播" : "--:--"
        }
    }
}

final class CustomAudioPlayerViewController: UIViewController {
    var onSwitchToVideoMode: ((CustomPlayerMediaItem, [CustomPlayerMediaItem]) -> Void)?

    private let backdropGradient = CAGradientLayer()
    private let backdropImageView = UIImageView()
    private let backdropBlurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialLight))
    private let vignetteLayer = CAGradientLayer()

    private let grabberView = UIView()
    private let minGlass = PlayerGlassCapsuleView()
    private let minimizeButton = UIButton(type: .system)
    private let headerBadge = PlayerGlassCapsuleView()
    private let headerBadgeLabel = UILabel()
    private let closeGlass = PlayerGlassCapsuleView()
    private let closeButton = UIButton(type: .system)

    private let artworkContainer = UIView()
    private let artworkInnerClip = UIView()
    private let artworkGradient = CAGradientLayer()
    private let artworkImageView = UIImageView()
    private let defaultArtworkIcon = UIImageView()

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let formatPill = PlayerGlassCapsuleView()
    private let formatLabel = UILabel()

    private let slider = CustomPlayerSlider()
    private let elapsedLabel = UILabel()
    private let remainingLabel = UILabel()

    private let prevButton = UIButton(type: .system)
    private let playPauseButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)

    private let utilityBar = PlayerGlassCapsuleView()
    private let speedButton = UIButton(type: .system)
    private let volumeBoostButton = UIButton(type: .system)
    private let sleepButton = UIButton(type: .system)
    private let listButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)

    private let errorBanner = PlayerGlassCapsuleView()
    private let errorLabel = UILabel()

    private var isScrubbing = false
    private var isDarkTheme = false
    private var hasAppliedTheme = false
    private let metadataRow = UIStackView()
    private let availableRates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if #available(iOS 16.0, *), let sheet = sheetPresentationController {
            let compactID = UISheetPresentationController.Detent.Identifier("compactAudio")
            let compactDetent = UISheetPresentationController.Detent.custom(identifier: compactID) { context in
                min(430, context.maximumDetentValue * 0.65)
            }
            sheet.detents = [compactDetent]
            sheet.selectedDetentIdentifier = compactID
            sheet.prefersGrabberVisible = false
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            sheet.preferredCornerRadius = 28
        } else if #available(iOS 15.0, *), let sheet = sheetPresentationController {
            sheet.detents = [.medium()]
            sheet.prefersGrabberVisible = false
            sheet.preferredCornerRadius = 28
        }
    }

    required init?(coder: NSCoder) { nil }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        isDarkTheme ? .lightContent : .darkContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupBackdrop()
        setupHeader()
        setupArtwork()
        setupMetadata()
        setupProgress()
        setupTransport()
        setupUtilities()
        applyTheme(isDark: AudioPlaybackManager.shared.currentItem?.prefersDarkAudioTheme ?? false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syncState),
            name: AudioPlaybackManager.didUpdateStateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syncProgress),
            name: AudioPlaybackManager.didUpdateProgressNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingsUpdated),
            name: CustomPlayerSettings.didUpdateNotification,
            object: nil
        )
        syncState()
    }

    @objc private func handleSettingsUpdated() {
        rebuildAudioMenus()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdropGradient.frame = view.bounds
        vignetteLayer.frame = view.bounds
        artworkGradient.frame = artworkContainer.bounds
    }

    private func setupBackdrop() {
        backdropGradient.colors = [
            UIColor(red: 0.14, green: 0.22, blue: 0.36, alpha: 1.0).cgColor,
            UIColor(red: 0.09, green: 0.10, blue: 0.16, alpha: 1.0).cgColor,
            UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0).cgColor
        ]
        backdropGradient.startPoint = CGPoint(x: 0.1, y: 0.0)
        backdropGradient.endPoint = CGPoint(x: 0.9, y: 1.0)
        view.layer.addSublayer(backdropGradient)

        backdropImageView.translatesAutoresizingMaskIntoConstraints = false
        backdropImageView.contentMode = .scaleAspectFill
        backdropImageView.alpha = 0.55
        backdropImageView.clipsToBounds = true
        view.addSubview(backdropImageView)

        backdropBlurView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backdropBlurView)

        vignetteLayer.colors = [
            UIColor.black.withAlphaComponent(0.18).cgColor,
            UIColor.black.withAlphaComponent(0.32).cgColor,
            UIColor.black.withAlphaComponent(0.72).cgColor
        ]
        vignetteLayer.locations = [0.0, 0.45, 1.0]
        view.layer.addSublayer(vignetteLayer)

        NSLayoutConstraint.activate([
            backdropImageView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            backdropBlurView.topAnchor.constraint(equalTo: view.topAnchor),
            backdropBlurView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdropBlurView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdropBlurView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func setupHeader() {
        grabberView.translatesAutoresizingMaskIntoConstraints = false
        grabberView.backgroundColor = UIColor.black.withAlphaComponent(0.18)
        grabberView.layer.cornerRadius = 2.5
        view.addSubview(grabberView)

        minGlass.translatesAutoresizingMaskIntoConstraints = false
        minimizeButton.translatesAutoresizingMaskIntoConstraints = false
        minimizeButton.tintColor = .white
        minimizeButton.setImage(
            UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)),
            for: .normal
        )
        minimizeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)
        minGlass.contentView.addSubview(minimizeButton)

        headerBadge.translatesAutoresizingMaskIntoConstraints = false
        headerBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBadgeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerBadgeLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        headerBadgeLabel.text = "♫  音频模式"
        headerBadge.contentView.addSubview(headerBadgeLabel)

        closeGlass.translatesAutoresizingMaskIntoConstraints = false
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.tintColor = .white
        closeButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)),
            for: .normal
        )
        closeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)
        closeGlass.contentView.addSubview(closeButton)

        view.addSubview(minGlass)
        view.addSubview(headerBadge)
        view.addSubview(closeGlass)

        NSLayoutConstraint.activate([
            grabberView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            grabberView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            grabberView.widthAnchor.constraint(equalToConstant: 40),
            grabberView.heightAnchor.constraint(equalToConstant: 5),

            minGlass.topAnchor.constraint(equalTo: grabberView.bottomAnchor, constant: 14),
            minGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            minGlass.widthAnchor.constraint(equalToConstant: 36),
            minGlass.heightAnchor.constraint(equalToConstant: 36),
            minimizeButton.topAnchor.constraint(equalTo: minGlass.contentView.topAnchor),
            minimizeButton.bottomAnchor.constraint(equalTo: minGlass.contentView.bottomAnchor),
            minimizeButton.leadingAnchor.constraint(equalTo: minGlass.contentView.leadingAnchor),
            minimizeButton.trailingAnchor.constraint(equalTo: minGlass.contentView.trailingAnchor),

            headerBadge.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            headerBadge.centerYAnchor.constraint(equalTo: minGlass.centerYAnchor),
            headerBadge.heightAnchor.constraint(equalToConstant: 30),
            headerBadgeLabel.leadingAnchor.constraint(equalTo: headerBadge.contentView.leadingAnchor, constant: 14),
            headerBadgeLabel.trailingAnchor.constraint(equalTo: headerBadge.contentView.trailingAnchor, constant: -14),
            headerBadgeLabel.centerYAnchor.constraint(equalTo: headerBadge.contentView.centerYAnchor),

            closeGlass.centerYAnchor.constraint(equalTo: minGlass.centerYAnchor),
            closeGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            closeGlass.widthAnchor.constraint(equalToConstant: 36),
            closeGlass.heightAnchor.constraint(equalToConstant: 36),
            closeButton.topAnchor.constraint(equalTo: closeGlass.contentView.topAnchor),
            closeButton.bottomAnchor.constraint(equalTo: closeGlass.contentView.bottomAnchor),
            closeButton.leadingAnchor.constraint(equalTo: closeGlass.contentView.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: closeGlass.contentView.trailingAnchor)
        ])
    }

    private func setupArtwork() {
        artworkContainer.translatesAutoresizingMaskIntoConstraints = false
        artworkContainer.layer.cornerRadius = 16
        artworkContainer.layer.cornerCurve = .continuous
        artworkContainer.layer.shadowColor = UIColor.black.cgColor
        artworkContainer.layer.shadowOpacity = 0.22
        artworkContainer.layer.shadowRadius = 14
        artworkContainer.layer.shadowOffset = CGSize(width: 0, height: 8)

        let innerClip = artworkInnerClip
        innerClip.translatesAutoresizingMaskIntoConstraints = false
        innerClip.layer.cornerRadius = 16
        innerClip.layer.cornerCurve = .continuous
        innerClip.clipsToBounds = true
        innerClip.layer.borderWidth = 0.5
        innerClip.layer.borderColor = UIColor.black.withAlphaComponent(0.08).cgColor

        artworkGradient.colors = [
            UIColor(red: 0.87, green: 0.90, blue: 0.96, alpha: 1.0).cgColor,
            UIColor(red: 0.78, green: 0.83, blue: 0.92, alpha: 1.0).cgColor
        ]
        artworkGradient.startPoint = CGPoint(x: 0, y: 0)
        artworkGradient.endPoint = CGPoint(x: 1, y: 1)
        innerClip.layer.addSublayer(artworkGradient)

        defaultArtworkIcon.translatesAutoresizingMaskIntoConstraints = false
        defaultArtworkIcon.image = UIImage(
            systemName: "waveform",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .medium)
        )
        defaultArtworkIcon.contentMode = .scaleAspectFit

        artworkImageView.translatesAutoresizingMaskIntoConstraints = false
        artworkImageView.contentMode = .scaleAspectFill
        artworkImageView.clipsToBounds = true

        innerClip.addSubview(defaultArtworkIcon)
        innerClip.addSubview(artworkImageView)
        artworkContainer.addSubview(innerClip)

        NSLayoutConstraint.activate([
            artworkContainer.widthAnchor.constraint(equalToConstant: 72),
            artworkContainer.heightAnchor.constraint(equalToConstant: 72),

            innerClip.topAnchor.constraint(equalTo: artworkContainer.topAnchor),
            innerClip.bottomAnchor.constraint(equalTo: artworkContainer.bottomAnchor),
            innerClip.leadingAnchor.constraint(equalTo: artworkContainer.leadingAnchor),
            innerClip.trailingAnchor.constraint(equalTo: artworkContainer.trailingAnchor),

            defaultArtworkIcon.centerXAnchor.constraint(equalTo: innerClip.centerXAnchor),
            defaultArtworkIcon.centerYAnchor.constraint(equalTo: innerClip.centerYAnchor),

            artworkImageView.topAnchor.constraint(equalTo: innerClip.topAnchor),
            artworkImageView.bottomAnchor.constraint(equalTo: innerClip.bottomAnchor),
            artworkImageView.leadingAnchor.constraint(equalTo: innerClip.leadingAnchor),
            artworkImageView.trailingAnchor.constraint(equalTo: innerClip.trailingAnchor)
        ])
    }

    private func setupMetadata() {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 17.5, weight: .bold)
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail

        formatPill.translatesAutoresizingMaskIntoConstraints = false
        formatLabel.translatesAutoresizingMaskIntoConstraints = false
        formatLabel.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        formatPill.contentView.addSubview(formatLabel)

        let subtitleRow = UIStackView(arrangedSubviews: [subtitleLabel, formatPill, UIView()])
        subtitleRow.axis = .horizontal
        subtitleRow.alignment = .center
        subtitleRow.spacing = 8

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleRow])
        textStack.axis = .vertical
        textStack.spacing = 6

        metadataRow.translatesAutoresizingMaskIntoConstraints = false
        metadataRow.axis = .horizontal
        metadataRow.alignment = .center
        metadataRow.spacing = 14
        metadataRow.addArrangedSubview(artworkContainer)
        metadataRow.addArrangedSubview(textStack)
        view.addSubview(metadataRow)

        errorBanner.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.textColor = .systemOrange
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 2
        errorBanner.contentView.addSubview(errorLabel)
        view.addSubview(errorBanner)

        NSLayoutConstraint.activate([
            metadataRow.topAnchor.constraint(equalTo: headerBadge.bottomAnchor, constant: 18),
            metadataRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            metadataRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),

            formatPill.heightAnchor.constraint(equalToConstant: 20),
            formatLabel.leadingAnchor.constraint(equalTo: formatPill.contentView.leadingAnchor, constant: 8),
            formatLabel.trailingAnchor.constraint(equalTo: formatPill.contentView.trailingAnchor, constant: -8),
            formatLabel.centerYAnchor.constraint(equalTo: formatPill.contentView.centerYAnchor),

            errorBanner.topAnchor.constraint(equalTo: metadataRow.bottomAnchor, constant: 8),
            errorBanner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorBanner.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            errorLabel.topAnchor.constraint(equalTo: errorBanner.contentView.topAnchor, constant: 5),
            errorLabel.bottomAnchor.constraint(equalTo: errorBanner.contentView.bottomAnchor, constant: -5),
            errorLabel.leadingAnchor.constraint(equalTo: errorBanner.contentView.leadingAnchor, constant: 12),
            errorLabel.trailingAnchor.constraint(equalTo: errorBanner.contentView.trailingAnchor, constant: -12)
        ])
    }

    private func setupProgress() {
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.onScrubBegan = { [weak self] in
            self?.isScrubbing = true
        }
        slider.onScrubChanged = { [weak self] value in
            guard let self = self else { return }
            let dur = AudioPlaybackManager.shared.duration
            guard dur > 0 else { return }
            let target = TimeInterval(value) * dur
            self.elapsedLabel.text = CustomPlayerMediaItem.formatTime(target)
            self.remainingLabel.text = "-\(CustomPlayerMediaItem.formatTime(max(0, dur - target)))"
            self.slider.previewText = CustomPlayerMediaItem.formatTime(target)
        }
        slider.onScrubEnded = { [weak self] value in
            guard let self = self else { return }
            self.isScrubbing = false
            let dur = AudioPlaybackManager.shared.duration
            if dur > 0 {
                AudioPlaybackManager.shared.seek(to: TimeInterval(value) * dur)
            }
        }

        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false
        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        elapsedLabel.text = "00:00"

        remainingLabel.translatesAutoresizingMaskIntoConstraints = false
        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        remainingLabel.text = "00:00"
        remainingLabel.textAlignment = .right

        let timeRow = UIStackView(arrangedSubviews: [elapsedLabel, UIView(), remainingLabel])
        timeRow.translatesAutoresizingMaskIntoConstraints = false
        timeRow.axis = .horizontal

        view.addSubview(slider)
        view.addSubview(timeRow)

        NSLayoutConstraint.activate([
            slider.topAnchor.constraint(equalTo: metadataRow.bottomAnchor, constant: 24),
            slider.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            slider.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            slider.heightAnchor.constraint(equalToConstant: 26),

            timeRow.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 2),
            timeRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            timeRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)
        ])
    }

    private func setupTransport() {
        prevButton.translatesAutoresizingMaskIntoConstraints = false
        prevButton.setImage(
            UIImage(systemName: "gobackward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)),
            for: .normal
        )
        prevButton.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
            if AudioPlaybackManager.shared.candidates.count > 1 {
                AudioPlaybackManager.shared.playPreviousTrack()
            } else {
                AudioPlaybackManager.shared.seekBy(-15)
            }
        }, for: .touchUpInside)

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.layer.cornerRadius = 30
        playPauseButton.layer.shadowColor = UIColor.black.cgColor
        playPauseButton.layer.shadowOpacity = 0.22
        playPauseButton.layer.shadowRadius = 12
        playPauseButton.layer.shadowOffset = CGSize(width: 0, height: 6)
        playPauseButton.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.7)
            AudioPlaybackManager.shared.togglePlayPause()
        }, for: .touchUpInside)

        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.hidesWhenStopped = true

        nextButton.translatesAutoresizingMaskIntoConstraints = false
        nextButton.setImage(
            UIImage(systemName: "goforward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium)),
            for: .normal
        )
        nextButton.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
            if AudioPlaybackManager.shared.candidates.count > 1 {
                AudioPlaybackManager.shared.playNextTrack()
            } else {
                AudioPlaybackManager.shared.seekBy(15)
            }
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [prevButton, playPauseButton, nextButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 32
        view.addSubview(stack)
        playPauseButton.addSubview(loadingIndicator)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: elapsedLabel.bottomAnchor, constant: 18),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -72),

            prevButton.widthAnchor.constraint(equalToConstant: 48),
            prevButton.heightAnchor.constraint(equalToConstant: 48),
            playPauseButton.widthAnchor.constraint(equalToConstant: 60),
            playPauseButton.heightAnchor.constraint(equalToConstant: 60),
            nextButton.widthAnchor.constraint(equalToConstant: 48),
            nextButton.heightAnchor.constraint(equalToConstant: 48),

            loadingIndicator.centerXAnchor.constraint(equalTo: playPauseButton.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: playPauseButton.centerYAnchor)
        ])
    }

    private func setupUtilities() {
        let bar = utilityBar
        bar.translatesAutoresizingMaskIntoConstraints = false

        speedButton.translatesAutoresizingMaskIntoConstraints = false
        speedButton.setTitle("1.0×", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        speedButton.showsMenuAsPrimaryAction = true

        volumeBoostButton.translatesAutoresizingMaskIntoConstraints = false
        volumeBoostButton.setTitle("1×", for: .normal)
        volumeBoostButton.setTitleColor(.white, for: .normal)
        volumeBoostButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        volumeBoostButton.setImage(
            UIImage(systemName: "speaker.wave.2.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)),
            for: .normal
        )
        volumeBoostButton.semanticContentAttribute = .forceLeftToRight
        volumeBoostButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: -3, bottom: 0, right: 3)
        volumeBoostButton.showsMenuAsPrimaryAction = true

        sleepButton.translatesAutoresizingMaskIntoConstraints = false
        sleepButton.tintColor = .white
        sleepButton.setImage(
            UIImage(systemName: "moon.zzz", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        sleepButton.showsMenuAsPrimaryAction = true

        listButton.translatesAutoresizingMaskIntoConstraints = false
        listButton.tintColor = .white
        listButton.setImage(
            UIImage(systemName: "list.bullet", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        listButton.showsMenuAsPrimaryAction = true

        moreButton.translatesAutoresizingMaskIntoConstraints = false
        moreButton.tintColor = .white
        moreButton.setImage(
            UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        moreButton.showsMenuAsPrimaryAction = true

        let stack = UIStackView(arrangedSubviews: [speedButton, volumeBoostButton, sleepButton, listButton, moreButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .center
        bar.contentView.addSubview(stack)
        view.addSubview(bar)

        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            bar.heightAnchor.constraint(equalToConstant: 46),

            stack.topAnchor.constraint(equalTo: bar.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -8)
        ])
    }

    private func applyTheme(isDark: Bool) {
        if hasAppliedTheme && isDarkTheme == isDark {
            return
        }
        hasAppliedTheme = true
        isDarkTheme = isDark
        overrideUserInterfaceStyle = isDark ? .dark : .light
        setNeedsStatusBarAppearanceUpdate()

        let primaryInk = isDark ? UIColor.white : UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        let secondaryInk = isDark ? UIColor.white.withAlphaComponent(0.68) : UIColor.black.withAlphaComponent(0.56)

        view.backgroundColor = isDark
            ? UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
            : UIColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)

        backdropGradient.colors = isDark
            ? [
                UIColor(red: 0.14, green: 0.22, blue: 0.36, alpha: 1.0).cgColor,
                UIColor(red: 0.09, green: 0.10, blue: 0.16, alpha: 1.0).cgColor,
                UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0).cgColor
            ]
            : [
                UIColor(red: 0.97, green: 0.98, blue: 1.0, alpha: 1.0).cgColor,
                UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0).cgColor,
                UIColor(red: 0.90, green: 0.92, blue: 0.96, alpha: 1.0).cgColor
            ]

        backdropBlurView.effect = UIBlurEffect(style: isDark ? .systemChromeMaterialDark : .systemChromeMaterialLight)
        backdropImageView.alpha = isDark ? 0.55 : 0.26
        vignetteLayer.colors = isDark
            ? [
                UIColor.black.withAlphaComponent(0.18).cgColor,
                UIColor.black.withAlphaComponent(0.32).cgColor,
                UIColor.black.withAlphaComponent(0.72).cgColor
            ]
            : [
                UIColor.white.withAlphaComponent(0.28).cgColor,
                UIColor.white.withAlphaComponent(0.46).cgColor,
                UIColor.white.withAlphaComponent(0.84).cgColor
            ]

        grabberView.backgroundColor = isDark
            ? UIColor.white.withAlphaComponent(0.32)
            : UIColor.black.withAlphaComponent(0.18)

        for glass in [minGlass, headerBadge, closeGlass, formatPill, errorBanner, utilityBar] {
            glass.applyTheme(isDark: isDark)
        }

        minimizeButton.tintColor = primaryInk
        closeButton.tintColor = primaryInk
        headerBadgeLabel.textColor = isDark ? UIColor.white.withAlphaComponent(0.92) : primaryInk

        artworkContainer.layer.shadowOpacity = isDark ? 0.52 : 0.20
        artworkInnerClip.layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.18) : UIColor.black.withAlphaComponent(0.08)).cgColor
        artworkGradient.colors = isDark
            ? [
                UIColor(red: 0.24, green: 0.44, blue: 0.72, alpha: 1.0).cgColor,
                UIColor(red: 0.14, green: 0.17, blue: 0.30, alpha: 1.0).cgColor
            ]
            : [
                UIColor(red: 0.87, green: 0.90, blue: 0.96, alpha: 1.0).cgColor,
                UIColor(red: 0.78, green: 0.83, blue: 0.92, alpha: 1.0).cgColor
            ]
        defaultArtworkIcon.tintColor = isDark
            ? UIColor.white.withAlphaComponent(0.82)
            : UIColor(red: 0.20, green: 0.24, blue: 0.34, alpha: 0.78)

        titleLabel.textColor = primaryInk
        subtitleLabel.textColor = secondaryInk
        formatLabel.textColor = isDark ? UIColor.white.withAlphaComponent(0.9) : primaryInk
        errorLabel.textColor = primaryInk

        slider.applyTheme(isDark: isDark)
        elapsedLabel.textColor = isDark ? UIColor.white.withAlphaComponent(0.84) : primaryInk.withAlphaComponent(0.82)
        remainingLabel.textColor = secondaryInk

        prevButton.tintColor = primaryInk
        nextButton.tintColor = primaryInk

        if isDark {
            playPauseButton.backgroundColor = UIColor(red: 0.22, green: 0.24, blue: 0.29, alpha: 0.78)
            playPauseButton.layer.borderWidth = 0.5
            playPauseButton.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
            playPauseButton.tintColor = .white
            loadingIndicator.color = .white
        } else {
            playPauseButton.backgroundColor = UIColor(red: 0.20, green: 0.22, blue: 0.26, alpha: 0.80)
            playPauseButton.layer.borderWidth = 0.5
            playPauseButton.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
            playPauseButton.tintColor = .white
            loadingIndicator.color = .white
        }

        speedButton.setTitleColor(primaryInk, for: .normal)
        applyVolumeBoostButtonAppearance(primaryInk: primaryInk)
        listButton.tintColor = primaryInk
        moreButton.tintColor = primaryInk
        sleepButton.tintColor = (AudioPlaybackManager.shared.sleepOption == .off) ? secondaryInk : primaryInk
    }

    private func applyVolumeBoostButtonAppearance(primaryInk: UIColor) {
        let mult = AudioPlaybackManager.shared.volumeBoostMultiplier
        volumeBoostButton.setTitle(AudioVolumeBoostProcessor.formatMultiplier(mult), for: .normal)
        volumeBoostButton.tintColor = primaryInk
        volumeBoostButton.setTitleColor(primaryInk, for: .normal)
    }

    @objc private func syncState() {
        let mgr = AudioPlaybackManager.shared
        guard let item = mgr.currentItem else {
            return
        }

        applyTheme(isDark: item.prefersDarkAudioTheme)

        titleLabel.text = item.title
        subtitleLabel.text = item.artist ?? (item.pageURL?.host ?? item.url.host ?? "网页音频").replacingOccurrences(of: "www.", with: "")
        formatLabel.text = item.formatBadgeText
        headerBadgeLabel.text = "♫  音频模式"

        if let img = mgr.artworkImage {
            artworkImageView.image = img
            artworkImageView.isHidden = false
            defaultArtworkIcon.isHidden = true
            backdropImageView.image = img
            backdropImageView.isHidden = false
        } else {
            artworkImageView.isHidden = true
            defaultArtworkIcon.isHidden = false
            backdropImageView.isHidden = true
        }

        let targetScale: CGFloat = mgr.isPlaying ? 1.0 : 0.93
        UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.25, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.artworkContainer.transform = CGAffineTransform(scaleX: targetScale, y: targetScale)
        }

        if mgr.isBuffering && !mgr.isPlaying {
            playPauseButton.setImage(nil, for: .normal)
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
            let symbol = mgr.isPlaying ? "pause.fill" : "play.fill"
            playPauseButton.setImage(
                UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .bold)),
                for: .normal
            )
        }

        let historyList = mgr.sessionHistory
        let hasHistory = !historyList.isEmpty
        let hasMultiple = historyList.count > 1
        prevButton.setImage(
            UIImage(systemName: hasMultiple ? "backward.end.fill" : "gobackward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: hasMultiple ? 24 : 28, weight: .medium)),
            for: .normal
        )
        nextButton.setImage(
            UIImage(systemName: hasMultiple ? "forward.end.fill" : "goforward.15", withConfiguration: UIImage.SymbolConfiguration(pointSize: hasMultiple ? 24 : 28, weight: .medium)),
            for: .normal
        )
        listButton.alpha = hasHistory ? 1.0 : 0.35
        listButton.isEnabled = hasHistory

        let primaryInk = isDarkTheme ? UIColor.white : UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        let secondaryInk = isDarkTheme ? UIColor.white.withAlphaComponent(0.75) : UIColor.black.withAlphaComponent(0.56)
        let rate = mgr.currentRate
        let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
        speedButton.setTitle(formatted, for: .normal)
        speedButton.setTitleColor(primaryInk, for: .normal)
        applyVolumeBoostButtonAppearance(primaryInk: primaryInk)

        sleepButton.tintColor = (mgr.sleepOption == .off) ? secondaryInk : primaryInk

        rebuildAudioMenus()

        if let err = mgr.errorMessage, !err.isEmpty {
            errorLabel.text = err
            errorBanner.isHidden = false
        } else {
            errorBanner.isHidden = true
        }

        syncProgress()
    }

    @objc private func syncProgress() {
        guard !isScrubbing else { return }
        let mgr = AudioPlaybackManager.shared
        slider.bufferedValue = mgr.bufferedFraction
        if mgr.duration > 0 {
            slider.value = Float(min(max(mgr.currentTime / mgr.duration, 0), 1))
            elapsedLabel.text = CustomPlayerMediaItem.formatTime(mgr.currentTime)
            remainingLabel.text = "-\(CustomPlayerMediaItem.formatTime(max(0, mgr.duration - mgr.currentTime)))"
        } else {
            slider.value = 0
            elapsedLabel.text = CustomPlayerMediaItem.formatTime(mgr.currentTime)
            remainingLabel.text = mgr.currentItem?.isLive == true ? "直播" : "--:--"
        }
    }

    private func rebuildAudioMenus() {
        let mgr = AudioPlaybackManager.shared

        let speedActions = availableRates.map { rate -> UIAction in
            let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
            return UIAction(title: formatted, state: abs(rate - mgr.currentRate) < 0.01 ? .on : .off) { _ in
                mgr.setRate(rate)
            }
        }
        speedButton.menu = UIMenu(title: "播放倍速", children: speedActions)

        let boostActions = AudioVolumeBoostProcessor.presetMultipliers.map { mult -> UIAction in
            let title = "\(AudioVolumeBoostProcessor.formatMultiplier(mult)) \(mult <= 1.0 ? "原声" : "放大")"
            let subtitle = AudioVolumeBoostProcessor.decibelString(for: mult)
            return UIAction(
                title: title,
                subtitle: subtitle,
                state: abs(mult - mgr.volumeBoostMultiplier) < 0.05 ? .on : .off
            ) { _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
                mgr.setVolumeBoostMultiplier(mult)
            }
        }
        volumeBoostButton.menu = UIMenu(title: "音量突破放大", children: boostActions)

        let sleepActions = [
            UIAction(title: "关闭定时", state: mgr.sleepOption == .off ? .on : .off) { _ in mgr.setSleepTimer(.off) },
            UIAction(title: "15 分钟后停止", state: mgr.sleepOption == .minutes(15) ? .on : .off) { _ in mgr.setSleepTimer(.minutes(15)) },
            UIAction(title: "30 分钟后停止", state: mgr.sleepOption == .minutes(30) ? .on : .off) { _ in mgr.setSleepTimer(.minutes(30)) },
            UIAction(title: "60 分钟后停止", state: mgr.sleepOption == .minutes(60) ? .on : .off) { _ in mgr.setSleepTimer(.minutes(60)) },
            UIAction(title: "播完当前停止", state: mgr.sleepOption == .endOfTrack ? .on : .off) { _ in mgr.setSleepTimer(.endOfTrack) }
        ]
        sleepButton.menu = UIMenu(title: "定时关闭", children: sleepActions)

        let history = mgr.sessionHistory
        if !history.isEmpty {
            let listActions = history.enumerated().map { idx, entry -> UIAction in
                let isCurrent = (idx == mgr.currentIndex)
                return UIAction(
                    title: entry.title,
                    subtitle: entry.metadataSubtitle,
                    state: isCurrent ? .on : .off
                ) { _ in
                    mgr.selectTrack(at: idx)
                }
            }
            listButton.menu = UIMenu(title: "本次播放历史", children: listActions)
        } else {
            listButton.menu = nil
        }

        guard let item = mgr.currentItem else {
            moreButton.menu = nil
            return
        }
        var moreActions: [UIAction] = []
        if let switchCB = onSwitchToVideoMode {
            moreActions.append(UIAction(title: "切换到视频播放器", image: UIImage(systemName: "film")) { [weak self] _ in
                let videoItem = item.withMediaKind(.video).withInitialTime(mgr.currentTime)
                let list = mgr.candidates.map { $0.url == videoItem.url ? videoItem : $0 }
                mgr.stop()
                self?.dismiss(animated: true) {
                    switchCB(videoItem, list)
                }
            })
        }
        moreActions.append(UIAction(title: "拷贝播放链接", image: UIImage(systemName: "doc.on.doc")) { _ in
            UIPasteboard.general.string = item.url.absoluteString
        })
        if item.canDownload {
            if item.isLikelyHLS {
                moreActions.append(UIAction(title: "离线下载音频", image: UIImage(systemName: "arrow.down.circle")) { _ in
                    let targetDuration = mgr.duration > 0 ? mgr.duration : item.duration
                    mgr.fetchCookieHeader(for: item.url) { cookieHeader in
                        let headers = item.buildRequestHeaders(cookieHeader: cookieHeader)
                        DownloadCoordinator.shared.startHLSDownload(
                            url: item.url,
                            title: item.title,
                            headers: headers,
                            isAudioOnly: true,
                            duration: targetDuration,
                            width: item.width,
                            height: item.height,
                            artist: item.artist,
                            album: item.album
                        )
                    }
                })
            } else {
                moreActions.append(UIAction(title: "下载音频文件", image: UIImage(systemName: "arrow.down.circle")) { _ in
                    let filename = CustomPlayerMediaItem.sanitizedDownloadFilename(
                        title: item.title,
                        url: item.url,
                        defaultExt: "mp3"
                    )
                    DownloadCoordinator.shared.startDownload(url: item.url, filename: filename)
                })
            }
        }
        let bufferText = CustomPlayerSettings.formatForwardBufferMinutes(CustomPlayerSettings.shared.forwardBufferDuration)
        moreActions.append(UIAction(title: "预载时间（\(bufferText)）", image: UIImage(systemName: "timer")) { [weak self] _ in
            guard let self = self else { return }
            CustomPlayerSettings.shared.presentForwardBufferDurationPrompt(
                from: self,
                onSaved: { [weak self] _ in
                    self?.rebuildAudioMenus()
                },
                onInvalid: { [weak self] in
                    let tip = UIAlertController(title: "无效输入", message: "请输入 0.1–30 之间的分钟数。", preferredStyle: .alert)
                    tip.addAction(UIAlertAction(title: "好", style: .default))
                    self?.present(tip, animated: true)
                }
            )
        })
        moreActions.append(UIAction(title: "播放器设置", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in
            let nav = UINavigationController(rootViewController: CustomPlayerSettingsViewController())
            nav.modalPresentationStyle = .pageSheet
            self?.present(nav, animated: true)
        })
        moreActions.append(UIAction(title: "重新加载", image: UIImage(systemName: "arrow.clockwise")) { _ in
            mgr.retryCurrentItem()
        })
        moreActions.append(UIAction(title: "停止并关闭", image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { [weak self] _ in
            mgr.stop()
            self?.dismiss(animated: true)
        })
        moreButton.menu = UIMenu(children: moreActions)
    }
}
