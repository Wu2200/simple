import UIKit

extension BrowserViewController {
    func configureInstallerObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInstallUserScriptNotification(_:)),
            name: NSNotification.Name("InstallUserScriptNotification"),
            object: nil
        )
    }

    func configureDownloadObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptDownloadNotification(_:)),
            name: NSNotification.Name("PromptDownloadNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePromptBlobExportNotification(_:)),
            name: NSNotification.Name("PromptBlobExportNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadStartedNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadFinishedNotification"),
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDownloadNotification(_:)),
            name: NSNotification.Name("DownloadFailedNotification"),
            object: nil
        )
    }

    func showDownloadManager() {
        if addressField.isFirstResponder || expandedAddressTextView.isFirstResponder {
            dismissKeyboard()
        }
        if let nav = presentedViewController as? UINavigationController,
           nav.topViewController is DownloadManagerViewController {
            return
        }
        let vc = DownloadManagerViewController()
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
    }

    private func showDownloadToast(_ text: String) {
        showToastNotice(text, actionTitle: "查看", duration: 3.6) { [weak self] in
            self?.showDownloadManager()
        }
    }

    @objc func handlePromptDownloadNotification(_ notification: Notification) {
        let url = notification.object as? URL
        let rawFilename = (notification.userInfo?["filename"] as? String) ?? url?.lastPathComponent ?? "文件"
        let request = DownloadPromptRequest(
            url: url,
            filename: rawFilename.isEmpty ? "文件" : rawFilename,
            onConfirm: notification.userInfo?["onConfirm"] as? ((Bool) -> Void)
        )

        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                request.onConfirm?(false)
                return
            }
            self.queuedDownloadPrompts.append(request)
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    func presentNextDownloadPromptIfNeeded() {
        guard activeDownloadPromptRequest == nil, !queuedDownloadPrompts.isEmpty else { return }
        guard view.window != nil else { return }
        guard !isBeingPresented,
              !isBeingDismissed,
              transitionCoordinator == nil,
              presentedViewController == nil,
              activeDownloadPromptAlert == nil else {
            scheduleDownloadPromptRetry()
            return
        }

        let request = queuedDownloadPrompts.removeFirst()
        activeDownloadPromptRequest = request
        let alert = UIAlertController(
            title: "下载文件",
            message: "\(request.filename)\n\n来源: \(request.url?.host ?? request.url?.absoluteString ?? "未知来源")",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "下载文件", style: .default) { [weak self] _ in
            self?.finishDownloadPrompt(shouldDownload: true)
        })
        alert.addAction(UIAlertAction(title: "复制下载链接", style: .default) { [weak self] _ in
            if let url = request.url {
                UIPasteboard.general.string = url.absoluteString
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            self?.finishDownloadPrompt(shouldDownload: false)
            if request.url != nil {
                self?.showToastNotice("复制成功")
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            self?.finishDownloadPrompt(shouldDownload: false)
        })

        activeDownloadPromptAlert = alert
        present(alert, animated: true)
    }

    private func scheduleDownloadPromptRetry() {
        guard !downloadPromptRetryScheduled else { return }
        downloadPromptRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.downloadPromptRetryScheduled = false
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    private func finishDownloadPrompt(shouldDownload: Bool) {
        guard let request = activeDownloadPromptRequest else { return }
        activeDownloadPromptRequest = nil

        if let onConfirm = request.onConfirm {
            onConfirm(shouldDownload)
        } else if shouldDownload, let url = request.url {
            DownloadCoordinator.shared.startDownload(url: url, filename: request.filename)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            self.activeDownloadPromptAlert = nil
            self.presentNextDownloadPromptIfNeeded()
        }
    }

    @objc func handlePromptBlobExportNotification(_ notification: Notification) {
        guard let fileURL = notification.object as? URL else { return }
        let filename = (notification.userInfo?["filename"] as? String) ?? fileURL.lastPathComponent
        let fileSize = (notification.userInfo?["fileSize"] as? Int) ?? 0
        let sizeString = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)

        let alert = UIAlertController(
            title: "网页文件已准备就绪",
            message: "\(filename) (\(sizeString))\n\n该文件已在网页中生成完毕，您可以直接导出或保存至下载管理。",
            preferredStyle: .alert
        )

        alert.addAction(UIAlertAction(title: "分享", style: .default) { [weak self] _ in
            guard let self = self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self else { return }
                var topController: UIViewController = self
                while let presented = topController.presentedViewController, !presented.isBeingDismissed {
                    topController = presented
                }
                let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
                if let popover = activity.popoverPresentationController {
                    popover.sourceView = topController.view
                    popover.sourceRect = CGRect(x: topController.view.bounds.midX, y: topController.view.bounds.midY, width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
                topController.present(activity, animated: true)
            }
        })

        alert.addAction(UIAlertAction(title: "存入下载管理", style: .default) { [weak self] _ in
            self?.showDownloadToast("已存入下载管理: \(filename)")
        })

        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            try? FileManager.default.removeItem(at: fileURL)
        })

        safePresentAlert(alert)
    }

    @objc func handleDownloadNotification(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if notification.name == NSNotification.Name("DownloadStartedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showDownloadToast("已开始下载: \(filename)")
            } else if notification.name == NSNotification.Name("DownloadFinishedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showDownloadToast("下载完成: \(filename)")
            } else if notification.name == NSNotification.Name("DownloadFailedNotification") {
                let filename = (notification.object as? String) ?? "文件"
                self.showDownloadToast("下载失败: \(filename)")
            }
        }
    }

    @objc func handleInstallUserScriptNotification(_ notification: Notification) {
        guard let scriptURL = notification.object as? URL else { return }

        let task = URLSession.shared.dataTask(with: scriptURL) { [weak self] data, response, error in
            guard let data = data, let code = String(data: data, encoding: .utf8), !code.isEmpty else {
                DispatchQueue.main.async {
                    self?.showToastNotice("下载或解析油猴脚本失败")
                }
                return
            }
            let metadata = UserScriptStore.shared.parseMetadata(from: code)

            DispatchQueue.main.async {
                guard let self = self else { return }
                var scripts = UserScriptStore.shared.loadScripts()
                let existingIndex = UserScriptStore.shared.findExistingScriptIndex(in: scripts, matching: metadata, sourceURL: scriptURL)

                let isUpdate = (existingIndex != nil)
                let alertTitle = isUpdate ? "更新油猴脚本" : "安装油猴脚本"
                let actionTitle = isUpdate ? "覆盖更新" : "安装"

                var messageParts: [String] = []
                messageParts.append("脚本名称: \(metadata.name)")
                if let newVer = metadata.version, !newVer.isEmpty {
                    if let idx = existingIndex, let oldVer = scripts[idx].version, !oldVer.isEmpty {
                        if oldVer == newVer {
                            messageParts.append("版本: \(newVer)")
                        } else {
                            messageParts.append("版本: \(oldVer) ➔ \(newVer)")
                        }
                    } else {
                        messageParts.append("版本: \(newVer)")
                    }
                }
                messageParts.append("匹配规则: \(metadata.match)")
                messageParts.append("运行时机: \(metadata.runAt)")

                if isUpdate {
                    messageParts.append("\n检测到已安装此脚本，是否覆盖更新？")
                } else {
                    messageParts.append("\n是否确定安装此油猴脚本？")
                }

                let alert = UIAlertController(
                    title: alertTitle,
                    message: messageParts.joined(separator: "\n"),
                    preferredStyle: .alert
                )

                alert.addAction(UIAlertAction(title: actionTitle, style: .default) { [weak self] _ in
                    guard let self = self else { return }
                    if let idx = existingIndex, scripts.indices.contains(idx) {
                        var existing = scripts[idx]
                        if existing.excludedHosts == nil {
                            existing.excludedHosts = UserScriptStore.shared.legacyMenuExcludedHosts(for: existing)
                        }
                        existing.name = metadata.name
                        existing.matchPattern = metadata.match
                        existing.code = code
                        existing.runAt = metadata.runAt
                        existing.version = metadata.version ?? existing.version
                        existing.namespace = metadata.namespace ?? existing.namespace
                        existing.updateURL = metadata.updateURL ?? scriptURL.absoluteString
                        existing.downloadURL = metadata.downloadURL ?? scriptURL.absoluteString
                        scripts[idx] = existing
                        UserScriptStore.shared.saveScripts(scripts)
                        self.activeTab.reloadUserScripts()
                        self.showToastNotice("油猴脚本「\(metadata.name)」已更新")
                    } else {
                        let newScript = UserScript(
                            id: UUID().uuidString,
                            name: metadata.name,
                            matchPattern: metadata.match,
                            code: code,
                            isEnabled: true,
                            runAt: metadata.runAt,
                            version: metadata.version,
                            namespace: metadata.namespace,
                            updateURL: metadata.updateURL ?? scriptURL.absoluteString,
                            downloadURL: metadata.downloadURL ?? scriptURL.absoluteString
                        )
                        scripts.append(newScript)
                        UserScriptStore.shared.saveScripts(scripts)
                        self.activeTab.reloadUserScripts()
                        self.showToastNotice("油猴脚本「\(metadata.name)」已安装")
                    }
                })
                alert.addAction(UIAlertAction(title: "取消", style: .cancel))

                self.safePresentAlert(alert)
            }
        }
        task.resume()
    }
}
