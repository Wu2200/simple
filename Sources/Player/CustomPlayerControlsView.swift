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
        thumbView.layer.shadowPath = UIBezierPath(ovalIn: thumbView.bounds).cgPath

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

final class FloatingSeekProgressView: UIView {
    private let headerRow = UIStackView()
    private let currentLabel = UILabel()
    private let separatorLabel = UILabel()
    private let durationLabel = UILabel()
    private let deltaPill = UIView()
    private let deltaLabel = UILabel()

    private let trackContainer = UIView()
    private let trackBgView = UIView()
    private let bufferedView = UIView()
    private let playedView = UIView()
    private let originTickView = UIView()
    private let thumbView = UIView()

    private var startProgress: Float = 0
    private var currentProgress: Float = 0
    private var bufferedProgress: Float = 0
    private var hasKnownDuration = true
    private var isCompactMode = false
    private var hideWorkItem: DispatchWorkItem?
    private var isShowing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        alpha = 0
        isHidden = true

        currentLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .bold)
        currentLabel.textColor = .white
        currentLabel.layer.shadowColor = UIColor.black.cgColor
        currentLabel.layer.shadowOpacity = 0.85
        currentLabel.layer.shadowRadius = 4
        currentLabel.layer.shadowOffset = CGSize(width: 0, height: 1)

        separatorLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        separatorLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        separatorLabel.text = "/"
        separatorLabel.layer.shadowColor = UIColor.black.cgColor
        separatorLabel.layer.shadowOpacity = 0.75
        separatorLabel.layer.shadowRadius = 3
        separatorLabel.layer.shadowOffset = CGSize(width: 0, height: 1)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        durationLabel.layer.shadowColor = UIColor.black.cgColor
        durationLabel.layer.shadowOpacity = 0.75
        durationLabel.layer.shadowRadius = 3
        durationLabel.layer.shadowOffset = CGSize(width: 0, height: 1)

        deltaPill.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        deltaPill.layer.cornerCurve = .continuous
        deltaPill.layer.borderWidth = 0.6
        deltaPill.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        deltaPill.layer.shadowColor = UIColor.black.cgColor
        deltaPill.layer.shadowRadius = 4
        deltaPill.layer.shadowOpacity = 0.35
        deltaPill.layer.shadowOffset = CGSize(width: 0, height: 1)

        deltaLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        deltaLabel.textColor = .white
        deltaLabel.textAlignment = .center
        deltaLabel.translatesAutoresizingMaskIntoConstraints = false
        deltaPill.addSubview(deltaLabel)

        let timeStack = UIStackView(arrangedSubviews: [currentLabel, separatorLabel, durationLabel])
        timeStack.axis = .horizontal
        timeStack.alignment = .firstBaseline
        timeStack.spacing = 4

        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 10
        headerRow.addArrangedSubview(timeStack)
        headerRow.addArrangedSubview(deltaPill)
        addSubview(headerRow)

        trackContainer.translatesAutoresizingMaskIntoConstraints = false
        trackContainer.clipsToBounds = false
        addSubview(trackContainer)

        trackBgView.backgroundColor = UIColor.white.withAlphaComponent(0.24)
        trackBgView.layer.shadowColor = UIColor.black.cgColor
        trackBgView.layer.shadowOpacity = 0.4
        trackBgView.layer.shadowRadius = 4
        trackBgView.layer.shadowOffset = CGSize(width: 0, height: 1)
        trackContainer.addSubview(trackBgView)

        bufferedView.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        trackContainer.addSubview(bufferedView)

        playedView.backgroundColor = .white
        trackContainer.addSubview(playedView)

        originTickView.backgroundColor = UIColor.white.withAlphaComponent(0.75)
        originTickView.layer.shadowColor = UIColor.black.cgColor
        originTickView.layer.shadowOpacity = 0.5
        originTickView.layer.shadowRadius = 2
        originTickView.layer.shadowOffset = .zero
        trackContainer.addSubview(originTickView)

        thumbView.backgroundColor = .white
        thumbView.layer.shadowColor = UIColor.black.cgColor
        thumbView.layer.shadowOpacity = 0.45
        thumbView.layer.shadowRadius = 4
        thumbView.layer.shadowOffset = CGSize(width: 0, height: 1)
        trackContainer.addSubview(thumbView)

        NSLayoutConstraint.activate([
            deltaLabel.topAnchor.constraint(equalTo: deltaPill.topAnchor, constant: 3),
            deltaLabel.bottomAnchor.constraint(equalTo: deltaPill.bottomAnchor, constant: -3),
            deltaLabel.leadingAnchor.constraint(equalTo: deltaPill.leadingAnchor, constant: 8),
            deltaLabel.trailingAnchor.constraint(equalTo: deltaPill.trailingAnchor, constant: -8),

            headerRow.topAnchor.constraint(equalTo: topAnchor),
            headerRow.centerXAnchor.constraint(equalTo: centerXAnchor),

            trackContainer.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 10),
            trackContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            trackContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            trackContainer.heightAnchor.constraint(equalToConstant: 20),
            trackContainer.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func applyCompactMode(_ compact: Bool) {
        isCompactMode = compact
        currentLabel.font = .monospacedDigitSystemFont(ofSize: compact ? 11.5 : 16, weight: .bold)
        separatorLabel.font = .monospacedDigitSystemFont(ofSize: compact ? 9.5 : 13, weight: .medium)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: compact ? 9.5 : 13, weight: .medium)
        deltaLabel.font = .monospacedDigitSystemFont(ofSize: compact ? 9.5 : 12, weight: .bold)
        headerRow.spacing = compact ? 6 : 10
        setNeedsLayout()
    }

    func update(
        targetTime: TimeInterval,
        startTime: TimeInterval,
        duration: TimeInterval,
        bufferedProgress: Float
    ) {
        hideWorkItem?.cancel()
        hideWorkItem = nil

        hasKnownDuration = duration > 0
        self.bufferedProgress = min(max(bufferedProgress, 0), 1)

        if hasKnownDuration {
            startProgress = Float(min(max(startTime / duration, 0), 1))
            currentProgress = Float(min(max(targetTime / duration, 0), 1))
        } else {
            startProgress = 0
            currentProgress = 0
        }

        let diff = targetTime - startTime
        let roundedDiff = Int(diff.rounded())

        currentLabel.text = CustomPlayerMediaItem.formatTime(targetTime)
        if hasKnownDuration {
            separatorLabel.isHidden = false
            durationLabel.isHidden = false
            durationLabel.text = CustomPlayerMediaItem.formatTime(duration)
        } else {
            separatorLabel.isHidden = true
            durationLabel.isHidden = true
        }

        if roundedDiff == 0 {
            deltaLabel.text = "0s"
        } else if roundedDiff > 0 {
            deltaLabel.text = "+\(roundedDiff)s"
        } else {
            deltaLabel.text = "\(roundedDiff)s"
        }

        trackContainer.isHidden = !hasKnownDuration
        setNeedsLayout()
        layoutIfNeeded()

        if !isShowing || isHidden || alpha < 0.99 {
            isShowing = true
            layer.removeAllAnimations()
            isHidden = false
            transform = CGAffineTransform(translationX: 0, y: 10).scaledBy(x: 0.94, y: 0.94)
            UIView.animate(
                withDuration: 0.20,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.35,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.alpha = 1
                self.transform = .identity
            }
        }
    }

    func hide(after delay: TimeInterval = 0, animated: Bool = true) {
        hideWorkItem?.cancel()
        hideWorkItem = nil

        let performHide = { [weak self] in
            guard let self = self else { return }
            self.isShowing = false
            guard animated else {
                self.layer.removeAllAnimations()
                self.alpha = 0
                self.transform = .identity
                self.isHidden = true
                return
            }
            self.layer.removeAllAnimations()
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseIn, .allowUserInteraction],
                animations: {
                    self.alpha = 0
                    self.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.96, y: 0.96)
                },
                completion: { finished in
                    if finished && !self.isShowing {
                        self.isHidden = true
                        self.transform = .identity
                    }
                }
            )
        }

        if delay > 0 && animated {
            let item = DispatchWorkItem(block: performHide)
            hideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        } else {
            performHide()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        deltaPill.layer.cornerRadius = deltaPill.bounds.height / 2

        let trackH: CGFloat = isCompactMode ? 3.0 : 4.0
        let inset: CGFloat = 8
        let usableW = max(1, trackContainer.bounds.width - inset * 2)
        let centerY = trackContainer.bounds.height / 2

        trackBgView.frame = CGRect(x: inset, y: centerY - trackH / 2, width: usableW, height: trackH)
        trackBgView.layer.cornerRadius = trackH / 2
        trackBgView.layer.shadowPath = UIBezierPath(roundedRect: trackBgView.bounds, cornerRadius: trackH / 2).cgPath

        bufferedView.frame = CGRect(x: inset, y: centerY - trackH / 2, width: usableW * CGFloat(bufferedProgress), height: trackH)
        bufferedView.layer.cornerRadius = trackH / 2

        let playedW = max(0, usableW * CGFloat(currentProgress))
        playedView.frame = CGRect(x: inset, y: centerY - trackH / 2, width: playedW, height: trackH)
        playedView.layer.cornerRadius = trackH / 2

        let tickH: CGFloat = isCompactMode ? 7.5 : 9.0
        let tickX = inset + usableW * CGFloat(startProgress)
        originTickView.frame = CGRect(x: tickX - 0.75, y: centerY - tickH / 2, width: 1.5, height: tickH)
        originTickView.layer.cornerRadius = 0.75
        originTickView.layer.shadowPath = UIBezierPath(roundedRect: originTickView.bounds, cornerRadius: 0.75).cgPath
        originTickView.isHidden = abs(currentProgress - startProgress) < 0.008

        let thumbX = inset + usableW * CGFloat(currentProgress)
        let thumbSize: CGFloat = isCompactMode ? 9.0 : 11.0
        thumbView.frame = CGRect(x: thumbX - thumbSize / 2, y: centerY - thumbSize / 2, width: thumbSize, height: thumbSize)
        thumbView.layer.cornerRadius = thumbSize / 2
        thumbView.layer.shadowPath = UIBezierPath(ovalIn: thumbView.bounds).cgPath

        CATransaction.commit()
    }
}

final class CustomPlayerControlsView: UIView {
    // Callbacks
    var onClose: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onTogglePiP: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var onRetry: (() -> Void)?
    var onControlsVisibilityChanged: ((Bool) -> Void)?

    // Chrome containers
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    let topBar = UIView()
    let bottomBar = UIView()

    // Fullscreen top status strip (WiFi + speed + resolution | Clock | Battery % + icon)
    private let statusStripView = UIView()
    private let networkIconView = UIImageView()
    private let statusSpeedLabel = UILabel()
    private let statusResolutionLabel = UILabel()
    private let clockLabel = UILabel()
    private let batteryPercentLabel = UILabel()
    private let batteryIconView = UIImageView()

    // Top bar items (bare icon buttons without background capsules)
    let closeButton = UIButton(type: .system)
    let titleLabel = UILabel()
    let subtitleLabel = UILabel()
    let pipButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)

    // Compact small-window chrome (top-left speed + resolution, top-right bare close X, bottom-right bare fullscreen)
    private let miniMetaStack = UIStackView()
    private let miniSpeedLabel = UILabel()
    private let miniResolutionLabel = UILabel()
    let miniCloseButton = UIButton(type: .system)
    private var isNetworkSpeedHidden = false
    private var currentResolutionText = ""

    // Bottom bar items (speed moved into `...` menu; small window shows only fullscreen button)
    private var progressRow = UIStackView()
    let slider = CustomPlayerSlider()
    let currentTimeLabel = UILabel()
    let durationLabel = UILabel()
    let playPauseButton = UIButton(type: .system)
    let sourceListButton = UIButton(type: .system)
    let fullscreenButton = UIButton(type: .system)

    // Special floating seek progress bar shown when swiping while menus are hidden
    private let floatingSeekView = FloatingSeekProgressView()
    private var floatingSeekBottomConstraint: NSLayoutConstraint?
    private var floatingSeekWidthConstraint: NSLayoutConstraint?
    private var floatingSeekMaxWidthConstraint: NSLayoutConstraint?

    // Dynamic layout constraints
    private var hudTopConstraint: NSLayoutConstraint?
    private var speedBoostTopConstraint: NSLayoutConstraint?
    private var errorLeadingConstraint: NSLayoutConstraint?
    private var errorTrailingConstraint: NSLayoutConstraint?
    private var isCompactWindowMode = true

    // Loading indicator (no center pause/play button)
    let loadingIndicator = UIActivityIndicatorView(style: .large)

    // Double-tap seek ripples
    private let leftRippleView = PlayerGlassCapsuleView()
    private let leftRippleLabel = UILabel()
    private let rightRippleView = PlayerGlassCapsuleView()
    private let rightRippleLabel = UILabel()

    // Sleek Top Pill HUD (Brightness / Volume / Aspect / Copy / Speed)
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
    private let errorCloseButton = UIButton(type: .system)

    private(set) var areControlsVisible = true
    private var isPlayingState = false
    private var isPiPActiveState = false
    private var sourceCandidateCount = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupGradients()
        setupTopBar()
        setupMiniSpeedBadge()
        setupBottomBar()
        setupCenterAndHUD()
        setupFloatingSeekView()
        setupRipples()
        setupSpeedBoostPill()
        setupErrorView()
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topGradientLayer.frame = topBar.bounds
        bottomGradientLayer.frame = bottomBar.bounds
        CATransaction.commit()
    }

    private func setupGradients() {
        // Multi-stop ease-out scrims reduce banding and dark-scene muddiness
        topGradientLayer.colors = [
            UIColor.black.withAlphaComponent(0.68).cgColor,
            UIColor.black.withAlphaComponent(0.46).cgColor,
            UIColor.black.withAlphaComponent(0.26).cgColor,
            UIColor.black.withAlphaComponent(0.11).cgColor,
            UIColor.black.withAlphaComponent(0.03).cgColor,
            UIColor.clear.cgColor
        ]
        topGradientLayer.locations = [0.0, 0.22, 0.46, 0.68, 0.86, 1.0]
        topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        topBar.layer.insertSublayer(topGradientLayer, at: 0)

        bottomGradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.03).cgColor,
            UIColor.black.withAlphaComponent(0.12).cgColor,
            UIColor.black.withAlphaComponent(0.29).cgColor,
            UIColor.black.withAlphaComponent(0.52).cgColor,
            UIColor.black.withAlphaComponent(0.76).cgColor
        ]
        bottomGradientLayer.locations = [0.0, 0.16, 0.36, 0.58, 0.80, 1.0]
        bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        bottomBar.layer.insertSublayer(bottomGradientLayer, at: 0)
    }

    private func applyControlShadow(to view: UIView, opacity: Float = 0.72, radius: CGFloat = 3.5) {
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = opacity
        view.layer.shadowRadius = radius
        view.layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    private func styleIconButton(_ button: UIButton, symbolName: String, pointSize: CGFloat = 17, weight: UIImage.SymbolWeight = .semibold) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = .clear
        button.tintColor = .white
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        button.setImage(UIImage(systemName: symbolName, withConfiguration: cfg), for: .normal)
        applyControlShadow(to: button)
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        // Status strip at the very top of fullscreen player (WiFi + speed | Clock | Battery % + icon)
        statusStripView.translatesAutoresizingMaskIntoConstraints = false
        statusStripView.isUserInteractionEnabled = false

        networkIconView.translatesAutoresizingMaskIntoConstraints = false
        networkIconView.tintColor = UIColor.white.withAlphaComponent(0.95)
        networkIconView.contentMode = .scaleAspectFit
        networkIconView.image = UIImage(
            systemName: "wifi",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )

        statusSpeedLabel.translatesAutoresizingMaskIntoConstraints = false
        statusSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        statusSpeedLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        statusSpeedLabel.text = "0.00 MB/s"

        statusResolutionLabel.translatesAutoresizingMaskIntoConstraints = false
        statusResolutionLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        statusResolutionLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        statusResolutionLabel.isHidden = true

        let leftStatusStack = UIStackView(arrangedSubviews: [networkIconView, statusSpeedLabel, statusResolutionLabel])
        leftStatusStack.translatesAutoresizingMaskIntoConstraints = false
        leftStatusStack.axis = .horizontal
        leftStatusStack.alignment = .center
        leftStatusStack.spacing = 6

        clockLabel.translatesAutoresizingMaskIntoConstraints = false
        clockLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        clockLabel.textColor = UIColor.white.withAlphaComponent(0.96)
        clockLabel.textAlignment = .center
        clockLabel.text = "--:--"

        batteryPercentLabel.translatesAutoresizingMaskIntoConstraints = false
        batteryPercentLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        batteryPercentLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        batteryPercentLabel.text = ""

        batteryIconView.translatesAutoresizingMaskIntoConstraints = false
        batteryIconView.tintColor = UIColor.white.withAlphaComponent(0.95)
        batteryIconView.contentMode = .scaleAspectFit
        batteryIconView.image = UIImage(
            systemName: "battery.100",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        )

        let rightStatusStack = UIStackView(arrangedSubviews: [batteryPercentLabel, batteryIconView])
        rightStatusStack.translatesAutoresizingMaskIntoConstraints = false
        rightStatusStack.axis = .horizontal
        rightStatusStack.alignment = .center
        rightStatusStack.spacing = 4

        statusStripView.addSubview(leftStatusStack)
        statusStripView.addSubview(clockLabel)
        statusStripView.addSubview(rightStatusStack)

        styleIconButton(closeButton, symbolName: "chevron.left", pointSize: 19, weight: .semibold)
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.text = "视频播放"
        applyControlShadow(to: titleLabel, opacity: 0.65, radius: 3)

        subtitleLabel.isHidden = true

        styleIconButton(pipButton, symbolName: "pip.enter", pointSize: 17, weight: .medium)
        pipButton.addAction(UIAction { [weak self] _ in self?.onTogglePiP?() }, for: .touchUpInside)
        pipButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()

        styleIconButton(moreButton, symbolName: "ellipsis", pointSize: 18, weight: .semibold)
        moreButton.showsMenuAsPrimaryAction = true

        let rightStack = UIStackView(arrangedSubviews: [pipButton, moreButton])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 8

        topBar.addSubview(statusStripView)
        topBar.addSubview(closeButton)
        topBar.addSubview(titleLabel)
        topBar.addSubview(rightStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            statusStripView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6),
            statusStripView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 20),
            statusStripView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -20),
            statusStripView.heightAnchor.constraint(equalToConstant: 18),

            leftStatusStack.leadingAnchor.constraint(equalTo: statusStripView.leadingAnchor),
            leftStatusStack.centerYAnchor.constraint(equalTo: statusStripView.centerYAnchor),
            networkIconView.widthAnchor.constraint(equalToConstant: 15),
            networkIconView.heightAnchor.constraint(equalToConstant: 14),

            clockLabel.centerXAnchor.constraint(equalTo: statusStripView.centerXAnchor),
            clockLabel.centerYAnchor.constraint(equalTo: statusStripView.centerYAnchor),

            rightStatusStack.trailingAnchor.constraint(equalTo: statusStripView.trailingAnchor),
            rightStatusStack.centerYAnchor.constraint(equalTo: statusStripView.centerYAnchor),
            batteryIconView.widthAnchor.constraint(equalToConstant: 20),
            batteryIconView.heightAnchor.constraint(equalToConstant: 14),

            closeButton.topAnchor.constraint(equalTo: statusStripView.bottomAnchor, constant: 6),
            closeButton.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
            closeButton.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -10),
            closeButton.widthAnchor.constraint(equalToConstant: 36),
            closeButton.heightAnchor.constraint(equalToConstant: 36),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -12),

            rightStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
            rightStack.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),

            pipButton.widthAnchor.constraint(equalToConstant: 36),
            pipButton.heightAnchor.constraint(equalToConstant: 36),
            moreButton.widthAnchor.constraint(equalToConstant: 36),
            moreButton.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func setupMiniSpeedBadge() {
        miniMetaStack.translatesAutoresizingMaskIntoConstraints = false
        miniMetaStack.isUserInteractionEnabled = false
        miniMetaStack.axis = .horizontal
        miniMetaStack.alignment = .center
        miniMetaStack.spacing = 6

        miniSpeedLabel.translatesAutoresizingMaskIntoConstraints = false
        miniSpeedLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        miniSpeedLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        miniSpeedLabel.text = "0.00 MB/s"
        miniSpeedLabel.textAlignment = .left
        applyControlShadow(to: miniSpeedLabel, opacity: 0.85, radius: 3)

        miniResolutionLabel.translatesAutoresizingMaskIntoConstraints = false
        miniResolutionLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        miniResolutionLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        miniResolutionLabel.isHidden = true
        applyControlShadow(to: miniResolutionLabel, opacity: 0.85, radius: 3)

        miniMetaStack.addArrangedSubview(miniSpeedLabel)
        miniMetaStack.addArrangedSubview(miniResolutionLabel)
        addSubview(miniMetaStack)

        styleIconButton(miniCloseButton, symbolName: "xmark", pointSize: 12.5, weight: .bold)
        miniCloseButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            if let closeWin = self.onCloseWindow {
                closeWin()
            } else {
                self.onClose?()
            }
        }, for: .touchUpInside)
        addSubview(miniCloseButton)

        NSLayoutConstraint.activate([
            miniMetaStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            miniMetaStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            miniMetaStack.heightAnchor.constraint(equalToConstant: 20),

            miniCloseButton.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            miniCloseButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            miniCloseButton.widthAnchor.constraint(equalToConstant: 28),
            miniCloseButton.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomBar)

        styleIconButton(playPauseButton, symbolName: "pause.fill", pointSize: 21, weight: .semibold)
        playPauseButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)

        sourceListButton.translatesAutoresizingMaskIntoConstraints = false
        sourceListButton.backgroundColor = .clear
        sourceListButton.isHidden = true
        sourceListButton.setTitle("选集", for: .normal)
        sourceListButton.setTitleColor(.white, for: .normal)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        sourceListButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        sourceListButton.showsMenuAsPrimaryAction = true
        applyControlShadow(to: sourceListButton, opacity: 0.78, radius: 3)

        styleIconButton(fullscreenButton, symbolName: "arrow.up.left.and.arrow.down.right", pointSize: 16, weight: .semibold)
        fullscreenButton.addAction(UIAction { [weak self] _ in self?.onToggleFullscreen?() }, for: .touchUpInside)

        let rightStack = UIStackView(arrangedSubviews: [sourceListButton, fullscreenButton])
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 10

        let controlsRow = UIStackView(arrangedSubviews: [playPauseButton, UIView(), rightStack])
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
        applyControlShadow(to: currentTimeLabel, opacity: 0.72, radius: 2.5)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.78)
        durationLabel.text = "00:00"
        durationLabel.textAlignment = .right
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        applyControlShadow(to: durationLabel, opacity: 0.72, radius: 2.5)

        slider.translatesAutoresizingMaskIntoConstraints = false

        progressRow = UIStackView(arrangedSubviews: [currentTimeLabel, slider, durationLabel])
        progressRow.translatesAutoresizingMaskIntoConstraints = false
        progressRow.axis = .horizontal
        progressRow.alignment = .center
        progressRow.spacing = 10

        bottomBar.addSubview(progressRow)
        bottomBar.addSubview(controlsRow)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            progressRow.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 14),
            progressRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 20),
            progressRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -20),

            controlsRow.topAnchor.constraint(equalTo: progressRow.bottomAnchor, constant: 4),
            controlsRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
            controlsRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -14),
            controlsRow.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -2),

            slider.heightAnchor.constraint(equalToConstant: 24),
            currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),

            playPauseButton.widthAnchor.constraint(equalToConstant: 40),
            playPauseButton.heightAnchor.constraint(equalToConstant: 40),

            sourceListButton.heightAnchor.constraint(equalToConstant: 36),

            fullscreenButton.widthAnchor.constraint(equalToConstant: 34),
            fullscreenButton.heightAnchor.constraint(equalToConstant: 34)
        ])
    }

    private func setupCenterAndHUD() {
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        addSubview(loadingIndicator)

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
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),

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

    private func setupFloatingSeekView() {
        floatingSeekView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(floatingSeekView)

        let bottomConstraint = floatingSeekView.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -14)
        let widthConstraint = floatingSeekView.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.72)
        widthConstraint.priority = .defaultHigh
        let maxWidthConstraint = floatingSeekView.widthAnchor.constraint(lessThanOrEqualToConstant: 440)
        floatingSeekBottomConstraint = bottomConstraint
        floatingSeekWidthConstraint = widthConstraint
        floatingSeekMaxWidthConstraint = maxWidthConstraint

        NSLayoutConstraint.activate([
            floatingSeekView.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomConstraint,
            widthConstraint,
            maxWidthConstraint,
            floatingSeekView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 14),
            floatingSeekView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14)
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
        errorRetryButton.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        errorRetryButton.backgroundColor = .white
        errorRetryButton.layer.cornerRadius = 17
        errorRetryButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 18, bottom: 8, right: 18)
        errorRetryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

        errorCloseButton.translatesAutoresizingMaskIntoConstraints = false
        errorCloseButton.setTitle("关闭", for: .normal)
        errorCloseButton.setTitleColor(.white, for: .normal)
        errorCloseButton.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        errorCloseButton.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        errorCloseButton.layer.cornerRadius = 17
        errorCloseButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 18, bottom: 8, right: 18)
        errorCloseButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            if let closeWin = self.onCloseWindow {
                closeWin()
            } else {
                self.onClose?()
            }
        }, for: .touchUpInside)

        let errorButtonsStack = UIStackView(arrangedSubviews: [errorCloseButton, errorRetryButton])
        errorButtonsStack.translatesAutoresizingMaskIntoConstraints = false
        errorButtonsStack.axis = .horizontal
        errorButtonsStack.alignment = .center
        errorButtonsStack.spacing = 10

        errorContainer.contentView.addSubview(errorIconView)
        errorContainer.contentView.addSubview(errorMessageLabel)
        errorContainer.contentView.addSubview(errorButtonsStack)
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

            errorIconView.topAnchor.constraint(equalTo: errorContainer.contentView.topAnchor, constant: 18),
            errorIconView.centerXAnchor.constraint(equalTo: errorContainer.contentView.centerXAnchor),
            errorIconView.widthAnchor.constraint(equalToConstant: 28),
            errorIconView.heightAnchor.constraint(equalToConstant: 28),

            errorMessageLabel.topAnchor.constraint(equalTo: errorIconView.bottomAnchor, constant: 10),
            errorMessageLabel.leadingAnchor.constraint(equalTo: errorContainer.contentView.leadingAnchor, constant: 18),
            errorMessageLabel.trailingAnchor.constraint(equalTo: errorContainer.contentView.trailingAnchor, constant: -18),

            errorButtonsStack.topAnchor.constraint(equalTo: errorMessageLabel.bottomAnchor, constant: 14),
            errorButtonsStack.centerXAnchor.constraint(equalTo: errorContainer.contentView.centerXAnchor),
            errorButtonsStack.bottomAnchor.constraint(equalTo: errorContainer.contentView.bottomAnchor, constant: -16)
        ])
    }

    // MARK: - State updates

    func setControlsVisible(_ visible: Bool, animated: Bool = true) {
        let visibilityChanged = (areControlsVisible != visible)
        areControlsVisible = visible
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0

        if visible {
            floatingSeekView.hide(after: 0, animated: false)
        }
        if visibilityChanged {
            onControlsVisibilityChanged?(visible)
        }

        let apply = {
            if self.isCompactWindowMode {
                let hasMiniMeta = !self.isNetworkSpeedHidden || !self.currentResolutionText.isEmpty
                self.topBar.alpha = 0
                self.bottomBar.alpha = 1
                self.miniMetaStack.alpha = hasMiniMeta ? targetAlpha : 0
                self.miniCloseButton.alpha = targetAlpha
                self.fullscreenButton.alpha = targetAlpha
            } else {
                self.topBar.alpha = targetAlpha
                self.bottomBar.alpha = targetAlpha
                self.miniMetaStack.alpha = 0
                self.miniCloseButton.alpha = 0
                self.fullscreenButton.alpha = 1
            }
        }
        let finish: (Bool) -> Void = { _ in
            let currentlyVisible = self.areControlsVisible
            if self.isCompactWindowMode {
                self.topBar.isUserInteractionEnabled = false
                self.miniCloseButton.isUserInteractionEnabled = currentlyVisible
                self.bottomBar.isUserInteractionEnabled = currentlyVisible
            } else {
                self.topBar.isUserInteractionEnabled = currentlyVisible
                self.miniCloseButton.isUserInteractionEnabled = false
                self.bottomBar.isUserInteractionEnabled = currentlyVisible
            }
        }

        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction], animations: apply, completion: finish)
        } else {
            apply()
            finish(true)
        }
    }

    func updateSourceListVisibility(count: Int) {
        sourceCandidateCount = count
        sourceListButton.isHidden = isCompactWindowMode || count <= 1
        if count > 1 {
            sourceListButton.setTitle("选集 \(count)", for: .normal)
        }
    }

    func updatePlayingState(isPlaying: Bool, isBuffering: Bool) {
        isPlayingState = isPlaying
        let iconName = isPlaying ? "pause.fill" : "play.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)
        playPauseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
    }

    func applyLayoutMode(isFullscreen: Bool, forceVisible: Bool = false) {
        if forceVisible {
            areControlsVisible = true
        }
        isCompactWindowMode = !isFullscreen
        let visible = areControlsVisible
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0

        floatingSeekView.applyCompactMode(!isFullscreen)
        floatingSeekBottomConstraint?.constant = isFullscreen ? -38 : -12
        floatingSeekMaxWidthConstraint?.constant = isFullscreen ? 440 : 320

        topBar.isHidden = !isFullscreen
        topBar.alpha = isFullscreen ? targetAlpha : 0
        topBar.isUserInteractionEnabled = isFullscreen && visible
        topGradientLayer.isHidden = !isFullscreen
        bottomGradientLayer.isHidden = !isFullscreen

        bottomBar.isHidden = false
        bottomBar.alpha = isFullscreen ? targetAlpha : 1
        bottomBar.isUserInteractionEnabled = visible

        progressRow.isHidden = !isFullscreen
        playPauseButton.isHidden = !isFullscreen
        sourceListButton.isHidden = !isFullscreen || sourceCandidateCount <= 1

        let hasMiniMeta = !isNetworkSpeedHidden || !currentResolutionText.isEmpty
        miniMetaStack.isHidden = isFullscreen || !hasMiniMeta
        miniMetaStack.alpha = (!isFullscreen && hasMiniMeta && visible) ? 1 : 0
        miniSpeedLabel.isHidden = isNetworkSpeedHidden
        miniResolutionLabel.isHidden = currentResolutionText.isEmpty
        miniCloseButton.isHidden = isFullscreen
        miniCloseButton.alpha = (!isFullscreen && visible) ? 1 : 0
        miniCloseButton.isUserInteractionEnabled = !isFullscreen && visible
        fullscreenButton.isHidden = false
        fullscreenButton.alpha = visible ? 1 : 0

        hudTopConstraint?.constant = isFullscreen ? 78 : 34
        speedBoostTopConstraint?.constant = isFullscreen ? 78 : 34
        errorLeadingConstraint?.constant = isFullscreen ? 28 : 12
        errorTrailingConstraint?.constant = isFullscreen ? -28 : -12

        let fsSymbol = isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fullscreenButton.setImage(
            UIImage(systemName: fsSymbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: isFullscreen ? 16 : 13.5, weight: .semibold)),
            for: .normal
        )
        pipButton.setImage(
            UIImage(systemName: isPiPActiveState ? "pip.exit" : "pip.enter",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)),
            for: .normal
        )
        playPauseButton.setImage(
            UIImage(systemName: isPlayingState ? "pause.fill" : "play.fill",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)),
            for: .normal
        )

        topBar.setNeedsLayout()
        bottomBar.setNeedsLayout()
        slider.setNeedsLayout()
        setNeedsLayout()
    }

    func updateFloatingSeek(targetTime: TimeInterval, startTime: TimeInterval, duration: TimeInterval) {
        floatingSeekView.update(
            targetTime: targetTime,
            startTime: startTime,
            duration: duration,
            bufferedProgress: slider.bufferedValue
        )
    }

    func hideFloatingSeek(after delay: TimeInterval = 0, animated: Bool = true) {
        floatingSeekView.hide(after: delay, animated: animated)
    }

    func updateNetworkSpeed(bytesPerSecond: Double, isHidden: Bool = false) {
        isNetworkSpeedHidden = isHidden
        let text = CustomPlayerMediaItem.formatNetworkSpeed(bytesPerSecond: bytesPerSecond)
        statusSpeedLabel.isHidden = isHidden
        statusSpeedLabel.text = isHidden ? "" : text
        miniSpeedLabel.isHidden = isHidden
        if !isHidden {
            miniSpeedLabel.text = text
        }
        let hasMiniMeta = !isNetworkSpeedHidden || !currentResolutionText.isEmpty
        miniMetaStack.isHidden = !isCompactWindowMode || !hasMiniMeta
        miniMetaStack.alpha = (isCompactWindowMode && hasMiniMeta && areControlsVisible) ? 1 : 0
    }

    func updateResolution(_ text: String) {
        currentResolutionText = text
        statusResolutionLabel.text = text
        statusResolutionLabel.isHidden = text.isEmpty
        miniResolutionLabel.text = text
        miniResolutionLabel.isHidden = text.isEmpty
        let hasMiniMeta = !isNetworkSpeedHidden || !currentResolutionText.isEmpty
        miniMetaStack.isHidden = !isCompactWindowMode || !hasMiniMeta
        miniMetaStack.alpha = (isCompactWindowMode && hasMiniMeta && areControlsVisible) ? 1 : 0
    }

    func updateNetworkConnectionIcon(symbolName: String) {
        networkIconView.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )
    }

    func updateClockText(_ text: String) {
        clockLabel.text = text
    }

    func updateBatteryStatus(percentText: String, symbolName: String) {
        batteryPercentLabel.text = percentText
        batteryPercentLabel.isHidden = percentText.isEmpty
        batteryIconView.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        )
    }

    func updatePiPIcon(isActive: Bool) {
        isPiPActiveState = isActive
        let name = isActive ? "pip.exit" : "pip.enter"
        let cfg = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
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
        floatingSeekView.hide(after: 0, animated: false)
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
        if hit === self || (isCompactWindowMode && (hit === topBar || hit === bottomBar)) {
            return nil
        }
        return hit
    }
}
