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
    var onTogglePiP: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var onRetry: (() -> Void)?
    var onSelectRate: ((Float) -> Void)?
    var onToggleSpeedPicker: ((Bool) -> Void)?

    // Chrome containers
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    let topBar = UIView()
    let bottomBar = UIView()

    // Top bar items (generous spacing, NO AirPlay button, aspect moved into more menu)
    private let closeGlass = PlayerGlassCapsuleView()
    let closeButton = UIButton(type: .system)
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    private let topActionsGlass = PlayerGlassCapsuleView()
    let pipButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)
    private let networkSpeedGlass = PlayerGlassCapsuleView()
    private let networkSpeedLabel = UILabel()

    // Bottom bar items (NO skip/lock/rotate buttons; times flank lower scrubber)
    let slider = CustomPlayerSlider()
    let currentTimeLabel = UILabel()
    let durationLabel = UILabel()
    private let playGlass = PlayerGlassCapsuleView()
    let playPauseButton = UIButton(type: .system)
    private let speedGlass = PlayerGlassCapsuleView()
    let speedButton = UIButton(type: .system)
    private let sourceGlass = PlayerGlassCapsuleView()
    let sourceListButton = UIButton(type: .system)
    private let fullscreenGlass = PlayerGlassCapsuleView()
    let fullscreenButton = UIButton(type: .system)

    // Dynamic layout constraints for small-window vs fullscreen chrome
    private var topLeadingConstraint: NSLayoutConstraint?
    private var topTrailingConstraint: NSLayoutConstraint?
    private var topInsetConstraint: NSLayoutConstraint?
    private var topBottomConstraint: NSLayoutConstraint?
    private var closeWidthConstraint: NSLayoutConstraint?
    private var closeHeightConstraint: NSLayoutConstraint?
    private var topActionsHeightConstraint: NSLayoutConstraint?
    private var pipWidthConstraint: NSLayoutConstraint?
    private var pipHeightConstraint: NSLayoutConstraint?
    private var moreWidthConstraint: NSLayoutConstraint?
    private var moreHeightConstraint: NSLayoutConstraint?
    private var networkSpeedHeightConstraint: NSLayoutConstraint?
    private var networkSpeedTopConstraint: NSLayoutConstraint?
    private var progressTopConstraint: NSLayoutConstraint?
    private var progressLeadingConstraint: NSLayoutConstraint?
    private var progressTrailingConstraint: NSLayoutConstraint?
    private var currentTimeMinWidthConstraint: NSLayoutConstraint?
    private var durationMinWidthConstraint: NSLayoutConstraint?
    private var controlsTopConstraint: NSLayoutConstraint?
    private var controlsLeadingConstraint: NSLayoutConstraint?
    private var controlsTrailingConstraint: NSLayoutConstraint?
    private var controlsBottomConstraint: NSLayoutConstraint?
    private var playWidthConstraint: NSLayoutConstraint?
    private var playHeightConstraint: NSLayoutConstraint?
    private var sourceHeightConstraint: NSLayoutConstraint?
    private var speedHeightConstraint: NSLayoutConstraint?
    private var fullscreenWidthConstraint: NSLayoutConstraint?
    private var fullscreenHeightConstraint: NSLayoutConstraint?
    private var centerPlayWidthConstraint: NSLayoutConstraint?
    private var centerPlayHeightConstraint: NSLayoutConstraint?
    private var speedPickerHeightConstraint: NSLayoutConstraint?
    private var speedPickerBottomConstraint: NSLayoutConstraint?
    private var speedPickerLeadingConstraint: NSLayoutConstraint?
    private var hudTopConstraint: NSLayoutConstraint?
    private var speedBoostTopConstraint: NSLayoutConstraint?
    private var errorLeadingConstraint: NSLayoutConstraint?
    private var errorTrailingConstraint: NSLayoutConstraint?
    private var isCompactWindowMode = true

    // Floating horizontal speed picker (never covers speedButton in landscape, portrait, or window mode)
    let speedPickerGlass = PlayerGlassCapsuleView()
    private let speedPickerStack = UIStackView()
    private var speedOptionButtons: [(rate: Float, button: UIButton)] = []
    private(set) var isSpeedPickerVisible = false
    private let speedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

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
    private var isPlayingState = false
    private var isPiPActiveState = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupGradients()
        setupTopBar()
        setupBottomBar()
        setupSpeedPicker()
        setupCenterAndHUD()
        setupRipples()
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
        styleIconButton(closeButton, symbolName: "xmark", pointSize: 14, weight: .bold)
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

        styleIconButton(moreButton, symbolName: "ellipsis", pointSize: 16)
        moreButton.showsMenuAsPrimaryAction = true

        let rightStack = UIStackView(arrangedSubviews: [pipButton, moreButton])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 4
        topActionsGlass.contentView.addSubview(rightStack)

        networkSpeedGlass.translatesAutoresizingMaskIntoConstraints = false
        networkSpeedGlass.isUserInteractionEnabled = false
        networkSpeedLabel.translatesAutoresizingMaskIntoConstraints = false
        networkSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        networkSpeedLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        networkSpeedLabel.text = "0.00 MB/s"
        networkSpeedLabel.textAlignment = .center
        networkSpeedGlass.contentView.addSubview(networkSpeedLabel)

        topBar.addSubview(closeGlass)
        topBar.addSubview(titleStack)
        topBar.addSubview(topActionsGlass)
        topBar.addSubview(networkSpeedGlass)

        let topLeading = closeGlass.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8)
        let topTrailing = topActionsGlass.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8)
        let topInset = closeGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6)
        let topBottom = closeGlass.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -6)
        let closeW = closeGlass.widthAnchor.constraint(equalToConstant: 30)
        let closeH = closeGlass.heightAnchor.constraint(equalToConstant: 30)
        let actionsH = topActionsGlass.heightAnchor.constraint(equalToConstant: 30)
        let pipW = pipButton.widthAnchor.constraint(equalToConstant: 26)
        let pipH = pipButton.heightAnchor.constraint(equalToConstant: 26)
        let moreW = moreButton.widthAnchor.constraint(equalToConstant: 26)
        let moreH = moreButton.heightAnchor.constraint(equalToConstant: 26)
        let speedTop = networkSpeedGlass.topAnchor.constraint(equalTo: topActionsGlass.bottomAnchor, constant: 4)
        let speedH = networkSpeedGlass.heightAnchor.constraint(equalToConstant: 19)

        topLeadingConstraint = topLeading
        topTrailingConstraint = topTrailing
        topInsetConstraint = topInset
        topBottomConstraint = topBottom
        closeWidthConstraint = closeW
        closeHeightConstraint = closeH
        topActionsHeightConstraint = actionsH
        pipWidthConstraint = pipW
        pipHeightConstraint = pipH
        moreWidthConstraint = moreW
        moreHeightConstraint = moreH
        networkSpeedTopConstraint = speedTop
        networkSpeedHeightConstraint = speedH

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            topLeading,
            topInset,
            topBottom,
            closeW,
            closeH,

            closeButton.topAnchor.constraint(equalTo: closeGlass.contentView.topAnchor),
            closeButton.bottomAnchor.constraint(equalTo: closeGlass.contentView.bottomAnchor),
            closeButton.leadingAnchor.constraint(equalTo: closeGlass.contentView.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: closeGlass.contentView.trailingAnchor),

            titleStack.leadingAnchor.constraint(equalTo: closeGlass.trailingAnchor, constant: 8),
            titleStack.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: topActionsGlass.leadingAnchor, constant: -6),

            topTrailing,
            topActionsGlass.centerYAnchor.constraint(equalTo: closeGlass.centerYAnchor),
            actionsH,

            rightStack.leadingAnchor.constraint(equalTo: topActionsGlass.contentView.leadingAnchor, constant: 4),
            rightStack.trailingAnchor.constraint(equalTo: topActionsGlass.contentView.trailingAnchor, constant: -4),
            rightStack.topAnchor.constraint(equalTo: topActionsGlass.contentView.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: topActionsGlass.contentView.bottomAnchor),

            pipW,
            pipH,
            moreW,
            moreH,

            speedTop,
            networkSpeedGlass.trailingAnchor.constraint(equalTo: topActionsGlass.trailingAnchor),
            speedH,

            networkSpeedLabel.leadingAnchor.constraint(equalTo: networkSpeedGlass.contentView.leadingAnchor, constant: 7),
            networkSpeedLabel.trailingAnchor.constraint(equalTo: networkSpeedGlass.contentView.trailingAnchor, constant: -7),
            networkSpeedLabel.centerYAnchor.constraint(equalTo: networkSpeedGlass.contentView.centerYAnchor)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomBar)

        playGlass.translatesAutoresizingMaskIntoConstraints = false
        playGlass.contentView.backgroundColor = UIColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 0.62)
        styleIconButton(playPauseButton, symbolName: "pause.fill", pointSize: 16, weight: .bold)
        playPauseButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        playGlass.contentView.addSubview(playPauseButton)

        speedGlass.translatesAutoresizingMaskIntoConstraints = false
        speedButton.translatesAutoresizingMaskIntoConstraints = false
        speedButton.setTitle("1.0×", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        speedButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        speedButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.setSpeedPickerVisible(!self.isSpeedPickerVisible, animated: true)
            self.onToggleSpeedPicker?(self.isSpeedPickerVisible)
        }, for: .touchUpInside)
        speedGlass.contentView.addSubview(speedButton)

        sourceGlass.translatesAutoresizingMaskIntoConstraints = false
        sourceGlass.isHidden = true
        sourceListButton.translatesAutoresizingMaskIntoConstraints = false
        sourceListButton.setTitle("选集", for: .normal)
        sourceListButton.setTitleColor(.white, for: .normal)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        sourceListButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        sourceListButton.showsMenuAsPrimaryAction = true
        sourceGlass.contentView.addSubview(sourceListButton)

        fullscreenGlass.translatesAutoresizingMaskIntoConstraints = false
        styleIconButton(fullscreenButton, symbolName: "arrow.up.left.and.arrow.down.right", pointSize: 13, weight: .semibold)
        fullscreenButton.addAction(UIAction { [weak self] _ in self?.onToggleFullscreen?() }, for: .touchUpInside)
        fullscreenGlass.contentView.addSubview(fullscreenButton)

        let rightStack = UIStackView(arrangedSubviews: [sourceGlass, speedGlass, fullscreenGlass])
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 6

        let controlsRow = UIStackView(arrangedSubviews: [playGlass, UIView(), rightStack])
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.axis = .horizontal
        controlsRow.alignment = .center

        // Upper scrubber row with timestamps flanking both sides of the progress bar
        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        currentTimeLabel.textColor = .white
        currentTimeLabel.text = "00:00"
        currentTimeLabel.textAlignment = .left
        currentTimeLabel.setContentHuggingPriority(.required, for: .horizontal)
        currentTimeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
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
        progressRow.spacing = 8

        bottomBar.addSubview(progressRow)
        bottomBar.addSubview(controlsRow)

        let progTop = progressRow.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 8)
        let progLeading = progressRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8)
        let progTrailing = progressRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8)
        let ctrlTop = controlsRow.topAnchor.constraint(equalTo: progressRow.bottomAnchor, constant: 2)
        let ctrlLeading = controlsRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8)
        let ctrlTrailing = controlsRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8)
        let ctrlBottom = controlsRow.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6)
        let curMinW = currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32)
        let durMinW = durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32)
        let playW = playGlass.widthAnchor.constraint(equalToConstant: 32)
        let playH = playGlass.heightAnchor.constraint(equalToConstant: 32)
        let srcH = sourceGlass.heightAnchor.constraint(equalToConstant: 28)
        let spdH = speedGlass.heightAnchor.constraint(equalToConstant: 28)
        let fsW = fullscreenGlass.widthAnchor.constraint(equalToConstant: 30)
        let fsH = fullscreenGlass.heightAnchor.constraint(equalToConstant: 30)

        progressTopConstraint = progTop
        progressLeadingConstraint = progLeading
        progressTrailingConstraint = progTrailing
        currentTimeMinWidthConstraint = curMinW
        durationMinWidthConstraint = durMinW
        controlsTopConstraint = ctrlTop
        controlsLeadingConstraint = ctrlLeading
        controlsTrailingConstraint = ctrlTrailing
        controlsBottomConstraint = ctrlBottom
        playWidthConstraint = playW
        playHeightConstraint = playH
        sourceHeightConstraint = srcH
        speedHeightConstraint = spdH
        fullscreenWidthConstraint = fsW
        fullscreenHeightConstraint = fsH

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            progTop,
            progLeading,
            progTrailing,

            ctrlTop,
            ctrlLeading,
            ctrlTrailing,
            ctrlBottom,

            slider.heightAnchor.constraint(equalToConstant: 22),
            curMinW,
            durMinW,

            playW,
            playH,
            playPauseButton.topAnchor.constraint(equalTo: playGlass.contentView.topAnchor),
            playPauseButton.bottomAnchor.constraint(equalTo: playGlass.contentView.bottomAnchor),
            playPauseButton.leadingAnchor.constraint(equalTo: playGlass.contentView.leadingAnchor),
            playPauseButton.trailingAnchor.constraint(equalTo: playGlass.contentView.trailingAnchor),

            srcH,
            sourceListButton.topAnchor.constraint(equalTo: sourceGlass.contentView.topAnchor),
            sourceListButton.bottomAnchor.constraint(equalTo: sourceGlass.contentView.bottomAnchor),
            sourceListButton.leadingAnchor.constraint(equalTo: sourceGlass.contentView.leadingAnchor),
            sourceListButton.trailingAnchor.constraint(equalTo: sourceGlass.contentView.trailingAnchor),

            spdH,
            speedButton.topAnchor.constraint(equalTo: speedGlass.contentView.topAnchor),
            speedButton.bottomAnchor.constraint(equalTo: speedGlass.contentView.bottomAnchor),
            speedButton.leadingAnchor.constraint(equalTo: speedGlass.contentView.leadingAnchor),
            speedButton.trailingAnchor.constraint(equalTo: speedGlass.contentView.trailingAnchor),

            fsW,
            fsH,
            fullscreenButton.topAnchor.constraint(equalTo: fullscreenGlass.contentView.topAnchor),
            fullscreenButton.bottomAnchor.constraint(equalTo: fullscreenGlass.contentView.bottomAnchor),
            fullscreenButton.leadingAnchor.constraint(equalTo: fullscreenGlass.contentView.leadingAnchor),
            fullscreenButton.trailingAnchor.constraint(equalTo: fullscreenGlass.contentView.trailingAnchor)
        ])
    }

    private func setupSpeedPicker() {
        speedPickerGlass.translatesAutoresizingMaskIntoConstraints = false
        speedPickerGlass.alpha = 0
        speedPickerGlass.isHidden = true
        speedPickerGlass.isUserInteractionEnabled = false

        speedPickerStack.translatesAutoresizingMaskIntoConstraints = false
        speedPickerStack.axis = .horizontal
        speedPickerStack.alignment = .center
        speedPickerStack.spacing = 1
        speedPickerStack.distribution = .fill

        speedOptionButtons.removeAll()
        for rate in speedRates {
            let btn = UIButton(type: .system)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.setTitle(Self.formatRateText(rate), for: .normal)
            btn.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
            btn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 4.5, bottom: 0, right: 4.5)
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            btn.layer.cornerRadius = 13
            btn.layer.cornerCurve = .continuous
            btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
            btn.addAction(UIAction { [weak self] _ in
                guard let self = self else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
                self.setSpeedPickerVisible(false, animated: true)
                self.onSelectRate?(rate)
            }, for: .touchUpInside)
            speedPickerStack.addArrangedSubview(btn)
            speedOptionButtons.append((rate: rate, button: btn))
        }

        speedPickerGlass.contentView.addSubview(speedPickerStack)
        addSubview(speedPickerGlass)

        let spBottom = speedPickerGlass.bottomAnchor.constraint(equalTo: speedGlass.topAnchor, constant: -6)
        let spLeading = speedPickerGlass.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 6)
        let spHeight = speedPickerGlass.heightAnchor.constraint(equalToConstant: 34)
        speedPickerBottomConstraint = spBottom
        speedPickerLeadingConstraint = spLeading
        speedPickerHeightConstraint = spHeight

        NSLayoutConstraint.activate([
            spBottom,
            speedPickerGlass.trailingAnchor.constraint(equalTo: speedGlass.trailingAnchor),
            spLeading,
            spHeight,

            speedPickerStack.leadingAnchor.constraint(equalTo: speedPickerGlass.contentView.leadingAnchor, constant: 4),
            speedPickerStack.trailingAnchor.constraint(equalTo: speedPickerGlass.contentView.trailingAnchor, constant: -4),
            speedPickerStack.centerYAnchor.constraint(equalTo: speedPickerGlass.contentView.centerYAnchor)
        ])
    }

    private static func formatRateText(_ rate: Float) -> String {
        abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
    }

    func setSpeedPickerVisible(_ visible: Bool, animated: Bool = true) {
        isSpeedPickerVisible = visible
        speedPickerGlass.layer.removeAllAnimations()
        if visible {
            speedPickerGlass.isHidden = false
            speedPickerGlass.isUserInteractionEnabled = true
            if animated {
                speedPickerGlass.alpha = 0
                speedPickerGlass.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.94, y: 0.94)
                UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.3, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.speedPickerGlass.alpha = 1
                    self.speedPickerGlass.transform = .identity
                }
            } else {
                speedPickerGlass.alpha = 1
                speedPickerGlass.transform = .identity
            }
        } else {
            speedPickerGlass.isUserInteractionEnabled = false
            if animated {
                UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.speedPickerGlass.alpha = 0
                    self.speedPickerGlass.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.94, y: 0.94)
                }) { [weak self] finished in
                    guard let self = self else { return }
                    if finished && !self.isSpeedPickerVisible {
                        self.speedPickerGlass.isHidden = true
                    }
                }
            } else {
                speedPickerGlass.alpha = 0
                speedPickerGlass.isHidden = true
            }
        }
    }

    private func setupCenterAndHUD() {
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        addSubview(loadingIndicator)

        centerPlayGlass.translatesAutoresizingMaskIntoConstraints = false
        centerPlayGlass.contentView.backgroundColor = UIColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 0.62)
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

        let hudTop = hudGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 44)
        hudTopConstraint = hudTop
        let cpW = centerPlayGlass.widthAnchor.constraint(equalToConstant: 46)
        let cpH = centerPlayGlass.heightAnchor.constraint(equalToConstant: 46)
        centerPlayWidthConstraint = cpW
        centerPlayHeightConstraint = cpH
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),

            centerPlayGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerPlayGlass.centerYAnchor.constraint(equalTo: centerYAnchor),
            cpW,
            cpH,
            centerPlayButton.topAnchor.constraint(equalTo: centerPlayGlass.contentView.topAnchor),
            centerPlayButton.bottomAnchor.constraint(equalTo: centerPlayGlass.contentView.bottomAnchor),
            centerPlayButton.leadingAnchor.constraint(equalTo: centerPlayGlass.contentView.leadingAnchor),
            centerPlayButton.trailingAnchor.constraint(equalTo: centerPlayGlass.contentView.trailingAnchor),

            hudTop,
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
        let leftCenter = NSLayoutConstraint(item: leftRippleView, attribute: .centerX, relatedBy: .equal, toItem: self, attribute: .centerX, multiplier: 0.42, constant: 0)
        leftCenter.priority = .defaultHigh
        let rightCenter = NSLayoutConstraint(item: rightRippleView, attribute: .centerX, relatedBy: .equal, toItem: self, attribute: .centerX, multiplier: 1.58, constant: 0)
        rightCenter.priority = .defaultHigh
        NSLayoutConstraint.activate([
            leftCenter,
            rightCenter,
            leftRippleView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            rightRippleView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)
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

        let boostTop = speedBoostGlass.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 52)
        speedBoostTopConstraint = boostTop
        NSLayoutConstraint.activate([
            boostTop,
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

        let errLeading = errorContainer.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 14)
        let errTrailing = errorContainer.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -14)
        errorLeadingConstraint = errLeading
        errorTrailingConstraint = errTrailing

        NSLayoutConstraint.activate([
            errorContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            errorContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            errorContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 290),
            errLeading,
            errTrailing,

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
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0
        if !visible && isSpeedPickerVisible {
            setSpeedPickerVisible(false, animated: animated)
        }

        let apply = {
            self.topBar.alpha = targetAlpha
            self.bottomBar.alpha = targetAlpha
            if !visible {
                self.centerPlayGlass.alpha = 0
            } else {
                self.centerPlayGlass.alpha = self.centerPlayGlass.isHidden ? 0 : 1
            }
        }
        let finish: (Bool) -> Void = { _ in
            self.topBar.isUserInteractionEnabled = visible
            self.bottomBar.isUserInteractionEnabled = visible
        }

        if animated {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction], animations: apply, completion: finish)
        } else {
            apply()
            finish(true)
        }
    }

    func updateSourceListVisibility(count: Int) {
        sourceGlass.isHidden = count <= 1
        if count > 1 {
            sourceListButton.setTitle("选集 \(count)", for: .normal)
        }
    }

    func updatePlayingState(isPlaying: Bool, isBuffering: Bool) {
        isPlayingState = isPlaying
        let iconName = isPlaying ? "pause.fill" : "play.fill"
        let ptSize: CGFloat = isCompactWindowMode ? 13.5 : 17
        let cfg = UIImage.SymbolConfiguration(pointSize: ptSize, weight: .bold)
        playPauseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        centerPlayGlass.isHidden = isPlaying || isBuffering || !errorContainer.isHidden
        centerPlayGlass.alpha = (!centerPlayGlass.isHidden && areControlsVisible) ? 1 : 0
    }

    func updateSpeedTitle(_ rate: Float) {
        let formatted = Self.formatRateText(rate)
        speedButton.setTitle(formatted, for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        let darkInk = UIColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0)
        for entry in speedOptionButtons {
            let isSelected = abs(entry.rate - rate) < 0.01
            entry.button.backgroundColor = isSelected ? .white : .clear
            entry.button.setTitleColor(isSelected ? darkInk : UIColor.white.withAlphaComponent(0.88), for: .normal)
        }
    }

    func applyLayoutMode(isFullscreen: Bool) {
        isCompactWindowMode = !isFullscreen
        let hMargin: CGFloat = isFullscreen ? 24 : 8
        topLeadingConstraint?.constant = hMargin
        topTrailingConstraint?.constant = -hMargin
        topInsetConstraint?.constant = isFullscreen ? 16 : 6
        topBottomConstraint?.constant = isFullscreen ? -14 : -6
        closeWidthConstraint?.constant = isFullscreen ? 36 : 30
        closeHeightConstraint?.constant = isFullscreen ? 36 : 30
        topActionsHeightConstraint?.constant = isFullscreen ? 36 : 30
        pipWidthConstraint?.constant = isFullscreen ? 32 : 26
        pipHeightConstraint?.constant = isFullscreen ? 32 : 26
        moreWidthConstraint?.constant = isFullscreen ? 32 : 26
        moreHeightConstraint?.constant = isFullscreen ? 32 : 26
        networkSpeedTopConstraint?.constant = isFullscreen ? 6 : 4
        networkSpeedHeightConstraint?.constant = isFullscreen ? 22 : 19
        networkSpeedLabel.font = .monospacedDigitSystemFont(ofSize: isFullscreen ? 10.5 : 9.5, weight: .semibold)
        titleLabel.font = .systemFont(ofSize: isFullscreen ? 15 : 12.5, weight: .semibold)
        subtitleLabel.isHidden = !isFullscreen

        progressTopConstraint?.constant = isFullscreen ? 14 : 8
        progressLeadingConstraint?.constant = hMargin
        progressTrailingConstraint?.constant = -hMargin
        currentTimeMinWidthConstraint?.constant = isFullscreen ? 40 : 30
        durationMinWidthConstraint?.constant = isFullscreen ? 40 : 30
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: isFullscreen ? 12 : 10, weight: .semibold)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: isFullscreen ? 12 : 10, weight: .medium)

        controlsTopConstraint?.constant = isFullscreen ? 4 : 2
        controlsLeadingConstraint?.constant = hMargin
        controlsTrailingConstraint?.constant = -hMargin
        controlsBottomConstraint?.constant = isFullscreen ? -2 : -6
        playWidthConstraint?.constant = isFullscreen ? 40 : 32
        playHeightConstraint?.constant = isFullscreen ? 40 : 32
        sourceHeightConstraint?.constant = isFullscreen ? 36 : 28
        speedHeightConstraint?.constant = isFullscreen ? 36 : 28
        fullscreenWidthConstraint?.constant = isFullscreen ? 36 : 30
        fullscreenHeightConstraint?.constant = isFullscreen ? 36 : 30
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: isFullscreen ? 12.5 : 11, weight: .semibold)
        speedButton.contentEdgeInsets = isFullscreen ? UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12) : UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: isFullscreen ? 12.5 : 11, weight: .semibold)
        sourceListButton.contentEdgeInsets = isFullscreen ? UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12) : UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)

        centerPlayWidthConstraint?.constant = isFullscreen ? 62 : 46
        centerPlayHeightConstraint?.constant = isFullscreen ? 62 : 46
        centerPlayButton.setImage(
            UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 24 : 18, weight: .bold)),
            for: .normal
        )

        speedPickerHeightConstraint?.constant = isFullscreen ? 40 : 32
        speedPickerBottomConstraint?.constant = isFullscreen ? -10 : -6
        speedPickerLeadingConstraint?.constant = isFullscreen ? 16 : 6
        speedPickerStack.spacing = isFullscreen ? 2 : 1
        for entry in speedOptionButtons {
            entry.button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: isFullscreen ? 11 : 9.5, weight: .semibold)
            entry.button.contentEdgeInsets = isFullscreen
                ? UIEdgeInsets(top: 0, left: 5.5, bottom: 0, right: 5.5)
                : UIEdgeInsets(top: 0, left: 3.5, bottom: 0, right: 3.5)
        }

        hudTopConstraint?.constant = isFullscreen ? 66 : 42
        speedBoostTopConstraint?.constant = isFullscreen ? 66 : 42
        errorLeadingConstraint?.constant = isFullscreen ? 28 : 12
        errorTrailingConstraint?.constant = isFullscreen ? -28 : -12

        let fsSymbol = isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fullscreenButton.setImage(
            UIImage(systemName: fsSymbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 14 : 12, weight: .semibold)),
            for: .normal
        )
        let closeSymbol = isFullscreen ? "chevron.left" : "xmark"
        closeButton.setImage(
            UIImage(systemName: closeSymbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 16 : 12.5, weight: .bold)),
            for: .normal
        )
        pipButton.setImage(
            UIImage(systemName: isPiPActiveState ? "pip.exit" : "pip.enter",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 15 : 12.5, weight: .semibold)),
            for: .normal
        )
        moreButton.setImage(
            UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 16 : 13.5, weight: .semibold)),
            for: .normal
        )
        playPauseButton.setImage(
            UIImage(systemName: isPlayingState ? "pause.fill" : "play.fill",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 17 : 13.5, weight: .bold)),
            for: .normal
        )
    }

    func updateNetworkSpeed(bytesPerSecond: Double, isHidden: Bool = false) {
        networkSpeedGlass.isHidden = isHidden
        if !isHidden {
            networkSpeedLabel.text = CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: bytesPerSecond)
        }
    }

    func updatePiPIcon(isActive: Bool) {
        isPiPActiveState = isActive
        let name = isActive ? "pip.exit" : "pip.enter"
        let cfg = UIImage.SymbolConfiguration(pointSize: isCompactWindowMode ? 12.5 : 15, weight: .semibold)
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
