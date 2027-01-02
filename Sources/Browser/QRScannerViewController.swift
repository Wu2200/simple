import AVFoundation
import CoreImage
import PhotosUI
import UIKit
import UniformTypeIdentifiers

final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate, PHPickerViewControllerDelegate {
    var onScanned: ((String) -> Void)?

    private let sessionQueue = DispatchQueue(label: "SimpleBrowser.QRScannerSessionQueue")
    private let captureSession = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var didEmitResult = false
    private var isTorchOn = false

    private let closeButton = TouchButton()
    private let torchButton = TouchButton()
    private let albumButton = TouchButton()
    private let tipLabel = UILabel()
    private let frameView = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        setupOverlayUI()
        checkPermissionAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        resumeCaptureSessionIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pauseCaptureSession()
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    static func decodeQRCodes(from image: UIImage) -> [String] {
        let normalizedImage: UIImage
        if image.imageOrientation != .up {
            let format = UIGraphicsImageRendererFormat()
            format.scale = max(1.0, image.scale)
            let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
            normalizedImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        } else {
            normalizedImage = image
        }

        let ciImage: CIImage
        if let cgImage = normalizedImage.cgImage {
            ciImage = CIImage(cgImage: cgImage)
        } else if let directCI = CIImage(image: normalizedImage) {
            ciImage = directCI
        } else {
            return []
        }

        let context = CIContext(options: nil)
        guard let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: context,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        ) else {
            return []
        }

        var seen = Set<String>()
        var results: [String] = []
        for feature in detector.features(in: ciImage) {
            guard let qr = feature as? CIQRCodeFeature,
                  let raw = qr.messageString?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  seen.insert(raw).inserted else {
                continue
            }
            results.append(raw)
        }
        return results
    }

    private func setupOverlayUI() {
        frameView.translatesAutoresizingMaskIntoConstraints = false
        frameView.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        frameView.layer.borderWidth = 2.0
        frameView.layer.cornerRadius = 20
        frameView.layer.cornerCurve = .continuous
        frameView.backgroundColor = .clear
        frameView.isUserInteractionEnabled = false

        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        tipLabel.text = "将二维码放入框内自动扫描"
        tipLabel.font = .systemFont(ofSize: 15, weight: .medium)
        tipLabel.textColor = .white
        tipLabel.textAlignment = .center

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.backgroundColor = UIColor(white: 0.15, alpha: 0.72)
        closeButton.layer.cornerRadius = 22
        closeButton.tintColor = .white
        closeButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)),
            for: .normal
        )
        closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)

        torchButton.translatesAutoresizingMaskIntoConstraints = false
        torchButton.backgroundColor = UIColor(white: 0.15, alpha: 0.72)
        torchButton.layer.cornerRadius = 22
        torchButton.tintColor = .white
        torchButton.isHidden = true
        torchButton.setImage(
            UIImage(systemName: "flashlight.off.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)),
            for: .normal
        )
        torchButton.addTarget(self, action: #selector(handleToggleTorch), for: .touchUpInside)

        albumButton.translatesAutoresizingMaskIntoConstraints = false
        var albumConfig = UIButton.Configuration.plain()
        albumConfig.title = "从相册选择"
        albumConfig.image = UIImage(
            systemName: "photo.on.rectangle.angled",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        )
        albumConfig.imagePadding = 8
        albumConfig.baseForegroundColor = .white
        albumConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20)
        albumConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 15, weight: .medium)
            return outgoing
        }
        albumButton.configuration = albumConfig
        albumButton.backgroundColor = UIColor(white: 0.18, alpha: 0.78)
        albumButton.layer.cornerRadius = 22
        albumButton.layer.cornerCurve = .continuous
        albumButton.clipsToBounds = true
        albumButton.addTarget(self, action: #selector(handlePickFromAlbum), for: .touchUpInside)

        view.addSubview(frameView)
        view.addSubview(tipLabel)
        view.addSubview(closeButton)
        view.addSubview(torchButton)
        view.addSubview(albumButton)

        let preferredFrameHeight = frameView.heightAnchor.constraint(equalToConstant: 240)
        preferredFrameHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            frameView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            frameView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -28),
            frameView.topAnchor.constraint(greaterThanOrEqualTo: closeButton.bottomAnchor, constant: 12),
            frameView.widthAnchor.constraint(equalTo: frameView.heightAnchor),
            preferredFrameHeight,

            tipLabel.topAnchor.constraint(equalTo: frameView.bottomAnchor, constant: 20),
            tipLabel.bottomAnchor.constraint(lessThanOrEqualTo: albumButton.topAnchor, constant: -14),
            tipLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            tipLabel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),

            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            closeButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),

            torchButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            torchButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            torchButton.widthAnchor.constraint(equalToConstant: 44),
            torchButton.heightAnchor.constraint(equalToConstant: 44),

            albumButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            albumButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            albumButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func resumeCaptureSessionIfNeeded() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.isConfigured, !self.captureSession.isRunning, !self.didEmitResult else { return }
            self.captureSession.startRunning()
        }
    }

    private func pauseCaptureSession() {
        setTorchEnabled(false)
        sessionQueue.async { [weak self] in
            guard let self = self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
        }
    }

    private func checkPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.showCameraDeniedAlert()
                    }
                }
            }
        default:
            showCameraDeniedAlert()
        }
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self = self, !self.isConfigured else { return }
            self.captureSession.beginConfiguration()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.captureSession.canAddInput(input) else {
                self.captureSession.commitConfiguration()
                DispatchQueue.main.async {
                    self.showUnavailableAlert()
                }
                return
            }
            self.captureSession.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard self.captureSession.canAddOutput(output) else {
                self.captureSession.commitConfiguration()
                DispatchQueue.main.async {
                    self.showUnavailableAlert()
                }
                return
            }
            self.captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            self.captureSession.commitConfiguration()
            self.isConfigured = true
            self.captureSession.startRunning()

            DispatchQueue.main.async {
                let preview = AVCaptureVideoPreviewLayer(session: self.captureSession)
                preview.videoGravity = .resizeAspectFill
                preview.frame = self.view.bounds
                self.view.layer.insertSublayer(preview, at: 0)
                self.previewLayer = preview
                self.torchButton.isHidden = !device.hasTorch
            }
        }
    }

    private func showCameraDeniedAlert() {
        let alert = UIAlertController(
            title: "无法访问相机",
            message: "请在系统设置中允许浏览器使用相机，或直接从相册选择二维码图片。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "从相册选择", style: .default) { [weak self] _ in
            self?.presentPhotoPicker()
        })
        alert.addAction(UIAlertAction(title: "前往设置", style: .default) { [weak self] _ in
            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(settingsURL)
            }
            self?.dismiss(animated: true)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    private func showUnavailableAlert() {
        let alert = UIAlertController(
            title: "相机不可用",
            message: "当前设备不支持或无法启动摄像头扫码，你也可以从相册选择二维码图片。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "从相册选择", style: .default) { [weak self] _ in
            self?.presentPhotoPicker()
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    private func showNoQRCodeAlert() {
        let alert = UIAlertController(
            title: "未识别到二维码",
            message: "所选图片中未找到可识别的二维码，请更换清晰图片或使用相机扫描。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "重选图片", style: .default) { [weak self] _ in
            self?.presentPhotoPicker()
        })
        alert.addAction(UIAlertAction(title: "好", style: .cancel) { [weak self] _ in
            self?.resumeCaptureSessionIfNeeded()
        })
        present(alert, animated: true)
    }

    private func showMultipleQRCodesSheet(_ codes: [String]) {
        let alert = UIAlertController(
            title: "识别到多个二维码",
            message: "请选择要打开的内容",
            preferredStyle: .actionSheet
        )
        for code in codes {
            alert.addAction(UIAlertAction(title: code, style: .default) { [weak self] _ in
                self?.emitScannedResult(code)
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.resumeCaptureSessionIfNeeded()
        })
        if let popover = alert.popoverPresentationController {
            popover.sourceView = albumButton
            popover.sourceRect = albumButton.bounds
        }
        present(alert, animated: true)
    }

    private func presentPhotoPicker() {
        guard !didEmitResult else { return }
        pauseCaptureSession()
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func emitScannedResult(_ raw: String) {
        guard !didEmitResult else { return }
        didEmitResult = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pauseCaptureSession()
        let callback = onScanned
        dismiss(animated: true) {
            callback?(raw)
        }
    }

    @objc private func handleClose() {
        dismiss(animated: true)
    }

    @objc private func handleToggleTorch() {
        setTorchEnabled(!isTorchOn)
    }

    @objc private func handlePickFromAlbum() {
        presentPhotoPicker()
    }

    private func setTorchEnabled(_ enabled: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            if enabled {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                isTorchOn = true
            } else {
                device.torchMode = .off
                isTorchOn = false
            }
            device.unlockForConfiguration()
        } catch {
            return
        }
        let icon = isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill"
        torchButton.setImage(
            UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)),
            for: .normal
        )
        torchButton.tintColor = isTorchOn ? .systemYellow : .white
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self else { return }
            guard let provider = results.first?.itemProvider else {
                self.resumeCaptureSessionIfNeeded()
                return
            }

            let handleImage: (UIImage?) -> Void = { [weak self] image in
                guard let self = self else { return }
                guard let image = image else {
                    DispatchQueue.main.async {
                        self.showNoQRCodeAlert()
                    }
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let codes = Self.decodeQRCodes(from: image)
                    DispatchQueue.main.async {
                        guard !self.didEmitResult else { return }
                        if codes.isEmpty {
                            self.showNoQRCodeAlert()
                        } else if codes.count == 1 {
                            self.emitScannedResult(codes[0])
                        } else {
                            self.showMultipleQRCodesSheet(codes)
                        }
                    }
                }
            }

            if provider.canLoadObject(ofClass: UIImage.self) {
                provider.loadObject(ofClass: UIImage.self) { object, _ in
                    handleImage(object as? UIImage)
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    handleImage(data.flatMap(UIImage.init(data:)))
                }
            } else {
                self.showNoQRCodeAlert()
            }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didEmitResult else { return }
        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let raw = obj.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return
        }
        emitScannedResult(raw)
    }
}
