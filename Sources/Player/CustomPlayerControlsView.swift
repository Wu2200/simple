import AVKit
import UIKit

final class PlayerGlassCapsuleView: UIVisualEffectView {
    init(cornerRadius: CGFloat? = nil) {
        let blur = UIBlurEffect(style: .systemUltraThinMaterialDark)
        super.init(effect: blur)
        layer.cornerCurve = .continuous
        if let cornerRadius = cornerRadius {
            layer.cornerRadius = cornerRadius
        }
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        clipsToBounds = true
        isUserInteractionEnabled = true
    }

    required init?(coder: NSCoder) { nil }

    var usesFullPillRadius: Bool = true {
        didSet { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if usesFullPillRadius {
            layer.cornerRadius = min(bounds.width, bounds.height) / 2
        }
    }
}

final class CustomPlayerSlider: UIControl {
    var value: Float = 0 {
        didSet {
            let clamped = min(max(value, 0), 1)
            if value != clamped { value = clamped }
            setNeedsLayout()
        }
    }

    var bufferedValue: Float = 0 {
        didSet {
            let clamped = min(max(bufferedValue, 0), 1)
            if bufferedValue != clamped { bufferedValue = clamped }
            setNeedsLayout()
        }
    }

    var previewText: String? {
        didSet {
            previewLabel.text = previewText
            let show = isScrubbing && (previewText?.isEmpty == false)
            if show != !previewPill.isHidden {
                if show {
                    previewPill.isHidden = false
                    UIView.animate(withDuration: 0.14) {
                        self.previewPill.alpha = 1
                        self.previewPill.transform = .identity
                    }
                } else {
                    UIView.animate(withDuration: 0.14, animations: {
                        self.previewPill.alpha = 0
                        self.previewPill.transform = CGAffineTransform(translationX: 0, y: 4).scaledBy(x: 0.94, y: 0.94)
                    }) { _ in
                        self.previewPill.isHidden = true
                    }
                }
            }
            setNeedsLayout()
        }
    }

    var isScrubbing: Bool = false {
        didSet {
            if isScrubbing != oldValue {
                if isScrubbing {
                    impactGenerator.prepare()
                    impactGenerator.impactOccurred(intensity: 0.65)
                }
                UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.4, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.layoutTrackFrames()
                }
            }
        }
    }

    var onScrubBegan: (() -> Void)?
    var onScrubChanged: ((Float) -> Void)?
    var onScrubEnded: ((Float) -> Void)?

    var activeTrackColor: UIColor = UIColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0) {
        didSet { progressTrackView.backgroundColor = activeTrackColor }
    }

    private let trackBackgroundView = UIView()
    private let bufferedTrackView = UIView()
    private let progressTrackView = UIView()
    private let thumbView = UIView()
    private let previewPill = PlayerGlassCapsuleView()
    private let previewLabel = UILabel()
    private let impactGenerator = UIImpactFeedbackGenerator(style: .light)

    private var currentTrackHeight: CGFloat { isScrubbing ? 7.0 : 4.0 }
    private var currentThumbSize: CGFloat { isScrubbing ? 17.0 : 11.0 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isExclusiveTouch = true

        trackBackgroundView.backgroundColor = UIColor.white.withAlphaComponent(0.24)
        trackBackgroundView.isUserInteractionEnabled = false
        addSubview(trackBackgroundView)

        bufferedTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.45)
        bufferedTrackView.isUserInteractionEnabled = false
        addSubview(bufferedTrackView)

        progressTrackView.backgroundColor = activeTrackColor
        progressTrackView.isUserInteractionEnabled = false
        addSubview(progressTrackView)

        thumbView.backgroundColor = .white
        thumbView.layer.shadowColor = UIColor.black.cgColor
        thumbView.layer.shadowOpacity = 0.42
        thumbView.layer.shadowRadius = 6
        thumbView.layer.shadowOffset = CGSize(width: 0, height: 2)
        thumbView.isUserInteractionEnabled = false
        addSubview(thumbView)

        previewPill.isHidden = true
        previewPill.alpha = 0
        previewPill.isUserInteractionEnabled = false
        previewPill.transform = CGAffineTransform(translationX: 0, y: 4).scaledBy(x: 0.94, y: 0.94)
        previewLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        previewLabel.textColor = .white
        previewLabel.textAlignment = .center
        previewPill.contentView.addSubview(previewLabel)
        addSubview(previewPill)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutTrackFrames()
    }

    private func layoutTrackFrames() {
        let horizontalInset: CGFloat = 8
        let usableWidth = max(1, bounds.width - horizontalInset * 2)
        let centerY = bounds.height / 2
        let trackH = currentTrackHeight

        trackBackgroundView.frame = CGRect(x: horizontalInset, y: centerY - trackH / 2, width: usableWidth, height: trackH)
        trackBackgroundView.layer.cornerRadius = trackH / 2

        bufferedTrackView.frame = CGRect(x: horizontalInset, y: centerY - trackH / 2, width: usableWidth * CGFloat(bufferedValue), height: trackH)
        bufferedTrackView.layer.cornerRadius = trackH / 2

        progressTrackView.frame = CGRect(x: horizontalInset, y: centerY - trackH / 2, width: usableWidth * CGFloat(value), height: trackH)
        progressTrackView.layer.cornerRadius = trackH / 2

        let thumbSize = currentThumbSize
        let thumbCenterX = horizontalInset + usableWidth * CGFloat(value)
        thumbView.frame = CGRect(x: thumbCenterX - thumbSize / 2, y: centerY - thumbSize / 2, width: thumbSize, height: thumbSize)
        thumbView.layer.cornerRadius = thumbSize / 2

        let labelSize = previewLabel.sizeThatFits(CGSize(width: 180, height: 28))
        let pillW = max(62, labelSize.width + 20)
        let pillH: CGFloat = 28
        let pillX = min(max(thumbCenterX - pillW / 2, 0), max(0, bounds.width - pillW))
        let pillY = centerY - trackH / 2 - pillH - 14
        previewPill.frame = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        previewLabel.frame = previewPill.contentView.bounds.insetBy(dx: 8, dy: 0)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -10, dy: -16).contains(point)
    }

    private func value(for touch: UITouch) -> Float {
        let horizontalInset: CGFloat = 8
        let usableWidth = max(1, bounds.width - horizontalInset * 2)
        let x = touch.location(in: self).x - horizontalInset
        return Float(min(max(x / usableWidth, 0), 1))
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        isScrubbing = true
        value = value(for: touch)
        onScrubBegan?()
        onScrubChanged?(value)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isScrubbing else { return false }
        value = value(for: touch)
        onScrubChanged?(value)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch = touch {
            value = value(for: touch)
        }
        let finalValue = value
        isScrubbing = false
        previewText = nil
        onScrubEnded?(finalValue)
    }

    override func cancelTracking(with event: UIEvent?) {
        let finalValue = value
        isScrubbing = false
        previewText = nil
        onScrubEnded?(finalValue)
    }
}

final class CustomPlayerControlsView: UIView {
    // Callbacks
    var onClose: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onSeekBackward: (() -> Void)?
    var onSeekForward: (() -> Void)?
    var onToggleAspect: (() -> Void)?
    var onToggleRotate: (() -> Void)?
    var onTogglePiP: (() -> Void)?
    var onSelectSpeed: (() -> Void)?
    var onSelectSourceList: (() -> Void)?
    var onMoreActions: ((UIView) -> Void)?
    var onToggleLock: (() -> Void)?
    var onRetry: (() -> Void)?
    var onSwitchToAudioMode: (() -> Void)?

    // Chrome containers
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    let topBar = UIView()
    let bottomBar = UIView()

    // Top bar items
    private let closeGlass = PlayerGlassCapsuleView()
    let closeButton = UIButton(type: .system)
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    private let topActionsGlass = PlayerGlassCapsuleView()
    let routePickerView = AVRoutePickerView()
    let pipButton = UIButton(type: .system)
    let aspectButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)

    // Optional pure-audio switch chip
    private let audioModeChipGlass = PlayerGlassCapsuleView()
    private let audioModeChipButton = UIButton(type: .system)

    // Bottom bar items
    let slider = CustomPlayerSlider()
    let currentTimeLabel = UILabel()
    let durationLabel = UILabel()
    private let playGlass = PlayerGlassCapsuleView()
    let playPauseButton = UIButton(type: .system)
    let backwardButton = UIButton(type: .system)
    let forwardButton = UIButton(type: .system)
    private let speedGlass = PlayerGlassCapsuleView()
    let speedButton = UIButton(type: .system)
    private let sourceGlass = PlayerGlassCapsuleView()
    let sourceListButton = UIButton(type: .system)
    private let rotateGlass = PlayerGlassCapsuleView()
    let rotateButton = UIButton(type: .system)

    // Lock pill
    let lockButton = UIButton(type: .system)
    private let lockGlass = PlayerGlassCapsuleView()

    // Center & loading
    let loadingIndicator = UIActivityIndicatorView(style: .large)
    private let centerPlayGlass = PlayerGlassCapsuleView()
    let centerPlayButton = UIButton(type: .system)

    // Double-tap seek ripples
    private let leftRippleView = PlayerGlassCapsuleView()
    private let leftRippleLabel = UILabel()
    private let rightRippleView = PlayerGlassCapsuleView()
    private let rightRippleLabel = UILabel()

    // Sleek Top Pill HUD (Brightness / Volume / Aspect / Copy)
    private let hudGlass = PlayerGlassCapsuleView()
    private let hudIconView = UIImageView()
    private let hudTitleLabel = UILabel()
    private let hudProgressTrack = UIView()
    private let hudProgressFill = UIView()
    private var hudProgressWidthConstraint: NSLayoutConstraint?
    private var hudHideWorkItem: DispatchWorkItem?

    // Speed boost pill
    private let speedBoostGlass = PlayerGlassCapsuleView()
    private let speedBoostLabel = UILabel()

    // Error card
    private let errorContainer = PlayerGlassCapsuleView(cornerRadius: 22)
    private let errorIconView = UIImageView()
    private let errorMessageLabel = UILabel()
    private let errorRetryButton = UIButton(type: .system)

    private(set) var areControlsVisible = true
    private(set) var isLocked = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupGradients()
        setupTopBar()
        setupBottomBar()
        setupCenterAndHUD()
        setupRipples()
        setupLockButton()
        setupSpeedBoostPill()
        setupErrorView()
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        topGradientLayer.frame = topBar.bounds
        bottomGradientLayer.frame = bottomBar.bounds
    }

    private func setupGradients() {
        topGradientLayer.colors = [
            UIColor.black.withAlphaComponent(0.68).cgColor,
            UIColor.black.withAlphaComponent(0.36).cgColor,
            UIColor.black.withAlphaComponent(0.10).cgColor,
            UIColor.clear.cgColor
        ]
        topGradientLayer.locations = [0.0, 0.42, 0.78, 1.0]
        topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        topBar.layer.insertSublayer(topGradientLayer, at: 0)

        bottomGradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.12).cgColor,
            UIColor.black.withAlphaComponent(0.45).cgColor,
            UIColor.black.withAlphaComponent(0.76).cgColor
        ]
        bottomGradientLayer.locations = [0.0, 0.25, 0.62, 1.0]
        bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        bottomBar.layer.insertSublayer(bottomGradientLayer, at: 0)
    }

    private func styleIconButton(_ button: UIButton, symbolName: String, pointSize: CGFloat = 16, weight: UIImage.SymbolWeight = .semibold) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .white
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        button.setImage(UIImage(systemName: symbolName, withConfiguration: cfg), for: .normal)
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        closeGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(closeButton, symbolName: "chevron.left", pointSize: 16, weight: .bold)
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        closeGlass.contentView.addSubview(closeButton)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.text = "视频播放"

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.68)
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.numberOfLines = 1
        subtitleLabel.text = ""

        let titleStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.axis = .vertical
        titleStack.spacing = 1

        topActionsGlass.translatesAutoresizingMaskIntoConstraints = false

        routePickerView.translatesAutoresizingMaskIntoConstraints = false
        routePickerView.tintColor = .white
        routePickerView.activeTintColor = UIColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0)
        if #available(iOS 13.0, *) {
            routePickerView.prioritizesVideoDevices = true
        }

        styleIconButton(pipButton, symbolName: "pip.enter", pointSize: 15)
        pipButton.addAction(UIAction { [weak self] _ in self?.onTogglePiP?() }, for: .touchUpInside)
        pipButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()

        styleIconButton(aspectButton, symbolName: "arrow.up.left.and.arrow.down.right", pointSize: 14)
        aspectButton.addAction(UIAction { [weak self] _ in self?.onToggleAspect?() }, for: .touchUpInside)

        styleIconButton(moreButton, symbolName: "ellipsis", pointSize: 16)
        moreButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.onMoreActions?(self.moreButton)
        }, for: .touchUpInside)

        let rightStack = UIStackView(arrangedSubviews: [routePickerView, pipButton, aspectButton, moreButton])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 2
        topActionsGlass.contentView.addSubview(rightStack)

        audioModeChipGlass.translatesAutoresizingMaskIntoConstraints = false
        audioModeChipGlass.isHidden = true
        audioModeChipButton.translatesAutoresizingMaskIntoConstraints = false
        audioModeChipButton.setTitle("切换音频模式", for: .normal)
        audioModeChipButton.setImage(UIImage(systemName: "headphones", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
        audioModeChipButton.tintColor = .white
        audioModeChipButton.setTitleColor(.white, for: .normal)
        audioModeChipButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        audioModeChipButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        audioModeChipButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: -4, bottom: 0, right: 4)
        audioModeChipButton.addAction(UIAction { [weak self] _ in self?.onSwitchToAudioMode?() }, for: .touchUpInside)
        audioModeChipGlass.contentView.addSubview(audioModeChipButton)

        topBar.addSubview(closeGlass)
        topBar.addSubview(titleStack)
        topBar.addSubview(topActionsGlass)
        topBar.addSubview(audioModeChipGlass)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            closeGlass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
            closeGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 10),
            closeGlass.widthAnchor.constraint(equalToConstant: 38),
            closeGlass.heightAnchor.constraint(equalToConstant: 38),

            closeButton.topAnchor.constraint(equalTo: closeGlass.contentView.topAnchor),
            closeButton.bottomAnchor.constraint(equalTo: closeGlass.contentView.bottomAnchor),
            closeButton.leadingAnchor.constraint(equalTo: closeGlass.contentView.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: closeGlass.contentView.trailingAnchor),

            titleStack.leadingAnchor.constraint(equalTo: closeGlass.trailingAnchor, constant: 12),
            titleStack.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: topActionsGlass.leadingAnchor, constant: -10),

            topActionsGlass.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -14),
            topActionsGlass.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            topActionsGlass.heightAnchor.constraint(equalToConstant: 38),

            rightStack.leadingAnchor.constraint(equalTo: topActionsGlass.contentView.leadingAnchor, constant: 6),
            rightStack.trailingAnchor.constraint(equalTo: topActionsGlass.contentView.trailingAnchor, constant: -6),
            rightStack.topAnchor.constraint(equalTo: topActionsGlass.contentView.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: topActionsGlass.contentView.bottomAnchor),

            routePickerView.widthAnchor.constraint(equalToConstant: 32),
            routePickerView.heightAnchor.constraint(equalToConstant: 32),
            pipButton.widthAnchor.constraint(equalToConstant: 32),
            pipButton.heightAnchor.constraint(equalToConstant: 32),
            aspectButton.widthAnchor.constraint(equalToConstant: 32),
            aspectButton.heightAnchor.constraint(equalToConstant: 32),
            moreButton.widthAnchor.constraint(equalToConstant: 32),
            moreButton.heightAnchor.constraint(equalToConstant: 32),

            audioModeChipGlass.topAnchor.constraint(equalTo: closeGlass.bottomAnchor, constant: 10),
            audioModeChipGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            audioModeChipGlass.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -10),

            audioModeChipButton.topAnchor.constraint(equalTo: audioModeChipGlass.contentView.topAnchor),
            audioModeChipButton.bottomAnchor.constraint(equalTo: audioModeChipGlass.contentView.bottomAnchor),
            audioModeChipButton.leadingAnchor.constraint(equalTo: audioModeChipGlass.contentView.leadingAnchor),
            audioModeChipButton.trailingAnchor.constraint(equalTo: audioModeChipGlass.contentView.trailingAnchor)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomBar)

        slider.translatesAutoresizingMaskIntoConstraints = false

        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        currentTimeLabel.textColor = .white
        currentTimeLabel.text = "00:00"

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        durationLabel.text = "00:00"
        durationLabel.textAlignment = .right

        let timeRow = UIStackView(arrangedSubviews: [currentTimeLabel, UIView(), durationLabel])
        timeRow.translatesAutoresizingMaskIntoConstraints = false
        timeRow.axis = .horizontal
        timeRow.alignment = .center

        playGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(playPauseButton, symbolName: "pause.fill", pointSize: 17, weight: .bold)
        playPauseButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        playGlass.contentView.addSubview(playPauseButton)

        styleIconButton(backwardButton, symbolName: "gobackward.10", pointSize: 18, weight: .medium)
        backwardButton.addAction(UIAction { [weak self] _ in self?.onSeekBackward?() }, for: .touchUpInside)

        styleIconButton(forwardButton, symbolName: "goforward.10", pointSize: 18, weight: .medium)
        forwardButton.addAction(UIAction { [weak self] _ in self?.onSeekForward?() }, for: .touchUpInside)

        speedGlass.translatesAutoresizingMaskIntoConstraints = false
        speedButton.translatesAutoresizingMaskIntoConstraints = false
        speedButton.setTitle("1.0×", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        speedButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        speedButton.addAction(UIAction { [weak self] _ in self?.onSelectSpeed?() }, for: .touchUpInside)
        speedGlass.contentView.addSubview(speedButton)

        sourceGlass.translatesAutoresizingMaskIntoConstraints = false
        sourceGlass.isHidden = true
        sourceListButton.translatesAutoresizingMaskIntoConstraints = false
        sourceListButton.setTitle("选集", for: .normal)
        sourceListButton.setTitleColor(.white, for: .normal)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        sourceListButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        sourceListButton.addAction(UIAction { [weak self] _ in self?.onSelectSourceList?() }, for: .touchUpInside)
        sourceGlass.contentView.addSubview(sourceListButton)

        rotateGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(rotateButton, symbolName: "rotate.right", pointSize: 15, weight: .semibold)
        rotateButton.addAction(UIAction { [weak self] _ in self?.onToggleRotate?() }, for: .touchUpInside)
        rotateGlass.contentView.addSubview(rotateButton)

        let leftStack = UIStackView(arrangedSubviews: [playGlass, backwardButton, forwardButton])
        leftStack.axis = .horizontal
        leftStack.alignment = .center
        leftStack.spacing = 10

        let rightStack = UIStackView(arrangedSubviews: [sourceGlass, speedGlass, rotateGlass])
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 8

        let controlsRow = UIStackView(arrangedSubviews: [leftStack, UIView(), rightStack])
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.axis = .horizontal
        controlsRow.alignment = .center

        bottomBar.addSubview(slider)
        bottomBar.addSubview(timeRow)
        bottomBar.addSubview(controlsRow)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            slider.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 22),
            slider.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
            slider.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -14),
            slider.heightAnchor.constraint(equalToConstant: 24),

            timeRow.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 2),
            timeRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 22),
            timeRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -22),

            controlsRow.topAnchor.constraint(equalTo: timeRow.bottomAnchor, constant: 8),
            controlsRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            controlsRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
            controlsRow.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -10),

            playGlass.widthAnchor.constraint(equalToConstant: 42),
            playGlass.heightAnchor.constraint(equalToConstant: 42),
            playPauseButton.topAnchor.constraint(equalTo: playGlass.contentView.topAnchor),
            playPauseButton.bottomAnchor.constraint(equalTo: playGlass.contentView.bottomAnchor),
            playPauseButton.leadingAnchor.constraint(equalTo: playGlass.contentView.leadingAnchor),
            playPauseButton.trailingAnchor.constraint(equalTo: playGlass.contentView.trailingAnchor),

            backwardButton.widthAnchor.constraint(equalToConstant: 36),
            backwardButton.heightAnchor.constraint(equalToConstant: 36),
            forwardButton.widthAnchor.constraint(equalToConstant: 36),
            forwardButton.heightAnchor.constraint(equalToConstant: 36),

            sourceGlass.heightAnchor.constraint(equalToConstant: 34),
            sourceListButton.topAnchor.constraint(equalTo: sourceGlass.contentView.topAnchor),
            sourceListButton.bottomAnchor.constraint(equalTo: sourceGlass.contentView.bottomAnchor),
            sourceListButton.leadingAnchor.constraint(equalTo: sourceGlass.contentView.leadingAnchor),
            sourceListButton.trailingAnchor.constraint(equalTo: sourceGlass.contentView.trailingAnchor),

            speedGlass.heightAnchor.constraint(equalToConstant: 34),
            speedButton.topAnchor.constraint(equalTo: speedGlass.contentView.topAnchor),
            speedButton.bottomAnchor.constraint(equalTo: speedGlass.contentView.bottomAnchor),
            speedButton.leadingAnchor.constraint(equalTo: speedGlass.contentView.leadingAnchor),
            speedButton.trailingAnchor.constraint(equalTo: speedGlass.contentView.trailingAnchor),

            rotateGlass.widthAnchor.constraint(equalToConstant: 34),
            rotateGlass.heightAnchor.constraint(equalToConstant: 34),
            rotateButton.topAnchor.constraint(equalTo: rotateGlass.contentView.topAnchor),
            rotateButton.bottomAnchor.constraint(equalTo: rotateGlass.contentView.bottomAnchor),
            rotateButton.leadingAnchor.constraint(equalTo: rotateGlass.contentView.leadingAnchor),
            rotateButton.trailingAnchor.constraint(equalTo: rotateGlass.contentView.trailingAnchor)
        ])
    }

    private func setupCenterAndHUD() {
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        addSubview(loadingIndicator)

        centerPlayGlass.translatesAutoresizingMaskIntoConstraints = false
        centerPlayGlass.isHidden = true
        styleIconButton(centerPlayButton, symbolName: "play.fill", pointSize: 24, weight: .bold)
        centerPlayButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        centerPlayGlass.contentView.addSubview(centerPlayButton)
        addSubview(centerPlayGlass)

        // Slim pill HUD (top-center, modern iOS 18 feel)
        hudGlass.translatesAutoresizingMaskIntoConstraints = false
        hudGlass.alpha = 0
        hudGlass.isUserInteractionEnabled = false
        addSubview(hudGlass)

        hudIconView.translatesAutoresizingMaskIntoConstraints = false
        hudIconView.tintColor = .white
        hudIconView.contentMode = .scaleAspectFit

        hudTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        hudTitleLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        hudTitleLabel.textColor = .white

        hudProgressTrack.translatesAutoresizingMaskIntoConstraints = false
        hudProgressTrack.backgroundColor = UIColor.white.withAlphaComponent(0.24)
        hudProgressTrack.layer.cornerRadius = 2
        hudProgressTrack.clipsToBounds = true

        hudProgressFill.translatesAutoresizingMaskIntoConstraints = false
        hudProgressFill.backgroundColor = .white
        hudProgressFill.layer.cornerRadius = 2
        hudProgressTrack.addSubview(hudProgressFill)

        hudProgressWidthConstraint = hudProgressFill.widthAnchor.constraint(equalToConstant: 0)

        let hudStack = UIStackView(arrangedSubviews: [hudIconView, hudProgressTrack, hudTitleLabel])
        hudStack.translatesAutoresizingMaskIntoConstraints = false
        hudStack.axis = .horizontal
        hudStack.alignment = .center
        hudStack.spacing = 10
        hudGlass.contentView.addSubview(hudStack)

        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),

            centerPlayGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerPlayGlass.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerPlayGlass.widthAnchor.constraint(equalToConstant: 66),
            centerPlayGlass.heightAnchor.constraint(equalToConstant: 66),
            centerPlayButton.topAnchor.constraint(equalTo: centerPlayGlass.contentView.topAnchor),
            centerPlayButton.bottomAnchor.constraint(equalTo: centerPlayGlass.contentView.bottomAnchor),
            centerPlayButton.leadingAnchor.constraint(equalTo: centerPlayGlass.contentView.leadingAnchor),
            centerPlayButton.trailingAnchor.constraint(equalTo: centerPlayGlass.contentView.trailingAnchor),

            hudGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 60),
            hudGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            hudGlass.heightAnchor.constraint(equalToConstant: 36),

            hudStack.leadingAnchor.constraint(equalTo: hudGlass.contentView.leadingAnchor, constant: 14),
            hudStack.trailingAnchor.constraint(equalTo: hudGlass.contentView.trailingAnchor, constant: -14),
            hudStack.centerYAnchor.constraint(equalTo: hudGlass.contentView.centerYAnchor),

            hudIconView.widthAnchor.constraint(equalToConstant: 18),
            hudIconView.heightAnchor.constraint(equalToConstant: 18),
            hudProgressTrack.widthAnchor.constraint(equalToConstant: 84),
            hudProgressTrack.heightAnchor.constraint(equalToConstant: 4),
            hudProgressFill.leadingAnchor.constraint(equalTo: hudProgressTrack.leadingAnchor),
            hudProgressFill.topAnchor.constraint(equalTo: hudProgressTrack.topAnchor),
            hudProgressFill.bottomAnchor.constraint(equalTo: hudProgressTrack.bottomAnchor),
            hudProgressWidthConstraint!
        ])
    }

    private func setupRipples() {
        for (pill, label) in [(leftRippleView, leftRippleLabel), (rightRippleView, rightRippleLabel)] {
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.alpha = 0
            pill.isUserInteractionEnabled = false
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .bold)
            label.textColor = .white
            label.textAlignment = .center
            pill.contentView.addSubview(label)
            addSubview(pill)
            NSLayoutConstraint.activate([
                pill.centerYAnchor.constraint(equalTo: centerYAnchor),
                pill.heightAnchor.constraint(equalToConstant: 44),
                label.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -16),
                label.centerYAnchor.constraint(equalTo: pill.contentView.centerYAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            leftRippleView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 88),
            rightRippleView.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -88)
        ])
    }

    private func setupLockButton() {
        lockGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(lockButton, symbolName: "lock.open", pointSize: 14, weight: .semibold)
        lockButton.addAction(UIAction { [weak self] _ in self?.onToggleLock?() }, for: .touchUpInside)
        lockGlass.contentView.addSubview(lockButton)
        addSubview(lockGlass)

        NSLayoutConstraint.activate([
            lockGlass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            lockGlass.centerYAnchor.constraint(equalTo: centerYAnchor),
            lockGlass.widthAnchor.constraint(equalToConstant: 38),
            lockGlass.heightAnchor.constraint(equalToConstant: 38),

            lockButton.topAnchor.constraint(equalTo: lockGlass.contentView.topAnchor),
            lockButton.bottomAnchor.constraint(equalTo: lockGlass.contentView.bottomAnchor),
            lockButton.leadingAnchor.constraint(equalTo: lockGlass.contentView.leadingAnchor),
            lockButton.trailingAnchor.constraint(equalTo: lockGlass.contentView.trailingAnchor)
        ])
    }

    private func setupSpeedBoostPill() {
        speedBoostGlass.translatesAutoresizingMaskIntoConstraints = false
        speedBoostGlass.alpha = 0
        speedBoostGlass.isUserInteractionEnabled = false

        speedBoostLabel.translatesAutoresizingMaskIntoConstraints = false
        speedBoostLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        speedBoostLabel.textColor = UIColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0)
        speedBoostLabel.text = "▶▶ 2.0× 倍速播放中"
        speedBoostGlass.contentView.addSubview(speedBoostLabel)
        addSubview(speedBoostGlass)

        NSLayoutConstraint.activate([
            speedBoostGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 58),
            speedBoostGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            speedBoostGlass.heightAnchor.constraint(equalToConstant: 32),

            speedBoostLabel.leadingAnchor.constraint(equalTo: speedBoostGlass.contentView.leadingAnchor, constant: 14),
            speedBoostLabel.trailingAnchor.constraint(equalTo: speedBoostGlass.contentView.trailingAnchor, constant: -14),
            speedBoostLabel.centerYAnchor.constraint(equalTo: speedBoostGlass.contentView.centerYAnchor)
        ])
    }

    private func setupErrorView() {
        errorContainer.translatesAutoresizingMaskIntoConstraints = false
        errorContainer.usesFullPillRadius = false
        errorContainer.isHidden = true

        errorIconView.translatesAutoresizingMaskIntoConstraints = false
        errorIconView.image = UIImage(
            systemName: "exclamationmark.triangle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        )
        errorIconView.tintColor = .systemOrange
        errorIconView.contentMode = .scaleAspectFit

        errorMessageLabel.translatesAutoresizingMaskIntoConstraints = false
        errorMessageLabel.font = .systemFont(ofSize: 14, weight: .medium)
        errorMessageLabel.textColor = .white
        errorMessageLabel.textAlignment = .center
        errorMessageLabel.numberOfLines = 0

        errorRetryButton.translatesAutoresizingMaskIntoConstraints = false
        errorRetryButton.setTitle("重试播放", for: .normal)
        errorRetryButton.setTitleColor(.black, for: .normal)
        errorRetryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        errorRetryButton.backgroundColor = .white
        errorRetryButton.layer.cornerRadius = 18
        errorRetryButton.contentEdgeInsets = UIEdgeInsets(top: 9, left: 24, bottom: 9, right: 24)
        errorRetryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

        errorContainer.contentView.addSubview(errorIconView)
        errorContainer.contentView.addSubview(errorMessageLabel)
        errorContainer.contentView.addSubview(errorRetryButton)
        addSubview(errorContainer)

        NSLayoutConstraint.activate([
            errorContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            errorContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            errorContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 290),
            errorContainer.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 28),
            errorContainer.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -28),

            errorIconView.topAnchor.constraint(equalTo: errorContainer.contentView.topAnchor, constant: 22),
            errorIconView.centerXAnchor.constraint(equalTo: errorContainer.contentView.centerXAnchor),
            errorIconView.widthAnchor.constraint(equalToConstant: 32),
            errorIconView.heightAnchor.constraint(equalToConstant: 32),

            errorMessageLabel.topAnchor.constraint(equalTo: errorIconView.bottomAnchor, constant: 12),
            errorMessageLabel.leadingAnchor.constraint(equalTo: errorContainer.contentView.leadingAnchor, constant: 20),
            errorMessageLabel.trailingAnchor.constraint(equalTo: errorContainer.contentView.trailingAnchor, constant: -20),

            errorRetryButton.topAnchor.constraint(equalTo: errorMessageLabel.bottomAnchor, constant: 18),
            errorRetryButton.centerXAnchor.constraint(equalTo: errorContainer.contentView.centerXAnchor),
            errorRetryButton.bottomAnchor.constraint(equalTo: errorContainer.contentView.bottomAnchor, constant: -20)
        ])
    }

    // MARK: - State updates

    func setControlsVisible(_ visible: Bool, animated: Bool = true) {
        areControlsVisible = visible
        let targetAlpha: CGFloat = (visible && !isLocked) ? 1.0 : 0.0
        let lockAlpha: CGFloat = visible ? 1.0 : 0.0

        let apply = {
            self.topBar.alpha = targetAlpha
            self.bottomBar.alpha = targetAlpha
            self.lockGlass.alpha = lockAlpha
            if !visible || self.isLocked {
                self.centerPlayGlass.alpha = 0
            } else {
                self.centerPlayGlass.alpha = self.centerPlayGlass.isHidden ? 0 : 1
            }
        }
        let finish: (Bool) -> Void = { _ in
            self.topBar.isUserInteractionEnabled = visible && !self.isLocked
            self.bottomBar.isUserInteractionEnabled = visible && !self.isLocked
            self.lockGlass.isUserInteractionEnabled = visible
        }

        if animated {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction], animations: apply, completion: finish)
        } else {
            apply()
            finish(true)
        }
    }

    func setLocked(_ locked: Bool) {
        isLocked = locked
        let iconName = locked ? "lock.fill" : "lock.open"
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        lockButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        lockButton.tintColor = locked ? UIColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0) : .white
        setControlsVisible(true, animated: true)
    }

    func updateSourceListVisibility(count: Int) {
        sourceGlass.isHidden = count <= 1
        if count > 1 {
            sourceListButton.setTitle("选集 \(count)", for: .normal)
        }
    }

    func setAudioModeSuggestionVisible(_ visible: Bool) {
        audioModeChipGlass.isHidden = !visible
    }

    func updatePlayingState(isPlaying: Bool, isBuffering: Bool) {
        let iconName = isPlaying ? "pause.fill" : "play.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 17, weight: .bold)
        playPauseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        centerPlayGlass.isHidden = isPlaying || isBuffering || !errorContainer.isHidden
        centerPlayGlass.alpha = (!centerPlayGlass.isHidden && areControlsVisible && !isLocked) ? 1 : 0
    }

    func updateSkipIcons(seconds: Double) {
        let sec = Int(seconds.rounded())
        let allowed = [5, 10, 15, 30, 45, 60, 75, 90]
        let backName = allowed.contains(sec) ? "gobackward.\(sec)" : "gobackward"
        let fwdName = allowed.contains(sec) ? "goforward.\(sec)" : "goforward"
        let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        backwardButton.setImage(UIImage(systemName: backName, withConfiguration: cfg), for: .normal)
        forwardButton.setImage(UIImage(systemName: fwdName, withConfiguration: cfg), for: .normal)
    }

    func updateSpeedTitle(_ rate: Float) {
        let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
        speedButton.setTitle(formatted, for: .normal)
        speedButton.setTitleColor(abs(rate - 1.0) < 0.01 ? .white : UIColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0), for: .normal)
    }

    func updateAspectIcon(isFill: Bool) {
        let name = isFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        aspectButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    func updatePiPIcon(isActive: Bool) {
        let name = isActive ? "pip.exit" : "pip.enter"
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        pipButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    func showSeekRipple(forward: Bool, seconds: Int) {
        let pill = forward ? rightRippleView : leftRippleView
        let label = forward ? rightRippleLabel : leftRippleLabel
        label.text = forward ? "+\(seconds)s »" : "« -\(seconds)s"
        pill.layer.removeAllAnimations()
        pill.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)
        pill.alpha = 0
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut], animations: {
            pill.alpha = 1
            pill.transform = .identity
        }) { _ in
            UIView.animate(withDuration: 0.28, delay: 0.28, options: [.curveEaseIn]) {
                pill.alpha = 0
                pill.transform = CGAffineTransform(scaleX: 1.06, y: 1.06)
            }
        }
    }

    func showError(_ message: String) {
        loadingIndicator.stopAnimating()
        centerPlayGlass.isHidden = true
        errorMessageLabel.text = message
        errorContainer.isHidden = false
        setControlsVisible(true, animated: true)
    }

    func hideError() {
        errorContainer.isHidden = true
    }

    func setSpeedBoostVisible(_ visible: Bool, rate: Float) {
        let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
        speedBoostLabel.text = "▶▶ \(formatted) 倍速中"
        UIView.animate(withDuration: 0.16) {
            self.speedBoostGlass.alpha = visible ? 1.0 : 0.0
        }
    }

    func showHUD(iconName: String, text: String, progress: Float? = nil, autoHideAfter delay: TimeInterval? = 1.0) {
        hudHideWorkItem?.cancel()
        hudIconView.image = UIImage(systemName: iconName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        hudTitleLabel.text = text
        if let progress = progress {
            hudProgressTrack.isHidden = false
            hudProgressWidthConstraint?.constant = 84 * CGFloat(min(max(progress, 0), 1))
        } else {
            hudProgressTrack.isHidden = true
            hudProgressWidthConstraint?.constant = 0
        }
        UIView.animate(withDuration: 0.14) {
            self.hudGlass.alpha = 1.0
        }
        if let delay = delay {
            let item = DispatchWorkItem { [weak self] in
                UIView.animate(withDuration: 0.22) {
                    self?.hudGlass.alpha = 0.0
                }
            }
            hudHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func hideHUD() {
        hudHideWorkItem?.cancel()
        UIView.animate(withDuration: 0.18) {
            self.hudGlass.alpha = 0.0
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
