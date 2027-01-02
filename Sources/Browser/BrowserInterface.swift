import UIKit

extension BrowserViewController {
    func configureInterface() {
        let pageBackground = UIColor.systemBackground

        view.backgroundColor = pageBackground

        webContainer.translatesAutoresizingMaskIntoConstraints = false
        webContainer.backgroundColor = pageBackground

        homeView.translatesAutoresizingMaskIntoConstraints = false
        homeView.backgroundColor = pageBackground

        configureFailureView()

        statusBarBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        statusBarBackgroundView.alpha = 0
        statusBarBackgroundView.isUserInteractionEnabled = false

        editingDimmingView.translatesAutoresizingMaskIntoConstraints = false
        editingDimmingView.backgroundColor = UIColor.black.withAlphaComponent(0.2)
        editingDimmingView.alpha = 0
        editingDimmingView.isHidden = true

        let dimmingTap = UITapGestureRecognizer(
            target: self,
            action: #selector(dismissKeyboard)
        )
        editingDimmingView.addGestureRecognizer(dimmingTap)

        bottomPanel.translatesAutoresizingMaskIntoConstraints = false
        bottomPanel.backgroundColor = .clear
        bottomPanel.clipsToBounds = false

        let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        blurView.translatesAutoresizingMaskIntoConstraints = false
        bottomPanel.addSubview(blurView)

        addressContainer.translatesAutoresizingMaskIntoConstraints = false
        addressContainer.backgroundColor = .clear
        addressContainer.layer.shadowColor = UIColor.black.cgColor
        addressContainer.layer.shadowOpacity = 0.04
        addressContainer.layer.shadowRadius = 8
        addressContainer.layer.shadowOffset = CGSize(width: 0, height: 2)
        addressContainer.clipsToBounds = false

        addressContentView.translatesAutoresizingMaskIntoConstraints = false
        addressContentView.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.22, alpha: 1.0) : UIColor.white
        }
        addressContentView.layer.cornerRadius = 22
        addressContentView.layer.cornerCurve = .continuous
        addressContentView.clipsToBounds = true

        lockButton.translatesAutoresizingMaskIntoConstraints = false
        lockButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        lockButton.setImage(
            UIImage(
                systemName: "lock.fill",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 12,
                    weight: .medium
                )
            ),
            for: .normal
        )
        lockButton.hitTestInsets = UIEdgeInsets(top: -10, left: -10, bottom: -10, right: -10)
        lockButton.addTarget(
            self,
            action: #selector(showSiteDomainSettings),
            for: .touchUpInside
        )

        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.delegate = self
        addressField.placeholder = "搜索或输入网址"
        addressField.font = .systemFont(ofSize: 14.5, weight: .regular)
        addressField.textColor = .label
        addressField.textAlignment = .left
        addressField.keyboardType = .webSearch
        addressField.returnKeyType = .go
        addressField.autocapitalizationType = .none
        addressField.autocorrectionType = .no
        addressField.clearButtonMode = .never
        addressField.textContentType = .URL
        addressField.addTarget(
            self,
            action: #selector(addressFieldDidChange),
            for: .editingChanged
        )

        expandedAddressTextView.translatesAutoresizingMaskIntoConstraints = false
        expandedAddressTextView.delegate = self
        expandedAddressTextView.backgroundColor = .clear
        expandedAddressTextView.font = .systemFont(ofSize: 14.5, weight: .regular)
        expandedAddressTextView.textColor = .label
        expandedAddressTextView.textAlignment = .left
        expandedAddressTextView.keyboardType = .webSearch
        expandedAddressTextView.returnKeyType = .go
        expandedAddressTextView.autocapitalizationType = .none
        expandedAddressTextView.autocorrectionType = .no
        expandedAddressTextView.textContentType = .URL
        expandedAddressTextView.textContainerInset = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        expandedAddressTextView.textContainer.lineFragmentPadding = 0
        expandedAddressTextView.showsVerticalScrollIndicator = true
        expandedAddressTextView.isScrollEnabled = true
        expandedAddressTextView.alwaysBounceVertical = false
        expandedAddressTextView.alpha = 0
        expandedAddressTextView.isHidden = true

        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        expandButton.setImage(
            UIImage(
                systemName: "arrow.up.left.and.arrow.down.right",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 11.5,
                    weight: .medium
                )
            ),
            for: .normal
        )
        expandButton.hitTestInsets = UIEdgeInsets(top: -8, left: -4, bottom: -8, right: -4)
        expandButton.addTarget(
            self,
            action: #selector(handleExpandAddress),
            for: .touchUpInside
        )

        reloadButton.translatesAutoresizingMaskIntoConstraints = false
        reloadButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        reloadButton.setImage(
            UIImage(
                systemName: "arrow.clockwise",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 13.5,
                    weight: .medium
                )
            ),
            for: .normal
        )
        reloadButton.hitTestInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)
        reloadButton.addTarget(
            self,
            action: #selector(handleAddressReload),
            for: .touchUpInside
        )

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        clearButton.setImage(
            UIImage(
                systemName: "xmark.circle.fill",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 15,
                    weight: .medium
                )
            ),
            for: .normal
        )
        clearButton.hitTestInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)
        clearButton.alpha = 0
        clearButton.isHidden = true
        clearButton.addTarget(
            self,
            action: #selector(clearAddressInput),
            for: .touchUpInside
        )

        scanButton.translatesAutoresizingMaskIntoConstraints = false
        scanButton.tintColor = UIColor(red: 0.48, green: 0.48, blue: 0.51, alpha: 1.0)
        scanButton.setImage(
            UIImage(
                systemName: "qrcode.viewfinder",
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 15,
                    weight: .medium
                )
            ),
            for: .normal
        )
        scanButton.hitTestInsets = UIEdgeInsets(top: -8, left: -8, bottom: -8, right: -8)
        scanButton.addTarget(
            self,
            action: #selector(handleScanQRCode),
            for: .touchUpInside
        )

        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.progressTintColor = .systemBlue
        progressView.trackTintColor = .clear
        progressView.progress = 0
        progressView.alpha = 0
        progressView.clipsToBounds = true

        navigationStack.translatesAutoresizingMaskIntoConstraints = false
        navigationStack.axis = .horizontal
        navigationStack.alignment = .fill
        navigationStack.distribution = .fillEqually
        navigationStack.spacing = 2

        configureToolbarButton(
            backButton,
            imageName: "chevron.backward",
            action: #selector(goBack)
        )
        configureToolbarButton(
            forwardButton,
            imageName: "chevron.forward",
            action: #selector(goForward)
        )
        configureToolbarButton(
            moreButton,
            imageName: "line.3.horizontal",
            action: #selector(showMoreMenu)
        )
        configureToolbarButton(
            tabsButton,
            imageName: "square.on.square",
            pointSize: 16.2,
            action: #selector(showTabsManager)
        )
        configureToolbarButton(
            pluginButton,
            imageName: "puzzlepiece.extension",
            pointSize: 16.2,
            action: #selector(showPluginPanel)
        )

        let longPressMore = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleMoreButtonLongPress(_:))
        )
        longPressMore.minimumPressDuration = 0.45
        moreButton.addGestureRecognizer(longPressMore)

        navigationStack.addArrangedSubview(backButton)
        navigationStack.addArrangedSubview(forwardButton)
        navigationStack.addArrangedSubview(moreButton)
        navigationStack.addArrangedSubview(tabsButton)
        navigationStack.addArrangedSubview(pluginButton)

        addressContainer.addSubview(addressContentView)
        addressContentView.addSubview(lockButton)
        addressContentView.addSubview(addressField)
        addressContentView.addSubview(expandedAddressTextView)
        addressContentView.addSubview(expandButton)
        addressContentView.addSubview(reloadButton)
        addressContentView.addSubview(clearButton)
        addressContentView.addSubview(scanButton)
        addressContentView.addSubview(progressView)

        bottomPanel.addSubview(addressContainer)
        bottomPanel.addSubview(navigationStack)

        view.addSubview(webContainer)
        view.addSubview(homeView)
        view.addSubview(failureOverlayView)
        view.addSubview(statusBarBackgroundView)
        view.addSubview(editingDimmingView)
        view.addSubview(addressSuggestionsView)
        view.addSubview(miniAudioBar)
        view.addSubview(bottomPanel)

        addressSuggestionsView.translatesAutoresizingMaskIntoConstraints = false
        addressSuggestionsView.onSelect = { [weak self] item in
            guard let self = self else { return }
            self.hideAddressSuggestions(animated: false)
            self.addressField.resignFirstResponder()
            self.load(url: item.url)
        }
        NSLayoutConstraint.activate([
            addressSuggestionsView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            addressSuggestionsView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            addressSuggestionsView.bottomAnchor.constraint(equalTo: bottomPanel.topAnchor, constant: -8),
            addressSuggestionsView.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)
        ])

        miniAudioBar.translatesAutoresizingMaskIntoConstraints = false
        miniAudioBar.onTapExpand = { [weak self] in
            guard let self = self,
                  let ownerID = AudioPlaybackManager.shared.ownerTabID,
                  self.activeTab.id == ownerID else {
                return
            }
            self.presentCurrentAudioPlayerSheet(sourceTab: self.activeTab)
        }
        miniAudioBar.onDragStateChanged = { [weak self] gesture in
            self?.handleMiniAudioBarDrag(gesture)
        }
        miniAudioBar.onVisibilityChanged = { [weak self] _ in
            self?.syncFloatingPlayerButtonInset()
        }

        let miniLeading = miniAudioBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12)
        let miniTop = miniAudioBar.topAnchor.constraint(equalTo: view.topAnchor, constant: 520)
        let miniWidth = miniAudioBar.widthAnchor.constraint(equalToConstant: 366)
        miniAudioBarLeadingConstraint = miniLeading
        miniAudioBarTopConstraint = miniTop
        miniAudioBarWidthConstraint = miniWidth

        bottomPanelBottomConstraint = bottomPanel.bottomAnchor.constraint(
            equalTo: view.bottomAnchor
        )

        addressContainerHeightConstraint = addressContainer.heightAnchor.constraint(
            equalToConstant: 44
        )

        webTopSafeConstraint = webContainer.topAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor
        )
        webTopFullscreenConstraint = webContainer.topAnchor.constraint(
            equalTo: view.topAnchor
        )
        webBottomPanelConstraint = webContainer.bottomAnchor.constraint(
            equalTo: bottomPanel.topAnchor
        )
        webBottomFullscreenConstraint = webContainer.bottomAnchor.constraint(
            equalTo: view.bottomAnchor
        )

        webTopSafeConstraint?.isActive = true
        webBottomPanelConstraint?.isActive = true

        NSLayoutConstraint.activate([
            webContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            homeView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            homeView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            homeView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            homeView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),

            failureOverlayView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            failureOverlayView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            failureOverlayView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            failureOverlayView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),

            statusBarBackgroundView.topAnchor.constraint(equalTo: view.topAnchor),
            statusBarBackgroundView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBarBackgroundView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBarBackgroundView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),

            editingDimmingView.topAnchor.constraint(equalTo: view.topAnchor),
            editingDimmingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            editingDimmingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            editingDimmingView.bottomAnchor.constraint(equalTo: bottomPanel.topAnchor),

            miniLeading,
            miniTop,
            miniWidth,

            bottomPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomPanelBottomConstraint!,

            blurView.topAnchor.constraint(equalTo: bottomPanel.topAnchor),
            blurView.leadingAnchor.constraint(equalTo: bottomPanel.leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: bottomPanel.trailingAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomPanel.bottomAnchor),

            addressContainer.topAnchor.constraint(
                equalTo: bottomPanel.topAnchor,
                constant: 8
            ),
            addressContainer.leadingAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.leadingAnchor,
                constant: 14
            ),
            addressContainer.trailingAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.trailingAnchor,
                constant: -14
            ),
            addressContainerHeightConstraint!,

            addressContentView.topAnchor.constraint(
                equalTo: addressContainer.topAnchor
            ),
            addressContentView.leadingAnchor.constraint(
                equalTo: addressContainer.leadingAnchor
            ),
            addressContentView.trailingAnchor.constraint(
                equalTo: addressContainer.trailingAnchor
            ),
            addressContentView.bottomAnchor.constraint(
                equalTo: addressContainer.bottomAnchor
            ),

            lockButton.leadingAnchor.constraint(
                equalTo: addressContentView.leadingAnchor,
                constant: 10
            ),
            lockButton.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 10
            ),
            lockButton.widthAnchor.constraint(equalToConstant: 24),
            lockButton.heightAnchor.constraint(equalToConstant: 24),

            reloadButton.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor,
                constant: -10
            ),
            reloadButton.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 10
            ),
            reloadButton.widthAnchor.constraint(equalToConstant: 24),
            reloadButton.heightAnchor.constraint(equalToConstant: 24),

            clearButton.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor,
                constant: -10
            ),
            clearButton.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 10
            ),
            clearButton.widthAnchor.constraint(equalToConstant: 24),
            clearButton.heightAnchor.constraint(equalToConstant: 24),

            scanButton.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor,
                constant: -10
            ),
            scanButton.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 10
            ),
            scanButton.widthAnchor.constraint(equalToConstant: 24),
            scanButton.heightAnchor.constraint(equalToConstant: 24),

            expandButton.trailingAnchor.constraint(
                equalTo: reloadButton.leadingAnchor,
                constant: -4
            ),
            expandButton.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 10
            ),
            expandButton.widthAnchor.constraint(equalToConstant: 24),
            expandButton.heightAnchor.constraint(equalToConstant: 24),

            addressField.leadingAnchor.constraint(
                equalTo: lockButton.trailingAnchor,
                constant: 6
            ),
            addressField.trailingAnchor.constraint(
                equalTo: expandButton.leadingAnchor,
                constant: -6
            ),
            addressField.topAnchor.constraint(
                equalTo: addressContentView.topAnchor
            ),
            addressField.bottomAnchor.constraint(
                equalTo: addressContentView.bottomAnchor
            ),

            expandedAddressTextView.leadingAnchor.constraint(
                equalTo: lockButton.trailingAnchor,
                constant: 6
            ),
            expandedAddressTextView.trailingAnchor.constraint(
                equalTo: expandButton.leadingAnchor,
                constant: -6
            ),
            expandedAddressTextView.topAnchor.constraint(
                equalTo: addressContentView.topAnchor,
                constant: 4
            ),
            expandedAddressTextView.bottomAnchor.constraint(
                equalTo: addressContentView.bottomAnchor,
                constant: -4
            ),

            progressView.leadingAnchor.constraint(
                equalTo: addressContentView.leadingAnchor
            ),
            progressView.trailingAnchor.constraint(
                equalTo: addressContentView.trailingAnchor
            ),
            progressView.bottomAnchor.constraint(
                equalTo: addressContentView.bottomAnchor
            ),
            progressView.heightAnchor.constraint(equalToConstant: 2.5),

            navigationStack.topAnchor.constraint(
                equalTo: addressContainer.bottomAnchor,
                constant: 4
            ),
            navigationStack.leadingAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.leadingAnchor,
                constant: 12
            ),
            navigationStack.trailingAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.trailingAnchor,
                constant: -12
            ),
            navigationStack.bottomAnchor.constraint(
                equalTo: bottomPanel.safeAreaLayoutGuide.bottomAnchor,
                constant: -2
            ),
            navigationStack.heightAnchor.constraint(equalToConstant: 40)
        ])
    }

    func configureFailureView() {
        failureOverlayView.translatesAutoresizingMaskIntoConstraints = false
        failureOverlayView.backgroundColor = .systemBackground
        failureOverlayView.isHidden = true

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.05
        card.layer.shadowRadius = 16
        card.layer.shadowOffset = CGSize(width: 0, height: 4)

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.backgroundColor = UIColor.systemRed.withAlphaComponent(0.12)
        iconContainer.layer.cornerRadius = 26
        iconContainer.layer.cornerCurve = .continuous

        failureIconView.translatesAutoresizingMaskIntoConstraints = false
        failureIconView.image = UIImage(
            systemName: "wifi.exclamationmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold)
        )
        failureIconView.tintColor = .systemRed
        failureIconView.contentMode = .scaleAspectFit
        iconContainer.addSubview(failureIconView)

        failureTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        failureTitleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        failureTitleLabel.textColor = .label
        failureTitleLabel.textAlignment = .center
        failureTitleLabel.text = "无法打开网页"

        failureReasonLabel.translatesAutoresizingMaskIntoConstraints = false
        failureReasonLabel.font = .systemFont(ofSize: 13, weight: .regular)
        failureReasonLabel.textColor = .secondaryLabel
        failureReasonLabel.textAlignment = .center
        failureReasonLabel.numberOfLines = 0
        failureReasonLabel.text = "请检查网络连接或网址输入后重试。"

        failureURLLabel.translatesAutoresizingMaskIntoConstraints = false
        failureURLLabel.font = .systemFont(ofSize: 11, weight: .regular)
        failureURLLabel.textColor = .tertiaryLabel
        failureURLLabel.textAlignment = .center
        failureURLLabel.numberOfLines = 2

        failureBackButton.translatesAutoresizingMaskIntoConstraints = false
        var backConfig = UIButton.Configuration.gray()
        backConfig.title = "返回"
        backConfig.cornerStyle = .capsule
        backConfig.baseForegroundColor = .label
        backConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureBackButton.configuration = backConfig
        failureBackButton.addTarget(self, action: #selector(goBack), for: .touchUpInside)

        failureReloadButton.translatesAutoresizingMaskIntoConstraints = false
        var reloadConfig = UIButton.Configuration.filled()
        reloadConfig.title = "重新加载"
        reloadConfig.cornerStyle = .capsule
        reloadConfig.baseBackgroundColor = .systemBlue
        reloadConfig.baseForegroundColor = .white
        reloadConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureReloadButton.configuration = reloadConfig
        failureReloadButton.addTarget(self, action: #selector(handleFailureReload), for: .touchUpInside)

        failureContinueButton.translatesAutoresizingMaskIntoConstraints = false
        var continueConfig = UIButton.Configuration.tinted()
        continueConfig.title = "继续访问"
        continueConfig.cornerStyle = .capsule
        continueConfig.baseBackgroundColor = .systemRed
        continueConfig.baseForegroundColor = .systemRed
        continueConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
            return outgoing
        }
        failureContinueButton.configuration = continueConfig
        failureContinueButton.addTarget(self, action: #selector(handleFailureContinue), for: .touchUpInside)
        failureContinueButton.isHidden = true

        let failureButtons = UIStackView(arrangedSubviews: [failureBackButton, failureReloadButton, failureContinueButton])
        failureButtons.translatesAutoresizingMaskIntoConstraints = false
        failureButtons.axis = .horizontal
        failureButtons.spacing = 10
        failureButtons.distribution = .fillEqually

        let failureStack = UIStackView(arrangedSubviews: [
            iconContainer,
            failureTitleLabel,
            failureReasonLabel,
            failureURLLabel,
            failureButtons
        ])
        failureStack.translatesAutoresizingMaskIntoConstraints = false
        failureStack.axis = .vertical
        failureStack.alignment = .fill
        failureStack.spacing = 10
        failureStack.setCustomSpacing(18, after: failureURLLabel)

        card.addSubview(failureStack)
        failureOverlayView.addSubview(card)

        NSLayoutConstraint.activate([
            iconContainer.widthAnchor.constraint(equalToConstant: 52),
            iconContainer.heightAnchor.constraint(equalToConstant: 52),

            failureIconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            failureIconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            failureIconView.widthAnchor.constraint(equalToConstant: 26),
            failureIconView.heightAnchor.constraint(equalToConstant: 26),

            failureButtons.heightAnchor.constraint(equalToConstant: 40),

            failureStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            failureStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            failureStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            failureStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),

            card.leadingAnchor.constraint(equalTo: failureOverlayView.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(equalTo: failureOverlayView.trailingAnchor, constant: -24),
            card.centerYAnchor.constraint(equalTo: failureOverlayView.centerYAnchor, constant: -30)
        ])
    }

    func makeSpacedThreeLinesIcon() -> UIImage {
        let size = CGSize(width: 20, height: 18)
        let renderer = UIGraphicsImageRenderer(size: size)
        let strokeColor = gentleToolbarIconColor.resolvedColor(with: traitCollection)
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.setLineWidth(1.8)
            cg.setLineCap(.round)
            cg.setStrokeColor(strokeColor.cgColor)

            let yOffsets: [CGFloat] = [2.0, 9.0, 16.0]
            for y in yOffsets {
                cg.move(to: CGPoint(x: 1.5, y: y))
                cg.addLine(to: CGPoint(x: 18.5, y: y))
            }
            cg.strokePath()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    func configureToolbarButton(_ button: TouchButton, imageName: String, pointSize: CGFloat = 18, action: Selector?) {
        var configuration = UIButton.Configuration.plain()
        if imageName == "line.3.horizontal" {
            configuration.image = makeSpacedThreeLinesIcon()
        } else {
            configuration.image = UIImage(
                systemName: imageName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            )
        }
        configuration.baseForegroundColor = gentleToolbarIconColor
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)

        button.configuration = configuration
        button.backgroundColor = .clear
        button.clipsToBounds = false
        if let action = action {
            button.addTarget(self, action: action, for: .touchUpInside)
        }
    }

    func showToastNotice(
        _ text: String,
        actionTitle: String? = nil,
        duration: TimeInterval = 1.8,
        onAction: (() -> Void)? = nil
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.showToastNotice(text, actionTitle: actionTitle, duration: duration, onAction: onAction)
            }
            return
        }
        currentToastView?.layer.removeAllAnimations()
        currentToastView?.removeFromSuperview()
        currentToastAction = nil

        let toast = UIView()
        toast.translatesAutoresizingMaskIntoConstraints = false
        toast.backgroundColor = .white
        toast.layer.cornerRadius = 16
        toast.layer.cornerCurve = .continuous
        toast.layer.borderWidth = 0.5
        toast.layer.borderColor = UIColor(white: 0.88, alpha: 1.0).cgColor
        toast.layer.shadowColor = UIColor.black.cgColor
        toast.layer.shadowOpacity = 0.08
        toast.layer.shadowOffset = CGSize(width: 0, height: 3)
        toast.layer.shadowRadius = 8

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = text
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.numberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toast.addSubview(label)

        let hasAction = (actionTitle?.isEmpty == false) && (onAction != nil)
        if hasAction, let title = actionTitle {
            currentToastAction = onAction
            label.textAlignment = .left

            let separator = UIView()
            separator.translatesAutoresizingMaskIntoConstraints = false
            separator.backgroundColor = UIColor(white: 0.88, alpha: 1.0)

            let actionButton = TouchButton()
            actionButton.translatesAutoresizingMaskIntoConstraints = false
            actionButton.setTitle(title, for: .normal)
            actionButton.setTitleColor(.systemBlue, for: .normal)
            actionButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
            actionButton.hitTestInsets = UIEdgeInsets(top: -8, left: -10, bottom: -8, right: -12)
            actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            actionButton.setContentHuggingPriority(.required, for: .horizontal)
            actionButton.addTarget(self, action: #selector(handleToastActionTapped), for: .touchUpInside)

            toast.addSubview(separator)
            toast.addSubview(actionButton)

            let tapToast = UITapGestureRecognizer(target: self, action: #selector(handleToastActionTapped))
            toast.addGestureRecognizer(tapToast)

            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: toast.topAnchor, constant: 9),
                label.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -9),
                label.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 14),

                separator.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
                separator.centerYAnchor.constraint(equalTo: toast.centerYAnchor),
                separator.widthAnchor.constraint(equalToConstant: 0.5),
                separator.heightAnchor.constraint(equalToConstant: 14),

                actionButton.leadingAnchor.constraint(equalTo: separator.trailingAnchor, constant: 10),
                actionButton.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -14),
                actionButton.centerYAnchor.constraint(equalTo: toast.centerYAnchor)
            ])
        } else {
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: toast.topAnchor, constant: 8),
                label.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -8),
                label.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -16)
            ])
        }

        view.addSubview(toast)
        currentToastView = toast
        PerformanceDebugManager.shared.bringOverlayToFront(below: toast)

        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toast.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            toast.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            toast.bottomAnchor.constraint(equalTo: bottomPanel.topAnchor, constant: -14)
        ])

        toast.alpha = 0
        UIView.animate(withDuration: 0.18) { toast.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.8, duration)) { [weak self, weak toast] in
            guard let toast = toast else { return }
            UIView.animate(withDuration: 0.2, animations: { toast.alpha = 0 }) { _ in
                if self?.currentToastView === toast {
                    self?.currentToastView = nil
                    self?.currentToastAction = nil
                }
                toast.removeFromSuperview()
            }
        }
    }

    @objc func handleToastActionTapped() {
        let action = currentToastAction
        currentToastAction = nil
        if let toast = currentToastView {
            currentToastView = nil
            toast.layer.removeAllAnimations()
            toast.removeFromSuperview()
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        action?()
    }
}
