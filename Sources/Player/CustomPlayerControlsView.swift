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

    func applyTheme(isDark: Bool) {
        effect = UIBlurEffect(style: isDark ? .systemUltraThinMaterialDark : .systemUltraThinMaterialLight)
        layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.18) : UIColor.black.withAlphaComponent(0.10)).cgColor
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
            updatePreviewVisibility()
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
                updatePreviewVisibility()
                UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.4, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.layoutTrackFrames()
                }
            }
        }
    }

    var showsPreviewPill: Bool = true {
        didSet {
            if !showsPreviewPill {
                previewPill.layer.removeAllAnimations()
                previewPill.alpha = 0
                previewPill.isHidden = true
            }
        }
    }

    static let previewDragThreshold: CGFloat = 6.0
    private var touchStartPoint: CGPoint = .zero
    private var suppressPreviewUntilDrag = false

    private var shouldShowPreviewPill: Bool {
        showsPreviewPill && isScrubbing && !suppressPreviewUntilDrag && (previewText?.isEmpty == false)
    }

    static func shouldRevealPreview(currentX: CGFloat, startX: CGFloat) -> Bool {
        abs(currentX - startX) >= previewDragThreshold
    }

    private func updatePreviewVisibility() {
        let show = shouldShowPreviewPill
        if show {
            if previewPill.isHidden || previewPill.alpha < 1 {
                previewPill.layer.removeAllAnimations()
                previewPill.isHidden = false
                UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.previewPill.alpha = 1
                    self.previewPill.transform = .identity
                }
            }
        } else if !previewPill.isHidden {
            previewPill.layer.removeAllAnimations()
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                self.previewPill.alpha = 0
                self.previewPill.transform = CGAffineTransform(translationX: 0, y: 4).scaledBy(x: 0.94, y: 0.94)
            }) { [weak self] finished in
                guard let self = self else { return }
                if finished && !self.shouldShowPreviewPill {
                    self.previewPill.isHidden = true
                }
            }
        }
    }

    var onScrubBegan: (() -> Void)?
    var onScrubChanged: ((Float) -> Void)?
    var onScrubEnded: ((Float) -> Void)?

    // Classic crisp white played track (like Apple TV / QuickTime / modern iOS players)
    var activeTrackColor: UIColor = .white {
        didSet { progressTrackView.backgroundColor = activeTrackColor }
    }

    func applyTheme(isDark: Bool) {
        if isDark {
            trackBackgroundView.backgroundColor = UIColor.white.withAlphaComponent(0.24)
            bufferedTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.46)
            activeTrackColor = .white
            thumbView.backgroundColor = .white
            thumbView.layer.shadowOpacity = 0.45
            previewLabel.textColor = .white
        } else {
            let ink = UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
            trackBackgroundView.backgroundColor = UIColor.black.withAlphaComponent(0.12)
            bufferedTrackView.backgroundColor = UIColor.black.withAlphaComponent(0.24)
            activeTrackColor = ink
            thumbView.backgroundColor = ink
            thumbView.layer.shadowOpacity = 0.22
            previewLabel.textColor = ink
        }
        previewPill.applyTheme(isDark: isDark)
    }

    private let trackBackgroundView = UIView()
    private let bufferedTrackView = UIView()
    private let progressTrackView = UIView()
    private let thumbView = UIView()
    private let previewPill = PlayerGlassCapsuleView()
    private let previewLabel = UILabel()
    private let impactGenerator = UIImpactFeedbackGenerator(style: .light)

    private var currentTrackHeight: CGFloat { isScrubbing ? 7.0 : 4.0 }
    private var currentThumbSize: CGFloat { isScrubbing ? 16.0 : 11.0 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isExclusiveTouch = true

        trackBackgroundView.backgroundColor = UIColor.white.withAlphaComponent(0.24)
        trackBackgroundView.isUserInteractionEnabled = false
        addSubview(trackBackgroundView)

        bufferedTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.46)
        bufferedTrackView.isUserInteractionEnabled = false
        addSubview(bufferedTrackView)

        progressTrackView.backgroundColor = activeTrackColor
        progressTrackView.isUserInteractionEnabled = false
        addSubview(progressTrackView)

        thumbView.backgroundColor = .white
        thumbView.layer.shadowColor = UIColor.black.cgColor
        thumbView.layer.shadowOpacity = 0.45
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
        let horizontalInset: CGFloat = 6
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
        let horizontalInset: CGFloat = 6
        let usableWidth = max(1, bounds.width - horizontalInset * 2)
        let x = touch.location(in: self).x - horizontalInset
        return Float(min(max(x / usableWidth, 0), 1))
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        touchStartPoint = touch.location(in: self)
        suppressPreviewUntilDrag = true
        isScrubbing = true
        value = value(for: touch)
        onScrubBegan?()
        onScrubChanged?(value)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isScrubbing else { return false }
        let currentX = touch.location(in: self).x
        if suppressPreviewUntilDrag && Self.shouldRevealPreview(currentX: currentX, startX: touchStartPoint.x) {
            suppressPreviewUntilDrag = false
            updatePreviewVisibility()
        }
        value = value(for: touch)
        onScrubChanged?(value)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch = touch {
            value = value(for: touch)
        }
        let finalValue = value
        suppressPreviewUntilDrag = false
        isScrubbing = false
        previewText = nil
        onScrubEnded?(finalValue)
    }

    override func cancelTracking(with event: UIEvent?) {
        let finalValue = value
        suppressPreviewUntilDrag = false
        isScrubbing = false
        previewText = nil
        onScrubEnded?(finalValue)
    }
}

final class CustomPlayerControlsView: UIView {
    // Callbacks
    var onClose: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onToggleAspect: (() -> Void)?
    var onToggleRotate: (() -> Void)?
    var onTogglePiP: (() -> Void)?
    var onToggleLock: (() -> Void)?
    var onRetry: (() -> Void)?
    var onSwitchToAudioMode: (() -> Void)?

    // Chrome containers
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    let topBar = UIView()
    let bottomBar = UIView()

    // Top bar items (generous spacing, NO AirPlay button)
    private let closeGlass = PlayerGlassCapsuleView()
    let closeButton = UIButton(type: .system)
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    private let topActionsGlass = PlayerGlassCapsuleView()
    let pipButton = UIButton(type: .system)
    let aspectButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)

    // Optional pure-audio switch chip
    private let audioModeChipGlass = PlayerGlassCapsuleView()
    private let audioModeChipButton = UIButton(type: .system)

    // Bottom bar items (NO skip buttons; times flank lower scrubber)
    let slider = CustomPlayerSlider()
    let currentTimeLabel = UILabel()
    let durationLabel = UILabel()
    private let playGlass = PlayerGlassCapsuleView()
    let playPauseButton = UIButton(type: .system)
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

        styleIconButton(pipButton, symbolName: "pip.enter", pointSize: 15)
        pipButton.addAction(UIAction { [weak self] _ in self?.onTogglePiP?() }, for: .touchUpInside)
        pipButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()

        styleIconButton(aspectButton, symbolName: "arrow.up.left.and.arrow.down.right", pointSize: 14)
        aspectButton.addAction(UIAction { [weak self] _ in self?.onToggleAspect?() }, for: .touchUpInside)

        styleIconButton(moreButton, symbolName: "ellipsis", pointSize: 16)
        moreButton.showsMenuAsPrimaryAction = true

        let rightStack = UIStackView(arrangedSubviews: [pipButton, aspectButton, moreButton])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 4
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

            closeGlass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 24),
            closeGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 16),
            closeGlass.widthAnchor.constraint(equalToConstant: 38),
            closeGlass.heightAnchor.constraint(equalToConstant: 38),

            closeButton.topAnchor.constraint(equalTo: closeGlass.contentView.topAnchor),
            closeButton.bottomAnchor.constraint(equalTo: closeGlass.contentView.bottomAnchor),
            closeButton.leadingAnchor.constraint(equalTo: closeGlass.contentView.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: closeGlass.contentView.trailingAnchor),

            titleStack.leadingAnchor.constraint(equalTo: closeGlass.trailingAnchor, constant: 14),
            titleStack.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: topActionsGlass.leadingAnchor, constant: -12),

            topActionsGlass.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -24),
            topActionsGlass.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            topActionsGlass.heightAnchor.constraint(equalToConstant: 38),

            rightStack.leadingAnchor.constraint(equalTo: topActionsGlass.contentView.leadingAnchor, constant: 6),
            rightStack.trailingAnchor.constraint(equalTo: topActionsGlass.contentView.trailingAnchor, constant: -6),
            rightStack.topAnchor.constraint(equalTo: topActionsGlass.contentView.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: topActionsGlass.contentView.bottomAnchor),

            pipButton.widthAnchor.constraint(equalToConstant: 34),
            pipButton.heightAnchor.constraint(equalToConstant: 34),
            aspectButton.widthAnchor.constraint(equalToConstant: 34),
            aspectButton.heightAnchor.constraint(equalToConstant: 34),
            moreButton.widthAnchor.constraint(equalToConstant: 34),
            moreButton.heightAnchor.constraint(equalToConstant: 34),

            audioModeChipGlass.topAnchor.constraint(equalTo: closeGlass.bottomAnchor, constant: 12),
            audioModeChipGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            audioModeChipGlass.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -12),

            audioModeChipButton.topAnchor.constraint(equalTo: audioModeChipGlass.contentView.topAnchor),
            audioModeChipButton.bottomAnchor.constraint(equalTo: audioModeChipGlass.contentView.bottomAnchor),
            audioModeChipButton.leadingAnchor.constraint(equalTo: audioModeChipGlass.contentView.leadingAnchor),
            audioModeChipButton.trailingAnchor.constraint(equalTo: audioModeChipGlass.contentView.trailingAnchor)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomBar)

        playGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(playPauseButton, symbolName: "pause.fill", pointSize: 17, weight: .bold)
        playPauseButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        playGlass.contentView.addSubview(playPauseButton)

        speedGlass.translatesAutoresizingMaskIntoConstraints = false
        speedButton.translatesAutoresizingMaskIntoConstraints = false
        speedButton.setTitle("1.0×", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        speedButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 13, bottom: 0, right: 13)
        speedButton.showsMenuAsPrimaryAction = true
        speedGlass.contentView.addSubview(speedButton)

        sourceGlass.translatesAutoresizingMaskIntoConstraints = false
        sourceGlass.isHidden = true
        sourceListButton.translatesAutoresizingMaskIntoConstraints = false
        sourceListButton.setTitle("选集", for: .normal)
        sourceListButton.setTitleColor(.white, for: .normal)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        sourceListButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 13, bottom: 0, right: 13)
        sourceListButton.showsMenuAsPrimaryAction = true
        sourceGlass.contentView.addSubview(sourceListButton)

        rotateGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(rotateButton, symbolName: "rotate.right", pointSize: 15, weight: .semibold)
        rotateButton.addAction(UIAction { [weak self] _ in self?.onToggleRotate?() }, for: .touchUpInside)
        rotateGlass.contentView.addSubview(rotateButton)

        let rightStack = UIStackView(arrangedSubviews: [sourceGlass, speedGlass, rotateGlass])
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 10

        let controlsRow = UIStackView(arrangedSubviews: [playGlass, UIView(), rightStack])
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.axis = .horizontal
        controlsRow.alignment = .center

        // Upper scrubber row with timestamps flanking both sides of the progress bar
        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        currentTimeLabel.textColor = .white
        currentTimeLabel.text = "00:00"
        currentTimeLabel.textAlignment = .left
        currentTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        currentTimeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.76)
        durationLabel.text = "00:00"
        durationLabel.textAlignment = .right
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.translatesAutoresizingMaskIntoConstraints = false

        let progressRow = UIStackView(arrangedSubviews: [currentTimeLabel, slider, durationLabel])
        progressRow.translatesAutoresizingMaskIntoConstraints = false
        progressRow.axis = .horizontal
        progressRow.alignment = .center
        progressRow.spacing = 12

        bottomBar.addSubview(progressRow)
        bottomBar.addSubview(controlsRow)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            progressRow.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 24),
            progressRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 24),
            progressRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -24),

            controlsRow.topAnchor.constraint(equalTo: progressRow.bottomAnchor, constant: 14),
            controlsRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 24),
            controlsRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -24),
            controlsRow.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -14),

            slider.heightAnchor.constraint(equalToConstant: 24),
            currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),

            playGlass.widthAnchor.constraint(equalToConstant: 42),
            playGlass.heightAnchor.constraint(equalToConstant: 42),
            playPauseButton.topAnchor.constraint(equalTo: playGlass.contentView.topAnchor),
            playPauseButton.bottomAnchor.constraint(equalTo: playGlass.contentView.bottomAnchor),
            playPauseButton.leadingAnchor.constraint(equalTo: playGlass.contentView.leadingAnchor),
            playPauseButton.trailingAnchor.constraint(equalTo: playGlass.contentView.trailingAnchor),

            sourceGlass.heightAnchor.constraint(equalToConstant: 36),
            sourceListButton.topAnchor.constraint(equalTo: sourceGlass.contentView.topAnchor),
            sourceListButton.bottomAnchor.constraint(equalTo: sourceGlass.contentView.bottomAnchor),
            sourceListButton.leadingAnchor.constraint(equalTo: sourceGlass.contentView.leadingAnchor),
            sourceListButton.trailingAnchor.constraint(equalTo: sourceGlass.contentView.trailingAnchor),

            speedGlass.heightAnchor.constraint(equalToConstant: 36),
            speedButton.topAnchor.constraint(equalTo: speedGlass.contentView.topAnchor),
            speedButton.bottomAnchor.constraint(equalTo: speedGlass.contentView.bottomAnchor),
            speedButton.leadingAnchor.constraint(equalTo: speedGlass.contentView.leadingAnchor),
            speedButton.trailingAnchor.constraint(equalTo: speedGlass.contentView.trailingAnchor),

            rotateGlass.widthAnchor.constraint(equalToConstant: 36),
            rotateGlass.heightAnchor.constraint(equalToConstant: 36),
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

            hudGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 66),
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
            leftRippleView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 92),
            rightRippleView.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -92)
        ])
    }

    private func setupLockButton() {
        lockGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(lockButton, symbolName: "lock.open", pointSize: 14, weight: .semibold)
        lockButton.addAction(UIAction { [weak self] _ in self?.onToggleLock?() }, for: .touchUpInside)
        lockGlass.contentView.addSubview(lockButton)
        addSubview(lockGlass)

        NSLayoutConstraint.activate([
            lockGlass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 24),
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
        speedBoostLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        speedBoostLabel.textColor = .white
        speedBoostLabel.text = "▶▶ 2.0× 倍速播放中"
        speedBoostGlass.contentView.addSubview(speedBoostLabel)
        addSubview(speedBoostGlass)

        NSLayoutConstraint.activate([
            speedBoostGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 66),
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
        lockButton.tintColor = locked ? .white : UIColor.white.withAlphaComponent(0.92)
        lockGlass.contentView.backgroundColor = locked ? UIColor.white.withAlphaComponent(0.24) : .clear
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

    func updateSpeedTitle(_ rate: Float) {
        let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
        speedButton.setTitle(formatted, for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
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
