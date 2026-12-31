import AVKit
import UIKit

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

    var isScrubbing: Bool = false

    var onScrubBegan: (() -> Void)?
    var onScrubChanged: ((Float) -> Void)?
    var onScrubEnded: ((Float) -> Void)?

    private let trackBackgroundView = UIView()
    private let bufferedTrackView = UIView()
    private let progressTrackView = UIView()
    private let thumbView = UIView()

    private let trackHeight: CGFloat = 3.5
    private var currentThumbSize: CGFloat { isScrubbing ? 18 : 13 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isExclusiveTouch = true

        trackBackgroundView.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        trackBackgroundView.layer.cornerRadius = trackHeight / 2
        trackBackgroundView.isUserInteractionEnabled = false
        addSubview(trackBackgroundView)

        bufferedTrackView.backgroundColor = UIColor.white.withAlphaComponent(0.50)
        bufferedTrackView.layer.cornerRadius = trackHeight / 2
        bufferedTrackView.isUserInteractionEnabled = false
        addSubview(bufferedTrackView)

        progressTrackView.backgroundColor = UIColor.systemBlue
        progressTrackView.layer.cornerRadius = trackHeight / 2
        progressTrackView.isUserInteractionEnabled = false
        addSubview(progressTrackView)

        thumbView.backgroundColor = .white
        thumbView.layer.shadowColor = UIColor.black.cgColor
        thumbView.layer.shadowOpacity = 0.35
        thumbView.layer.shadowRadius = 4
        thumbView.layer.shadowOffset = CGSize(width: 0, height: 1)
        thumbView.isUserInteractionEnabled = false
        addSubview(thumbView)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let horizontalInset: CGFloat = 8
        let usableWidth = max(1, bounds.width - horizontalInset * 2)
        let centerY = bounds.height / 2

        trackBackgroundView.frame = CGRect(
            x: horizontalInset,
            y: centerY - trackHeight / 2,
            width: usableWidth,
            height: trackHeight
        )
        bufferedTrackView.frame = CGRect(
            x: horizontalInset,
            y: centerY - trackHeight / 2,
            width: usableWidth * CGFloat(bufferedValue),
            height: trackHeight
        )
        progressTrackView.frame = CGRect(
            x: horizontalInset,
            y: centerY - trackHeight / 2,
            width: usableWidth * CGFloat(value),
            height: trackHeight
        )

        let thumbSize = currentThumbSize
        let thumbX = horizontalInset + usableWidth * CGFloat(value) - thumbSize / 2
        thumbView.frame = CGRect(
            x: thumbX,
            y: centerY - thumbSize / 2,
            width: thumbSize,
            height: thumbSize
        )
        thumbView.layer.cornerRadius = thumbSize / 2
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -8, dy: -14).contains(point)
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
        UIView.animate(withDuration: 0.12) { self.layoutIfNeeded() }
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
        isScrubbing = false
        UIView.animate(withDuration: 0.12) { self.layoutIfNeeded() }
        onScrubEnded?(value)
    }

    override func cancelTracking(with event: UIEvent?) {
        isScrubbing = false
        UIView.animate(withDuration: 0.12) { self.layoutIfNeeded() }
        onScrubEnded?(value)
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

    // Chrome containers
    private let topGradientLayer = CAGradientLayer()
    private let bottomGradientLayer = CAGradientLayer()
    let topBar = UIView()
    let bottomBar = UIView()

    // Top bar items
    let closeButton = UIButton(type: .system)
    let titleLabel = UILabel()
    let routePickerView = AVRoutePickerView()
    let pipButton = UIButton(type: .system)
    let aspectButton = UIButton(type: .system)
    let moreButton = UIButton(type: .system)

    // Bottom bar items
    let slider = CustomPlayerSlider()
    let currentTimeLabel = UILabel()
    let durationLabel = UILabel()
    let playPauseButton = UIButton(type: .system)
    let backwardButton = UIButton(type: .system)
    let forwardButton = UIButton(type: .system)
    let speedButton = UIButton(type: .system)
    let sourceListButton = UIButton(type: .system)
    let rotateButton = UIButton(type: .system)

    // Side & center elements
    let lockButton = UIButton(type: .system)
    let loadingIndicator = UIActivityIndicatorView(style: .large)
    let centerPlayButton = UIButton(type: .system)

    // HUD
    private let hudContainer = UIView()
    private let hudIconView = UIImageView()
    private let hudTitleLabel = UILabel()
    private let hudProgressTrack = UIView()
    private let hudProgressFill = UIView()
    private var hudProgressWidthConstraint: NSLayoutConstraint?
    private var hudHideWorkItem: DispatchWorkItem?

    // Speed boost pill
    private let speedBoostPill = UIView()
    private let speedBoostLabel = UILabel()

    // Error card
    private let errorContainer = UIView()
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
            UIColor.black.withAlphaComponent(0.72).cgColor,
            UIColor.black.withAlphaComponent(0.0).cgColor
        ]
        topGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        topGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        topBar.layer.insertSublayer(topGradientLayer, at: 0)

        bottomGradientLayer.colors = [
            UIColor.black.withAlphaComponent(0.0).cgColor,
            UIColor.black.withAlphaComponent(0.78).cgColor
        ]
        bottomGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        bottomBar.layer.insertSublayer(bottomGradientLayer, at: 0)
    }

    private func styleIconButton(_ button: UIButton, symbolName: String, pointSize: CGFloat = 17, weight: UIImage.SymbolWeight = .medium) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .white
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        button.setImage(UIImage(systemName: symbolName, withConfiguration: cfg), for: .normal)
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.35
        button.layer.shadowRadius = 2
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    private func setupTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        styleIconButton(closeButton, symbolName: "chevron.left", pointSize: 19, weight: .semibold)
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1
        titleLabel.text = "视频播放"

        routePickerView.translatesAutoresizingMaskIntoConstraints = false
        routePickerView.tintColor = .white
        routePickerView.activeTintColor = .systemBlue
        if #available(iOS 13.0, *) {
            routePickerView.prioritizesVideoDevices = true
        }

        styleIconButton(pipButton, symbolName: "pip.enter", pointSize: 16.5)
        pipButton.addAction(UIAction { [weak self] _ in self?.onTogglePiP?() }, for: .touchUpInside)
        pipButton.isHidden = !AVPictureInPictureController.isPictureInPictureSupported()

        styleIconButton(aspectButton, symbolName: "arrow.up.left.and.arrow.down.right", pointSize: 15.5)
        aspectButton.addAction(UIAction { [weak self] _ in self?.onToggleAspect?() }, for: .touchUpInside)

        styleIconButton(moreButton, symbolName: "ellipsis", pointSize: 17.5)
        moreButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.onMoreActions?(self.moreButton)
        }, for: .touchUpInside)

        let rightStack = UIStackView(arrangedSubviews: [routePickerView, pipButton, aspectButton, moreButton])
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.axis = .horizontal
        rightStack.alignment = .center
        rightStack.spacing = 6

        topBar.addSubview(closeButton)
        topBar.addSubview(titleLabel)
        topBar.addSubview(rightStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            closeButton.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 10),
            closeButton.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6),
            closeButton.widthAnchor.constraint(equalToConstant: 40),
            closeButton.heightAnchor.constraint(equalToConstant: 40),
            closeButton.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -14),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),

            rightStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -10),
            rightStack.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),

            routePickerView.widthAnchor.constraint(equalToConstant: 36),
            routePickerView.heightAnchor.constraint(equalToConstant: 36),
            pipButton.widthAnchor.constraint(equalToConstant: 36),
            pipButton.heightAnchor.constraint(equalToConstant: 36),
            aspectButton.widthAnchor.constraint(equalToConstant: 36),
            aspectButton.heightAnchor.constraint(equalToConstant: 36),
            moreButton.widthAnchor.constraint(equalToConstant: 36),
            moreButton.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func setupBottomBar() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomBar)

        slider.translatesAutoresizingMaskIntoConstraints = false

        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        currentTimeLabel.textColor = .white
        currentTimeLabel.text = "00:00"
        currentTimeLabel.textAlignment = .left

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.78)
        durationLabel.text = "00:00"
        durationLabel.textAlignment = .right

        let progressRow = UIStackView(arrangedSubviews: [currentTimeLabel, slider, durationLabel])
        progressRow.translatesAutoresizingMaskIntoConstraints = false
        progressRow.axis = .horizontal
        progressRow.alignment = .center
        progressRow.spacing = 10

        styleIconButton(playPauseButton, symbolName: "pause.fill", pointSize: 20, weight: .semibold)
        playPauseButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)

        styleIconButton(backwardButton, symbolName: "gobackward.10", pointSize: 18)
        backwardButton.addAction(UIAction { [weak self] _ in self?.onSeekBackward?() }, for: .touchUpInside)

        styleIconButton(forwardButton, symbolName: "goforward.10", pointSize: 18)
        forwardButton.addAction(UIAction { [weak self] _ in self?.onSeekForward?() }, for: .touchUpInside)

        speedButton.translatesAutoresizingMaskIntoConstraints = false
        speedButton.setTitle("1.0×", for: .normal)
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        speedButton.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        speedButton.layer.cornerRadius = 13
        speedButton.contentEdgeInsets = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        speedButton.addAction(UIAction { [weak self] _ in self?.onSelectSpeed?() }, for: .touchUpInside)

        sourceListButton.translatesAutoresizingMaskIntoConstraints = false
        sourceListButton.setTitle("选集", for: .normal)
        sourceListButton.setTitleColor(.white, for: .normal)
        sourceListButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        sourceListButton.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        sourceListButton.layer.cornerRadius = 13
        sourceListButton.contentEdgeInsets = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        sourceListButton.isHidden = true
        sourceListButton.addAction(UIAction { [weak self] _ in self?.onSelectSourceList?() }, for: .touchUpInside)

        styleIconButton(rotateButton, symbolName: "rotate.right", pointSize: 17.5)
        rotateButton.addAction(UIAction { [weak self] _ in self?.onToggleRotate?() }, for: .touchUpInside)

        let leftControls = UIStackView(arrangedSubviews: [playPauseButton, backwardButton, forwardButton])
        leftControls.axis = .horizontal
        leftControls.alignment = .center
        leftControls.spacing = 8

        let rightControls = UIStackView(arrangedSubviews: [sourceListButton, speedButton, rotateButton])
        rightControls.axis = .horizontal
        rightControls.alignment = .center
        rightControls.spacing = 10

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controlsRow = UIStackView(arrangedSubviews: [leftControls, spacer, rightControls])
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.axis = .horizontal
        controlsRow.alignment = .center

        bottomBar.addSubview(progressRow)
        bottomBar.addSubview(controlsRow)

        NSLayoutConstraint.activate([
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),

            progressRow.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 18),
            progressRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            progressRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
            slider.heightAnchor.constraint(equalToConstant: 26),
            currentTimeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            durationLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),

            controlsRow.topAnchor.constraint(equalTo: progressRow.bottomAnchor, constant: 6),
            controlsRow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            controlsRow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            controlsRow.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8),

            playPauseButton.widthAnchor.constraint(equalToConstant: 40),
            playPauseButton.heightAnchor.constraint(equalToConstant: 40),
            backwardButton.widthAnchor.constraint(equalToConstant: 36),
            backwardButton.heightAnchor.constraint(equalToConstant: 36),
            forwardButton.widthAnchor.constraint(equalToConstant: 36),
            forwardButton.heightAnchor.constraint(equalToConstant: 36),
            rotateButton.widthAnchor.constraint(equalToConstant: 38),
            rotateButton.heightAnchor.constraint(equalToConstant: 38)
        ])
    }

    private func setupCenterAndHUD() {
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        addSubview(loadingIndicator)

        centerPlayButton.translatesAutoresizingMaskIntoConstraints = false
        centerPlayButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        centerPlayButton.tintColor = .white
        centerPlayButton.layer.cornerRadius = 32
        centerPlayButton.layer.borderWidth = 1
        centerPlayButton.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
        let playCfg = UIImage.SymbolConfiguration(pointSize: 24, weight: .bold)
        centerPlayButton.setImage(UIImage(systemName: "play.fill", withConfiguration: playCfg), for: .normal)
        centerPlayButton.isHidden = true
        centerPlayButton.addAction(UIAction { [weak self] _ in self?.onTogglePlay?() }, for: .touchUpInside)
        addSubview(centerPlayButton)

        hudContainer.translatesAutoresizingMaskIntoConstraints = false
        hudContainer.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        hudContainer.layer.cornerRadius = 16
        hudContainer.layer.cornerCurve = .continuous
        hudContainer.alpha = 0
        hudContainer.isUserInteractionEnabled = false
        addSubview(hudContainer)

        hudIconView.translatesAutoresizingMaskIntoConstraints = false
        hudIconView.tintColor = .white
        hudIconView.contentMode = .scaleAspectFit

        hudTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        hudTitleLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        hudTitleLabel.textColor = .white
        hudTitleLabel.textAlignment = .center

        hudProgressTrack.translatesAutoresizingMaskIntoConstraints = false
        hudProgressTrack.backgroundColor = UIColor.white.withAlphaComponent(0.26)
        hudProgressTrack.layer.cornerRadius = 2
        hudProgressTrack.clipsToBounds = true

        hudProgressFill.translatesAutoresizingMaskIntoConstraints = false
        hudProgressFill.backgroundColor = .white
        hudProgressFill.layer.cornerRadius = 2
        hudProgressTrack.addSubview(hudProgressFill)

        hudContainer.addSubview(hudIconView)
        hudContainer.addSubview(hudTitleLabel)
        hudContainer.addSubview(hudProgressTrack)

        hudProgressWidthConstraint = hudProgressFill.widthAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),

            centerPlayButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerPlayButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerPlayButton.widthAnchor.constraint(equalToConstant: 64),
            centerPlayButton.heightAnchor.constraint(equalToConstant: 64),

            hudContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            hudContainer.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -24),
            hudContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 132),

            hudIconView.topAnchor.constraint(equalTo: hudContainer.topAnchor, constant: 12),
            hudIconView.centerXAnchor.constraint(equalTo: hudContainer.centerXAnchor),
            hudIconView.widthAnchor.constraint(equalToConstant: 24),
            hudIconView.heightAnchor.constraint(equalToConstant: 24),

            hudTitleLabel.topAnchor.constraint(equalTo: hudIconView.bottomAnchor, constant: 6),
            hudTitleLabel.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 14),
            hudTitleLabel.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -14),

            hudProgressTrack.topAnchor.constraint(equalTo: hudTitleLabel.bottomAnchor, constant: 8),
            hudProgressTrack.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 14),
            hudProgressTrack.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -14),
            hudProgressTrack.widthAnchor.constraint(equalToConstant: 108),
            hudProgressTrack.heightAnchor.constraint(equalToConstant: 4),
            hudProgressTrack.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor, constant: -12),

            hudProgressFill.leadingAnchor.constraint(equalTo: hudProgressTrack.leadingAnchor),
            hudProgressFill.topAnchor.constraint(equalTo: hudProgressTrack.topAnchor),
            hudProgressFill.bottomAnchor.constraint(equalTo: hudProgressTrack.bottomAnchor),
            hudProgressWidthConstraint!
        ])
    }

    private func setupLockButton() {
        lockButton.translatesAutoresizingMaskIntoConstraints = false
        lockButton.backgroundColor = UIColor.black.withAlphaComponent(0.50)
        lockButton.tintColor = .white
        lockButton.layer.cornerRadius = 20
        lockButton.layer.borderWidth = 0.5
        lockButton.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        lockButton.setImage(UIImage(systemName: "lock.open", withConfiguration: cfg), for: .normal)
        lockButton.addAction(UIAction { [weak self] _ in self?.onToggleLock?() }, for: .touchUpInside)
        addSubview(lockButton)

        NSLayoutConstraint.activate([
            lockButton.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            lockButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            lockButton.widthAnchor.constraint(equalToConstant: 40),
            lockButton.heightAnchor.constraint(equalToConstant: 40)
        ])
    }

    private func setupSpeedBoostPill() {
        speedBoostPill.translatesAutoresizingMaskIntoConstraints = false
        speedBoostPill.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        speedBoostPill.layer.cornerRadius = 15
        speedBoostPill.layer.borderWidth = 0.5
        speedBoostPill.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        speedBoostPill.alpha = 0
        speedBoostPill.isUserInteractionEnabled = false

        speedBoostLabel.translatesAutoresizingMaskIntoConstraints = false
        speedBoostLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        speedBoostLabel.textColor = .white
        speedBoostLabel.text = "▶▶ 2.0× 倍速播放中"
        speedBoostPill.addSubview(speedBoostLabel)
        addSubview(speedBoostPill)

        NSLayoutConstraint.activate([
            speedBoostPill.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 54),
            speedBoostPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            speedBoostLabel.topAnchor.constraint(equalTo: speedBoostPill.topAnchor, constant: 6),
            speedBoostLabel.bottomAnchor.constraint(equalTo: speedBoostPill.bottomAnchor, constant: -6),
            speedBoostLabel.leadingAnchor.constraint(equalTo: speedBoostPill.leadingAnchor, constant: 12),
            speedBoostLabel.trailingAnchor.constraint(equalTo: speedBoostPill.trailingAnchor, constant: -12)
        ])
    }

    private func setupErrorView() {
        errorContainer.translatesAutoresizingMaskIntoConstraints = false
        errorContainer.backgroundColor = UIColor(white: 0.12, alpha: 0.94)
        errorContainer.layer.cornerRadius = 18
        errorContainer.layer.cornerCurve = .continuous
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
        errorRetryButton.setTitleColor(.white, for: .normal)
        errorRetryButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        errorRetryButton.backgroundColor = .systemBlue
        errorRetryButton.layer.cornerRadius = 18
        errorRetryButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 22, bottom: 8, right: 22)
        errorRetryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

        errorContainer.addSubview(errorIconView)
        errorContainer.addSubview(errorMessageLabel)
        errorContainer.addSubview(errorRetryButton)
        addSubview(errorContainer)

        NSLayoutConstraint.activate([
            errorContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            errorContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            errorContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 290),
            errorContainer.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 28),
            errorContainer.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -28),

            errorIconView.topAnchor.constraint(equalTo: errorContainer.topAnchor, constant: 20),
            errorIconView.centerXAnchor.constraint(equalTo: errorContainer.centerXAnchor),
            errorIconView.widthAnchor.constraint(equalToConstant: 32),
            errorIconView.heightAnchor.constraint(equalToConstant: 32),

            errorMessageLabel.topAnchor.constraint(equalTo: errorIconView.bottomAnchor, constant: 10),
            errorMessageLabel.leadingAnchor.constraint(equalTo: errorContainer.leadingAnchor, constant: 18),
            errorMessageLabel.trailingAnchor.constraint(equalTo: errorContainer.trailingAnchor, constant: -18),

            errorRetryButton.topAnchor.constraint(equalTo: errorMessageLabel.bottomAnchor, constant: 16),
            errorRetryButton.centerXAnchor.constraint(equalTo: errorContainer.centerXAnchor),
            errorRetryButton.bottomAnchor.constraint(equalTo: errorContainer.bottomAnchor, constant: -18)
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
            self.lockButton.alpha = lockAlpha
            if !visible || self.isLocked {
                self.centerPlayButton.alpha = 0
            } else {
                self.centerPlayButton.alpha = self.centerPlayButton.isHidden ? 0 : 1
            }
        }
        let finish: (Bool) -> Void = { _ in
            self.topBar.isUserInteractionEnabled = visible && !self.isLocked
            self.bottomBar.isUserInteractionEnabled = visible && !self.isLocked
            self.lockButton.isUserInteractionEnabled = visible
        }

        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply, completion: finish)
        } else {
            apply()
            finish(true)
        }
    }

    func setLocked(_ locked: Bool) {
        isLocked = locked
        let iconName = locked ? "lock.fill" : "lock.open"
        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        lockButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        lockButton.backgroundColor = locked ? UIColor.systemBlue.withAlphaComponent(0.75) : UIColor.black.withAlphaComponent(0.50)
        setControlsVisible(true, animated: true)
    }

    func updatePlayingState(isPlaying: Bool, isBuffering: Bool) {
        let iconName = isPlaying ? "pause.fill" : "play.fill"
        let cfg = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        playPauseButton.setImage(UIImage(systemName: iconName, withConfiguration: cfg), for: .normal)
        centerPlayButton.isHidden = isPlaying || isBuffering || !errorContainer.isHidden
        centerPlayButton.alpha = (!centerPlayButton.isHidden && areControlsVisible && !isLocked) ? 1 : 0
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
        let formatted: String
        if abs(rate - round(rate)) < 0.01 {
            formatted = String(format: "%.1f×", rate)
        } else {
            formatted = String(format: "%.2g×", rate)
        }
        speedButton.setTitle(formatted, for: .normal)
    }

    func updateAspectIcon(isFill: Bool) {
        let name = isFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        let cfg = UIImage.SymbolConfiguration(pointSize: 15.5, weight: .medium)
        aspectButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    func updatePiPIcon(isActive: Bool) {
        let name = isActive ? "pip.exit" : "pip.enter"
        let cfg = UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)
        pipButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
    }

    func showError(_ message: String) {
        loadingIndicator.stopAnimating()
        centerPlayButton.isHidden = true
        errorMessageLabel.text = message
        errorContainer.isHidden = false
        setControlsVisible(true, animated: true)
    }

    func hideError() {
        errorContainer.isHidden = true
    }

    func setSpeedBoostVisible(_ visible: Bool, rate: Float) {
        let formatted = abs(rate - round(rate)) < 0.01 ? String(format: "%.1f×", rate) : String(format: "%.2g×", rate)
        speedBoostLabel.text = "▶▶ \(formatted) 倍速播放中"
        UIView.animate(withDuration: 0.16) {
            self.speedBoostPill.alpha = visible ? 1.0 : 0.0
        }
    }

    func showHUD(iconName: String, text: String, progress: Float? = nil, autoHideAfter delay: TimeInterval? = 1.0) {
        hudHideWorkItem?.cancel()
        hudIconView.image = UIImage(systemName: iconName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        hudTitleLabel.text = text
        if let progress = progress {
            hudProgressTrack.isHidden = false
            hudProgressWidthConstraint?.constant = 108 * CGFloat(min(max(progress, 0), 1))
        } else {
            hudProgressTrack.isHidden = true
            hudProgressWidthConstraint?.constant = 0
        }
        UIView.animate(withDuration: 0.12) {
            self.hudContainer.alpha = 1.0
        }
        if let delay = delay {
            let item = DispatchWorkItem { [weak self] in
                UIView.animate(withDuration: 0.22) {
                    self?.hudContainer.alpha = 0.0
                }
            }
            hudHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func hideHUD() {
        hudHideWorkItem?.cancel()
        UIView.animate(withDuration: 0.18) {
            self.hudContainer.alpha = 0.0
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // Pass through blank overlay touches to player gesture recognizers
        return hit === self ? nil : hit
    }
}
