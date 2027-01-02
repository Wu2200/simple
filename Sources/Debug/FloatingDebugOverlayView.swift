import UIKit

final class FloatingDebugOverlayView: UIView {
    private let posXKey = "simple_perf_debug_pill_x_v1"
    private let posYKey = "simple_perf_debug_pill_y_v1"

    private let pillContainer = UIView()
    private let statusDot = UIView()
    private let pillLabel = UILabel()
    private let pillDivider = UIView()
    private let pillCopyButton = TouchButton()

    private let panelContainer = UIView()
    private let panelBackgroundView = UIView()
    private let panelHeaderView = UIView()
    private let panelTitleLabel = UILabel()
    private let refreshButton = TouchButton()
    private let clearButton = TouchButton()
    private let closePanelButton = TouchButton()
    private let segmentControl = UISegmentedControl(items: ["概览", "网页", "网络", "日志"])
    private let contentTextView = UITextView()
    private let copyFullButton = TouchButton()

    private var hasInitializedPositions = false
    private var pillOrigin: CGPoint = .zero
    private var panelOrigin: CGPoint = .zero
    private var dragStartOrigin: CGPoint = .zero
    private var isDraggingPanel = false

    private var lastPageURL = ""
    private var lastDevice: DebugDeviceSnapshot?
    private var lastNative: DebugNativeSnapshot?
    private var lastWebSummary: DebugWebSummary?
    private var lastWebSnapshot: DebugWebSnapshot?
    private var lastWebUnresponsive = false
    private var lastEvents: [DebugEventEntry] = []

    private(set) var isExpanded = false

    var isUserInteracting: Bool {
        contentTextView.isTracking || contentTextView.isDragging || contentTextView.isDecelerating || isDraggingPanel
    }

    var onCopyTapped: ((@escaping (Bool) -> Void) -> Void)?
    var onRefreshTapped: (() -> Void)?
    var onClearTapped: (() -> Void)?
    var onExpandChanged: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        setupPill()
        setupPanel()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isOpaque = false
        setupPill()
        setupPanel()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01 else { return nil }
        if !panelContainer.isHidden {
            let panelPoint = convert(point, to: panelContainer)
            if panelContainer.bounds.contains(panelPoint) {
                return panelContainer.hitTest(panelPoint, with: event)
            }
            return nil
        }
        if !pillContainer.isHidden {
            let pillPoint = convert(point, to: pillContainer)
            if pillContainer.bounds.contains(pillPoint) {
                return pillContainer.hitTest(pillPoint, with: event)
            }
        }
        return nil
    }

    func containsInteractivePoint(_ point: CGPoint) -> Bool {
        if !panelContainer.isHidden {
            return panelContainer.frame.contains(point)
        }
        if !pillContainer.isHidden {
            return pillContainer.frame.contains(point)
        }
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }

        let pillSize = CGSize(width: 176, height: 34)
        let panelWidth = min(bounds.width - 24, 344)
        let panelHeight = min(max(bounds.height * 0.56, 300), 420)
        let panelSize = CGSize(width: panelWidth, height: panelHeight)

        if !hasInitializedPositions {
            hasInitializedPositions = true
            let defaults = UserDefaults.standard
            if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
                pillOrigin = CGPoint(
                    x: CGFloat(defaults.double(forKey: posXKey)),
                    y: CGFloat(defaults.double(forKey: posYKey))
                )
            } else {
                pillOrigin = CGPoint(
                    x: bounds.width - pillSize.width - 10,
                    y: safeAreaInsets.top + 54
                )
            }
            panelOrigin = CGPoint(
                x: (bounds.width - panelSize.width) / 2,
                y: safeAreaInsets.top + 48
            )
        }

        pillOrigin = clampedPillOrigin(pillOrigin, size: pillSize)
        panelOrigin = clampedPanelOrigin(panelOrigin, size: panelSize)
        pillContainer.frame = CGRect(origin: pillOrigin, size: pillSize)
        panelContainer.frame = CGRect(origin: panelOrigin, size: panelSize)
        pillContainer.layer.shadowPath = UIBezierPath(roundedRect: pillContainer.bounds, cornerRadius: 17).cgPath
        panelContainer.layer.shadowPath = UIBezierPath(roundedRect: panelContainer.bounds, cornerRadius: 18).cgPath
    }

    private func setupPill() {
        pillContainer.backgroundColor = UIColor(white: 0.1, alpha: 0.86)
        pillContainer.layer.cornerRadius = 17
        pillContainer.layer.cornerCurve = .continuous
        pillContainer.layer.borderWidth = 0.6
        pillContainer.layer.borderColor = UIColor(white: 1.0, alpha: 0.18).cgColor
        pillContainer.layer.shadowColor = UIColor.black.cgColor
        pillContainer.layer.shadowOpacity = 0.24
        pillContainer.layer.shadowRadius = 8
        pillContainer.layer.shadowOffset = CGSize(width: 0, height: 3)

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.backgroundColor = .systemGreen
        statusDot.layer.cornerRadius = 4
        statusDot.isUserInteractionEnabled = false

        pillLabel.translatesAutoresizingMaskIntoConstraints = false
        pillLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        pillLabel.textColor = .white
        pillLabel.text = "60 FPS · 0M"
        pillLabel.lineBreakMode = .byClipping
        pillLabel.isUserInteractionEnabled = false

        pillDivider.translatesAutoresizingMaskIntoConstraints = false
        pillDivider.backgroundColor = UIColor(white: 1.0, alpha: 0.22)
        pillDivider.isUserInteractionEnabled = false

        pillCopyButton.translatesAutoresizingMaskIntoConstraints = false
        pillCopyButton.tintColor = .white
        pillCopyButton.setImage(
            UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)),
            for: .normal
        )
        pillCopyButton.hitTestInsets = UIEdgeInsets(top: -6, left: -4, bottom: -6, right: -6)
        pillCopyButton.addTarget(self, action: #selector(handleQuickCopy), for: .touchUpInside)

        pillContainer.addSubview(statusDot)
        pillContainer.addSubview(pillLabel)
        pillContainer.addSubview(pillDivider)
        pillContainer.addSubview(pillCopyButton)

        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 10),
            statusDot.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),

            pillLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 6),
            pillLabel.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillLabel.trailingAnchor.constraint(equalTo: pillDivider.leadingAnchor, constant: -6),

            pillDivider.trailingAnchor.constraint(equalTo: pillCopyButton.leadingAnchor, constant: -2),
            pillDivider.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillDivider.widthAnchor.constraint(equalToConstant: 0.7),
            pillDivider.heightAnchor.constraint(equalToConstant: 16),

            pillCopyButton.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -4),
            pillCopyButton.centerYAnchor.constraint(equalTo: pillContainer.centerYAnchor),
            pillCopyButton.widthAnchor.constraint(equalToConstant: 30),
            pillCopyButton.heightAnchor.constraint(equalToConstant: 30)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePillTap))
        pillContainer.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePillPan(_:)))
        pillContainer.addGestureRecognizer(pan)

        addSubview(pillContainer)
    }

    private func setupPanel() {
        panelContainer.isHidden = true
        panelContainer.backgroundColor = .clear
        panelContainer.layer.cornerRadius = 18
        panelContainer.layer.cornerCurve = .continuous
        panelContainer.layer.borderWidth = 0.6
        panelContainer.layer.borderColor = UIColor.separator.cgColor
        panelContainer.layer.shadowColor = UIColor.black.cgColor
        panelContainer.layer.shadowOpacity = 0.22
        panelContainer.layer.shadowRadius = 14
        panelContainer.layer.shadowOffset = CGSize(width: 0, height: 6)

        panelBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        panelBackgroundView.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.96)
        panelBackgroundView.layer.cornerRadius = 18
        panelBackgroundView.layer.cornerCurve = .continuous
        panelBackgroundView.clipsToBounds = true
        panelContainer.addSubview(panelBackgroundView)

        panelHeaderView.translatesAutoresizingMaskIntoConstraints = false
        panelHeaderView.backgroundColor = .clear
        let headerPan = UIPanGestureRecognizer(target: self, action: #selector(handlePanelPan(_:)))
        panelHeaderView.addGestureRecognizer(headerPan)

        panelTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        panelTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        panelTitleLabel.textColor = .label
        panelTitleLabel.text = "性能调试"

        configureHeaderIconButton(refreshButton, symbol: "arrow.clockwise", action: #selector(handleRefresh))
        configureHeaderIconButton(clearButton, symbol: "trash", action: #selector(handleClear))
        configureHeaderIconButton(closePanelButton, symbol: "xmark", action: #selector(handleCollapse))

        let headerButtons = UIStackView(arrangedSubviews: [refreshButton, clearButton, closePanelButton])
        headerButtons.translatesAutoresizingMaskIntoConstraints = false
        headerButtons.axis = .horizontal
        headerButtons.spacing = 6
        headerButtons.alignment = .center

        panelHeaderView.addSubview(panelTitleLabel)
        panelHeaderView.addSubview(headerButtons)

        segmentControl.translatesAutoresizingMaskIntoConstraints = false
        segmentControl.selectedSegmentIndex = 0
        segmentControl.addTarget(self, action: #selector(handleSegmentChanged), for: .valueChanged)

        contentTextView.translatesAutoresizingMaskIntoConstraints = false
        contentTextView.isEditable = false
        contentTextView.isSelectable = true
        contentTextView.backgroundColor = .secondarySystemBackground
        contentTextView.layer.cornerRadius = 12
        contentTextView.layer.cornerCurve = .continuous
        contentTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        contentTextView.textColor = .label
        contentTextView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        contentTextView.alwaysBounceVertical = true
        contentTextView.layoutManager.allowsNonContiguousLayout = true

        copyFullButton.translatesAutoresizingMaskIntoConstraints = false
        var copyConfig = UIButton.Configuration.filled()
        copyConfig.title = "一键复制调试数据"
        copyConfig.image = UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        copyConfig.imagePadding = 6
        copyConfig.cornerStyle = .capsule
        copyConfig.baseBackgroundColor = .systemBlue
        copyConfig.baseForegroundColor = .white
        copyConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 13.5, weight: .semibold)
            return outgoing
        }
        copyFullButton.configuration = copyConfig
        copyFullButton.addTarget(self, action: #selector(handleFullCopy), for: .touchUpInside)

        panelBackgroundView.addSubview(panelHeaderView)
        panelBackgroundView.addSubview(segmentControl)
        panelBackgroundView.addSubview(contentTextView)
        panelBackgroundView.addSubview(copyFullButton)

        NSLayoutConstraint.activate([
            panelBackgroundView.topAnchor.constraint(equalTo: panelContainer.topAnchor),
            panelBackgroundView.leadingAnchor.constraint(equalTo: panelContainer.leadingAnchor),
            panelBackgroundView.trailingAnchor.constraint(equalTo: panelContainer.trailingAnchor),
            panelBackgroundView.bottomAnchor.constraint(equalTo: panelContainer.bottomAnchor),

            panelHeaderView.topAnchor.constraint(equalTo: panelBackgroundView.topAnchor),
            panelHeaderView.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor),
            panelHeaderView.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor),
            panelHeaderView.heightAnchor.constraint(equalToConstant: 40),

            panelTitleLabel.leadingAnchor.constraint(equalTo: panelHeaderView.leadingAnchor, constant: 14),
            panelTitleLabel.centerYAnchor.constraint(equalTo: panelHeaderView.centerYAnchor),

            headerButtons.trailingAnchor.constraint(equalTo: panelHeaderView.trailingAnchor, constant: -8),
            headerButtons.centerYAnchor.constraint(equalTo: panelHeaderView.centerYAnchor),

            segmentControl.topAnchor.constraint(equalTo: panelHeaderView.bottomAnchor, constant: 2),
            segmentControl.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            segmentControl.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            segmentControl.heightAnchor.constraint(equalToConstant: 28),

            contentTextView.topAnchor.constraint(equalTo: segmentControl.bottomAnchor, constant: 8),
            contentTextView.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            contentTextView.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            contentTextView.bottomAnchor.constraint(equalTo: copyFullButton.topAnchor, constant: -10),

            copyFullButton.leadingAnchor.constraint(equalTo: panelBackgroundView.leadingAnchor, constant: 12),
            copyFullButton.trailingAnchor.constraint(equalTo: panelBackgroundView.trailingAnchor, constant: -12),
            copyFullButton.bottomAnchor.constraint(equalTo: panelBackgroundView.bottomAnchor, constant: -10),
            copyFullButton.heightAnchor.constraint(equalToConstant: 36)
        ])

        addSubview(panelContainer)
    }

    private func configureHeaderIconButton(_ button: TouchButton, symbol: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .secondaryLabel
        button.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)),
            for: .normal
        )
        button.addTarget(self, action: action, for: .touchUpInside)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    func updatePill(text: String, statusColor: UIColor) {
        pillLabel.text = text
        statusDot.backgroundColor = statusColor
    }

    func updatePanelContent(
        pageURL: String,
        device: DebugDeviceSnapshot,
        native: DebugNativeSnapshot,
        webSummary: DebugWebSummary?,
        webSnapshot: DebugWebSnapshot,
        isWebUnresponsive: Bool,
        events: [DebugEventEntry]
    ) {
        lastPageURL = pageURL
        lastDevice = device
        lastNative = native
        lastWebSummary = webSummary
        lastWebSnapshot = webSnapshot
        lastWebUnresponsive = isWebUnresponsive
        lastEvents = events
        renderSelectedSegment()
    }

    private func renderSelectedSegment(resetScroll: Bool = false) {
        if !resetScroll && isUserInteracting {
            return
        }
        guard let device = lastDevice, let native = lastNative, let web = lastWebSnapshot else { return }

        let text: String
        switch segmentControl.selectedSegmentIndex {
        case 0:
            text = formatOverviewText(device: device, native: native, summary: lastWebSummary, web: web)
        case 1:
            text = formatWebText(native: native, web: web)
        case 2:
            text = formatNetworkText(web: web)
        default:
            text = formatLogsText(web: web, events: lastEvents)
        }

        if contentTextView.text == text {
            return
        }
        let savedOffset = resetScroll ? .zero : contentTextView.contentOffset
        contentTextView.text = text
        if savedOffset.y > 0 {
            let maxOffsetY = max(0, contentTextView.contentSize.height - contentTextView.bounds.height)
            contentTextView.setContentOffset(CGPoint(x: 0, y: min(savedOffset.y, maxOffsetY)), animated: false)
        } else if resetScroll {
            contentTextView.setContentOffset(.zero, animated: false)
        }
    }

    private func formatOverviewText(
        device: DebugDeviceSnapshot,
        native: DebugNativeSnapshot,
        summary: DebugWebSummary?,
        web: DebugWebSnapshot
    ) -> String {
        let webFPS = summary?.webFPS ?? web.webFPS
        let webMinFPS = summary?.minWebFPS ?? web.minWebFPS
        let maxRafGap = summary?.maxRafGapMs ?? web.maxRafGapMs
        let loopLag = summary?.eventLoopMaxLagMs ?? web.eventLoopMaxLagMs
        let domNodes = summary?.domNodeCount ?? web.domNodeCount
        let mutRate = summary?.mutationRatePerSec ?? web.mutationRatePerSec
        let longTaskCount = summary?.longTaskCount ?? web.longTaskCount
        let longTaskMax = summary?.longTaskMaxMs ?? web.longTaskMaxMs

        let webStatus = lastWebUnresponsive ? "主线程无响应" : String(format: "%.1f FPS (低 %.1f)", webFPS, webMinFPS)
        let lines = [
            "页面: \(lastPageURL.isEmpty ? "主页" : lastPageURL)",
            "",
            "[设备与系统]",
            "机型: \(device.machine) | \(device.systemName) \(device.systemVersion) (\(device.osBuild))",
            "核心: \(device.activeProcessorCount)/\(device.processorCount) | 屏幕: \(Int(device.screenWidth))x\(Int(device.screenHeight))@\(Int(device.screenScale))x \(device.maxRefreshRateHz)Hz",
            "总内存: \(Int(device.physicalMemoryMB)) MB | 发热: \(device.thermalState) | 低电量: \(device.isLowPowerMode ? "开" : "关")",
            "",
            "[原生 App]",
            "FPS: \(native.currentFPS) | 最低: \(native.minFPS) | 平均: \(native.avgFPS)",
            "最大帧耗: \(native.maxFrameDurationMs) ms | 掉帧>33ms: \(native.jankFramesOver33ms) | 卡顿>100ms: \(native.severeStallsOver100ms) | 冻结>250ms: \(native.freezeStallsOver250ms)",
            "物理内存: \(native.physFootprintMB) MB | 驻留: \(native.residentMemoryMB) MB | 剩余可用: \(native.availableMemoryMB) MB",
            "App CPU: \(native.appCPUUsagePercent)% | 内存警告: \(native.memoryWarningCount) | 渲染进程终止: \(native.webProcessTerminationCount)",
            "标签页: \(native.tabCount) (已加载 \(native.loadedWebTabCount)) | 模式: \(native.userAgentMode) / \(native.preferredContentMode)",
            "导航状态: tab=\(native.activeTabIsLoading ? "加载中" : "空闲") | wv=\(native.activeTabWebViewIsLoading ? "加载中" : "空闲") \(Int((native.activeTabEstimatedProgress * 100).rounded()))% | 提交=\(native.activeTabHasCommitted ? "是" : "否") | 遮罩=\(native.activeTabReloadCoverVisible ? "显示" : "隐藏")",
            "旋转状态: device=\(native.deviceOrientation) | scene=\(native.sceneOrientation) | videoFS=\(native.videoPlayerFullscreen ? "开" : "关") | top=\(native.topViewControllerName)",
            "方向权限: \(native.supportedOrientationsMask)",
            "",
            "[网页实时]",
            "网页帧率: \(webStatus)",
            "最大rAF间隔: \(maxRafGap) ms | 事件循环最大延迟: \(loopLag) ms",
            "LongTask: \(longTaskCount)次 (最长 \(longTaskMax) ms) | DOM节点: \(domNodes) | DOM变更: \(mutRate)/s",
            "",
            "[拦截与优化]",
            "广告过滤: 全局\(native.adBlockGlobalEnabled ? "开" : "关") / 当前站\(native.adBlockEnabledForHost ? "开" : "关") | 规则数: \(native.adBlockTotalRuleCount) | 样式脚本: \(native.adBlockCosmeticScriptChars / 1024) KB",
            "WebView脚本数: \(native.activeTabUserScriptCount) (\(native.activeTabUserScriptChars / 1024) KB) | 命中油猴: \(native.matchedUserScripts.count)个",
            "原生桥计数: \(formatCounters(native.nativeCounters))"
        ]
        return lines.joined(separator: "\n")
    }

    private func formatWebText(native: DebugNativeSnapshot, web: DebugWebSnapshot) -> String {
        var lines: [String] = []
        if let err = web.probeError, !err.isEmpty {
            lines.append("探针状态: \(err)")
            lines.append("")
        }
        lines.append(contentsOf: [
            "[页面渲染与卡顿]",
            "状态: \(web.readyState) / \(web.visibilityState) | 视口: \(web.viewportWidth)x\(web.viewportHeight) @\(web.devicePixelRatio)x",
            "网页FPS: \(web.webFPS) (最低 \(web.minWebFPS)) | 最大rAF间隔: \(web.maxRafGapMs) ms",
            "rAF掉帧: >50ms \(web.rafStallsOver50ms)次 | >100ms \(web.rafStallsOver100ms)次 | >250ms \(web.rafStallsOver250ms)次",
            "事件循环延迟: 最大 \(web.eventLoopMaxLagMs) ms | >100ms \(web.eventLoopStallsOver100ms)次",
            "LongTask API: \(web.supportsLongTaskAPI ? "支持" : "不支持") | 次数 \(web.longTaskCount) | 总计 \(web.longTaskTotalMs) ms | 最长 \(web.longTaskMaxMs) ms",
            "",
            "[DOM 与 CSS 复杂度]",
            "DOM节点: \(web.domNodeCount) | 采样最大深度: \(web.maxDomDepthSampled) | 文本字符: \(web.textCharCount)",
            "结构与主文档: head \(web.headChildCount)子 | body \(web.bodyChildCount)子/\(web.bodyHtmlLength)字 | 传输 \(web.documentTransferBytes)B / 解码 \(web.documentDecodedBytes)B\(web.documentResponseStatus.map { " | HTTP \($0)" } ?? "")",
            "元素分布: iframe \(web.iframeCount) | canvas \(web.canvasCount) | svg \(web.svgCount) | img \(web.imgCount) | video \(web.videoCount) | script \(web.scriptTagCount)",
            "DOM变更: 当前 \(web.mutationRatePerSec)/s | 峰值 \(web.peakMutationRatePerSec)/s | 累计批次 \(web.totalMutationBatches) | 新增 \(web.totalAddedNodes) / 移除 \(web.totalRemovedNodes)",
            "样式表: \(web.styleSheetCount) | 可读CSS规则: \(web.accessibleCssRuleCount) | AdBlock样式: \(web.adBlockStyleChars) 字符",
            "CSS :has(): \(web.supportsCssHas ? "支持" : "不支持") | AdBlock回退选择器: \(web.adBlockFallbackSelectorCount)",
            "高开销样式抽样(\(web.sampledElementsCount)个): backdrop-filter \(web.backdropFilterCount) | box-shadow \(web.boxShadowCount) | filter \(web.cssFilterCount) | animation \(web.animatedElementCount) | fixed/sticky \(web.fixedOrStickyCount)",
            "",
            "[运行环境]",
            "ServiceWorker: \(web.hasServiceWorkerController ? "活跃" : "无") | WebGL: \(web.webglRenderer)",
            "命中用户脚本: \(native.matchedUserScripts.isEmpty ? "无" : native.matchedUserScripts.joined(separator: ", "))"
        ])
        if !web.navigationTimingMs.isEmpty {
            let timingPairs = web.navigationTimingMs.keys.sorted().map { "\($0)=\(web.navigationTimingMs[$0] ?? 0)ms" }
            lines.append("")
            lines.append("[加载阶段]")
            lines.append(timingPairs.joined(separator: " | "))
        }
        return lines.joined(separator: "\n")
    }

    private func formatNetworkText(web: DebugWebSnapshot) -> String {
        var lines = [
            "[实时连接]",
            "活跃连接: fetch \(web.activeFetchCount) | xhr \(web.activeXhrCount) | SSE \(web.activeEventSourceCount) | WS \(web.activeWebSocketCount)",
            "累计请求: fetch \(web.totalFetchCount) | xhr \(web.totalXhrCount) | 资源条目 \(web.totalResourceCount) (传输 \(web.totalResourceTransferKB) KB)"
        ]

        if !web.resourceCountsByType.isEmpty {
            let breakdown = web.resourceCountsByType.keys.sorted().map { "\($0):\(web.resourceCountsByType[$0] ?? 0)" }.joined(separator: " ")
            lines.append("资源分类: \(breakdown)")
        }

        lines.append("")
        lines.append("[慢请求 Top]")
        if web.slowResources.isEmpty {
            lines.append("暂无 >300ms 慢资源记录")
        } else {
            for item in web.slowResources {
                lines.append("\(Int(item.durationMs))ms [\(item.initiatorType)] \(item.url)")
            }
        }

        lines.append("")
        lines.append("[失败或超时请求]")
        if web.recentNetworkErrors.isEmpty {
            lines.append("暂无异常网络请求")
        } else {
            for item in web.recentNetworkErrors.reversed() {
                lines.append("[\(item.timestamp)] \(item.kind) \(item.method) \(item.status) \(Int(item.durationMs))ms \(item.error) \(item.url)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private func formatLogsText(web: DebugWebSnapshot, events: [DebugEventEntry]) -> String {
        var lines: [String] = []
        lines.append("[网页错误]")
        if web.recentWebErrors.isEmpty {
            lines.append("暂无网页报错")
        } else {
            lines.append(contentsOf: web.recentWebErrors.reversed())
        }

        lines.append("")
        lines.append("[运行事件]")
        if events.isEmpty {
            lines.append("暂无事件")
        } else {
            for item in events.reversed() {
                lines.append("[\(item.timestamp)] [\(item.category)/\(item.level)] \(item.message)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func formatCounters(_ counters: [String: Int]) -> String {
        guard !counters.isEmpty else { return "无" }
        return counters.keys.sorted().map { "\($0)=\(counters[$0] ?? 0)" }.joined(separator: ", ")
    }

    private func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        pillContainer.isHidden = expanded
        panelContainer.isHidden = !expanded
        onExpandChanged?(expanded)
    }

    @objc private func handlePillTap() {
        setExpanded(true)
    }

    @objc private func handleCollapse() {
        setExpanded(false)
    }

    @objc private func handleRefresh() {
        onRefreshTapped?()
    }

    @objc private func handleClear() {
        onClearTapped?()
    }

    @objc private func handleSegmentChanged() {
        renderSelectedSegment(resetScroll: true)
    }

    @objc private func handleQuickCopy() {
        onCopyTapped? { [weak self] _ in
            guard let self = self else { return }
            self.pillCopyButton.setImage(
                UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)),
                for: .normal
            )
            self.pillCopyButton.tintColor = .systemGreen
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                self.pillCopyButton.setImage(
                    UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)),
                    for: .normal
                )
                self.pillCopyButton.tintColor = .white
            }
        }
    }

    @objc private func handleFullCopy() {
        onCopyTapped? { [weak self] _ in
            guard let self = self else { return }
            var config = self.copyFullButton.configuration
            config?.title = "已复制到剪贴板"
            config?.baseBackgroundColor = .systemGreen
            self.copyFullButton.configuration = config
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                var restored = self.copyFullButton.configuration
                restored?.title = "一键复制调试数据"
                restored?.baseBackgroundColor = .systemBlue
                self.copyFullButton.configuration = restored
            }
        }
    }

    @objc private func handlePillPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            dragStartOrigin = pillContainer.frame.origin
        case .changed:
            let next = CGPoint(x: dragStartOrigin.x + translation.x, y: dragStartOrigin.y + translation.y)
            pillOrigin = clampedPillOrigin(next, size: pillContainer.bounds.size)
            pillContainer.frame.origin = pillOrigin
        case .ended, .cancelled:
            let size = pillContainer.bounds.size
            let snapLeft = (pillContainer.center.x < bounds.midX)
            let snappedX = snapLeft ? 10 : (bounds.width - size.width - 10)
            let target = clampedPillOrigin(CGPoint(x: snappedX, y: pillContainer.frame.origin.y), size: size)
            pillOrigin = target
            UserDefaults.standard.set(Double(target.x), forKey: posXKey)
            UserDefaults.standard.set(Double(target.y), forKey: posYKey)
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.pillContainer.frame.origin = target
            }
        default:
            break
        }
    }

    @objc private func handlePanelPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            isDraggingPanel = true
            dragStartOrigin = panelContainer.frame.origin
        case .changed:
            let next = CGPoint(x: dragStartOrigin.x + translation.x, y: dragStartOrigin.y + translation.y)
            panelOrigin = clampedPanelOrigin(next, size: panelContainer.bounds.size)
            panelContainer.frame.origin = panelOrigin
        case .ended, .cancelled, .failed:
            isDraggingPanel = false
        default:
            break
        }
    }

    private func clampedPillOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
        let minX: CGFloat = 8
        let maxX = max(minX, bounds.width - size.width - 8)
        let minY = safeAreaInsets.top + 8
        let maxY = max(minY, bounds.height - safeAreaInsets.bottom - size.height - 104)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    private func clampedPanelOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
        let minX: CGFloat = 8
        let maxX = max(minX, bounds.width - size.width - 8)
        let minY = safeAreaInsets.top + 8
        let maxY = max(minY, bounds.height - safeAreaInsets.bottom - size.height - 16)
        return CGPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }
}
