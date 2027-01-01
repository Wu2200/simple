import Foundation
import UIKit
import VLCKitSPM

struct VLCPlaybackSnapshot {
    let timePos: TimeInterval
    let duration: TimeInterval
    let bytesRead: Int64
    let videoSize: CGSize
    let decodedVideo: Int
    let lostPictures: Int
    let isPlaying: Bool
    let state: VLCMediaPlayerState
}

private final class NonInteractiveVLCRenderView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    override func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
        // Block MobileVLCKit's ios.m vout from injecting its internal tapRecognizer onto the drawable or its superview
        gestureRecognizer.isEnabled = false
    }
}

final class VLCEngineController: NSObject, VLCMediaPlayerDelegate {
    let renderView: UIView = NonInteractiveVLCRenderView()
    private let drawableHostView = NonInteractiveVLCRenderView()

    var onStateChanged: ((VLCMediaPlayerState) -> Void)?
    var onTimeChanged: ((TimeInterval) -> Void)?

    private var player: VLCMediaPlayer?
    private var media: VLCMedia?
    private var cropCString: UnsafeMutablePointer<CChar>?
    private(set) var lastState: VLCMediaPlayerState = .stopped
    private(set) var isPausedRequested = false
    private(set) var hasStartedPlaying = false

    override init() {
        super.init()
        renderView.backgroundColor = .black
        renderView.clipsToBounds = true
        // Prevent MobileVLCKit's internal video subview from capturing touches and blocking player gestures/menu
        renderView.isUserInteractionEnabled = false

        // Wrap VLC's drawable inside renderView so ios.m's `[viewContainer.superview addGestureRecognizer:tapRecognizer]`
        // lands on renderView (which drops it) instead of videoCardView.
        drawableHostView.translatesAutoresizingMaskIntoConstraints = false
        drawableHostView.backgroundColor = .black
        drawableHostView.clipsToBounds = true
        drawableHostView.isUserInteractionEnabled = false
        renderView.addSubview(drawableHostView)
        NSLayoutConstraint.activate([
            drawableHostView.topAnchor.constraint(equalTo: renderView.topAnchor),
            drawableHostView.leadingAnchor.constraint(equalTo: renderView.leadingAnchor),
            drawableHostView.trailingAnchor.constraint(equalTo: renderView.trailingAnchor),
            drawableHostView.bottomAnchor.constraint(equalTo: renderView.bottomAnchor)
        ])
    }

    func start(
        url: URL,
        headers: [String: String],
        networkCachingMs: Int,
        initialRate: Float,
        isFillMode: Bool,
        autoPlay: Bool
    ) {
        shutdown()

        let headerCfg = CustomPlayerMediaItem.buildVLCHeaderConfiguration(from: headers)
        var options: [String] = [
            "--network-caching=\(networkCachingMs)",
            "--file-caching=1000",
            "--live-caching=1500",
            "--avcodec-hw=any",
            "--http-reconnect"
        ]
        if let ua = headerCfg.userAgent {
            options.append("--http-user-agent=\(ua)")
        }
        if let ref = headerCfg.referer {
            options.append("--http-referrer=\(ref)")
        }

        // Always allocate a fresh VLCMediaPlayer instance to avoid VLC drawable-recycle black screen bugs
        renderView.layoutIfNeeded()
        let vlcPlayer = VLCMediaPlayer(options: options)
        vlcPlayer.delegate = self
        vlcPlayer.drawable = drawableHostView

        let vlcMedia = VLCMedia(url: url)
        vlcMedia.addOption(":network-caching=\(networkCachingMs)")
        if let ua = headerCfg.userAgent {
            vlcMedia.addOption(":http-user-agent=\(ua)")
        }
        if let ref = headerCfg.referer {
            vlcMedia.addOption(":http-referrer=\(ref)")
        }
        if let host = url.host, !host.isEmpty, !headerCfg.cookies.isEmpty {
            for cookie in headerCfg.cookies {
                vlcMedia.storeCookie(cookie, forHost: host, path: "/")
            }
        }

        vlcPlayer.media = vlcMedia
        vlcPlayer.rate = initialRate

        self.player = vlcPlayer
        self.media = vlcMedia
        self.lastState = .opening
        self.isPausedRequested = !autoPlay
        self.hasStartedPlaying = false

        if isFillMode {
            setFillMode(true, containerSize: renderView.bounds.size)
        }
        if autoPlay {
            vlcPlayer.play()
        }
    }

    func play() {
        isPausedRequested = false
        player?.play()
    }

    func pause() {
        isPausedRequested = true
        player?.pause()
    }

    func setRate(_ rate: Float) {
        player?.rate = rate
    }

    func seek(to seconds: TimeInterval) {
        guard let player = player else { return }
        let ms = Int32(min(max(seconds * 1000.0, 0), Double(Int32.max)))
        player.time = VLCTime(int: ms)
    }

    func setFillMode(_ isFillMode: Bool, containerSize: CGSize) {
        guard let player = player else { return }
        if !isFillMode || containerSize.width <= 0 || containerSize.height <= 0 {
            player.videoCropGeometry = nil
            freeCropString()
            return
        }
        freeCropString()
        let ratio = "\(Int(containerSize.width.rounded())):\(Int(containerSize.height.rounded()))"
        if let cstr = strdup(ratio) {
            cropCString = cstr
            player.videoCropGeometry = cstr
        }
    }

    func snapshot() -> VLCPlaybackSnapshot {
        guard let player = player else {
            return VLCPlaybackSnapshot(
                timePos: 0, duration: 0, bytesRead: 0, videoSize: .zero,
                decodedVideo: 0, lostPictures: 0, isPlaying: false, state: .stopped
            )
        }
        let timeMs = player.time.intValue
        let lenMs = player.media?.length.intValue ?? 0
        let stats = player.media?.statistics
        let bytesRead = Int64(max(0, stats?.readBytes ?? 0))
        let decodedVideo = Int(max(0, stats?.decodedVideo ?? 0))
        let lostPictures = Int(max(0, stats?.lostPictures ?? 0))
        return VLCPlaybackSnapshot(
            timePos: timeMs > 0 ? TimeInterval(timeMs) / 1000.0 : 0,
            duration: lenMs > 0 ? TimeInterval(lenMs) / 1000.0 : 0,
            bytesRead: bytesRead,
            videoSize: player.videoSize,
            decodedVideo: decodedVideo,
            lostPictures: lostPictures,
            isPlaying: player.isPlaying,
            state: player.state
        )
    }

    func shutdown() {
        if let player = player {
            player.delegate = nil
            if player.isPlaying || player.state == .opening || player.state == .buffering || player.state == .paused {
                player.stop()
            }
            player.videoCropGeometry = nil
            player.drawable = nil
            player.media = nil
        }
        freeCropString()
        player = nil
        media = nil
        lastState = .stopped
        hasStartedPlaying = false
    }

    deinit {
        shutdown()
    }

    private func freeCropString() {
        if let cstr = cropCString {
            free(cstr)
            cropCString = nil
        }
    }

    // MARK: - VLCMediaPlayerDelegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard let vlcPlayer = aNotification.object as? VLCMediaPlayer,
              vlcPlayer === self.player else {
            return
        }
        let newState = vlcPlayer.state
        DispatchQueue.main.async { [weak self] in
            guard let self = self, vlcPlayer === self.player else { return }
            self.lastState = newState
            if newState == .playing {
                self.hasStartedPlaying = true
            }
            self.onStateChanged?(newState)
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        guard let vlcPlayer = aNotification.object as? VLCMediaPlayer,
              vlcPlayer === self.player else {
            return
        }
        let timeMs = vlcPlayer.time.intValue
        let seconds = timeMs > 0 ? TimeInterval(timeMs) / 1000.0 : 0
        DispatchQueue.main.async { [weak self] in
            guard let self = self, vlcPlayer === self.player else { return }
            self.onTimeChanged?(seconds)
        }
    }
}
