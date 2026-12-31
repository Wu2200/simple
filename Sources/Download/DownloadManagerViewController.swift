import UIKit

final class DownloadManagerViewController: UITableViewController, UIDocumentInteractionControllerDelegate {
    struct DownloadedItem {
        let name: String
        let url: URL
        let sizeString: String
        let dateString: String
        let date: Date
        let isDirectory: Bool
        let offlineHLSRecord: OfflineHLSAssetRecord?
    }

    private var currentDirectory: URL
    private var files: [DownloadedItem] = []
    private var docController: UIDocumentInteractionController?
    private weak var currentToastView: UIView?

    init(directoryURL: URL? = nil) {
        self.currentDirectory = directoryURL ?? DownloadCoordinator.getDownloadsDirectory()
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        self.currentDirectory = DownloadCoordinator.getDownloadsDirectory()
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        title = isRoot ? "下载管理" : currentDirectory.lastPathComponent

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "DownloadFileCell")
        tableView.register(DownloadProgressCell.self, forCellReuseIdentifier: "DownloadProgressCell")

        if isRoot {
            navigationItem.leftBarButtonItem = UIBarButtonItem(title: "完成", style: .done, target: self, action: #selector(handleClose))
            navigationItem.rightBarButtonItem = UIBarButtonItem(title: "清空", style: .plain, target: self, action: #selector(handleClearAll))
        }

        NotificationCenter.default.addObserver(self, selector: #selector(handleProgressChanged(_:)), name: NSNotification.Name("DownloadProgressNotification"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTasksChanged), name: NSNotification.Name("DownloadStartedNotification"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTasksChanged), name: NSNotification.Name("DownloadFinishedNotification"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTasksChanged), name: NSNotification.Name("DownloadFailedNotification"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTasksChanged), name: NSNotification.Name("ActiveDownloadTasksChangedNotification"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTasksChanged), name: HLSDownloadManager.offlineAssetsChangedNotification, object: nil)

        loadDownloadedFiles()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleClose() {
        dismiss(animated: true)
    }

    @objc private func handleProgressChanged(_ notification: Notification) {
        guard let taskID = notification.userInfo?["taskId"] as? String else {
            return
        }
        guard let task = DownloadCoordinator.shared.activeTasks[taskID] else {
            loadDownloadedFiles()
            return
        }

        var foundCell = false
        for cell in tableView.visibleCells {
            if let progressCell = cell as? DownloadProgressCell, progressCell.taskID == taskID {
                progressCell.configure(with: task)
                foundCell = true
            }
        }

        if !foundCell {
            loadDownloadedFiles()
        }
    }

    @objc private func handleTasksChanged() {
        loadDownloadedFiles()
    }

    private func getActiveTasks() -> [ActiveDownloadItem] {
        Array(DownloadCoordinator.shared.activeTasks.values).sorted { $0.id > $1.id }
    }

    private func loadDownloadedFiles() {
        let fm = FileManager.default
        var list: [DownloadedItem] = []
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"

        if let urls = try? fm.contentsOfDirectory(at: currentDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey], options: .skipsHiddenFiles) {
            for url in urls {
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let isDir = vals?.isDirectory == true
                let date = vals?.contentModificationDate ?? Date()
                let dateStr = df.string(from: date)

                var sizeStr = ""
                if isDir {
                    let subCount = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles).count) ?? 0
                    sizeStr = "\(subCount) 项"
                } else {
                    let size = vals?.fileSize ?? 0
                    sizeStr = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
                }

                list.append(DownloadedItem(
                    name: url.lastPathComponent,
                    url: url,
                    sizeString: sizeStr,
                    dateString: dateStr,
                    date: date,
                    isDirectory: isDir,
                    offlineHLSRecord: nil
                ))
            }
        }

        if currentDirectory == DownloadCoordinator.getDownloadsDirectory() {
            for record in DownloadCoordinator.shared.offlineHLSAssets {
                guard let resolvedURL = DownloadCoordinator.shared.resolveOfflineHLSAssetURL(record) else { continue }
                let sizeStr = record.sizeBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: record.sizeBytes, countStyle: .file)
                    : ""
                let label = record.isAudioOnly ? "HLS 离线音频" : "HLS 离线视频"
                list.append(DownloadedItem(
                    name: record.title,
                    url: resolvedURL,
                    sizeString: sizeStr.isEmpty ? label : "\(label) • \(sizeStr)",
                    dateString: df.string(from: record.createdAt),
                    date: record.createdAt,
                    isDirectory: false,
                    offlineHLSRecord: record
                ))
            }
        }

        list.sort { $0.date > $1.date }
        self.files = list
        tableView.reloadData()
    }

    @objc private func handleClearAll() {
        guard !files.isEmpty else { return }
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let message = isRoot
            ? "确定要删除当前目录下的所有文件、解压文件夹及离线视频吗？"
            : "确定要删除当前目录下的所有文件及解压文件夹吗？"
        let alert = UIAlertController(title: "清空下载文件", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "清空", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            let fm = FileManager.default
            for f in self.files where f.offlineHLSRecord == nil {
                try? fm.removeItem(at: f.url)
            }
            if isRoot {
                DownloadCoordinator.shared.clearAllOfflineHLSAssets()
            }
            self.loadDownloadedFiles()
        })
        present(alert, animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty {
            return 2
        }
        return 1
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty {
            return section == 0 ? "下载任务" : "已下载文件"
        }
        return nil
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty {
            return section == 0 ? active.count : files.count
        }
        return files.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()

        if isRoot && !active.isEmpty && indexPath.section == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "DownloadProgressCell", for: indexPath) as! DownloadProgressCell
            let task = active[indexPath.row]
            cell.configure(with: task)
            cell.onRemove = {
                DownloadCoordinator.shared.removeActiveTask(id: task.id)
            }
            cell.onRetry = {
                DownloadCoordinator.shared.manualRetry(taskId: task.id)
            }
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: "DownloadFileCell", for: indexPath)
        let item = files[indexPath.row]
        let ext = item.url.pathExtension.lowercased()
        let isArchive = (ext == "zip" || ext == "gz")

        var content = cell.defaultContentConfiguration()
        content.text = item.name
        content.secondaryText = "\(item.sizeString) • \(item.dateString)"

        if let hlsRecord = item.offlineHLSRecord {
            content.image = UIImage(systemName: hlsRecord.isAudioOnly ? "headphones" : "film.fill")
            content.imageProperties.tintColor = .systemIndigo
        } else if item.isDirectory {
            content.image = UIImage(systemName: "folder.fill")
            content.imageProperties.tintColor = .systemYellow
        } else if isArchive {
            content.image = UIImage(systemName: "doc.zipper")
            content.imageProperties.tintColor = .systemOrange
        } else {
            content.image = UIImage(systemName: "doc.fill")
            content.imageProperties.tintColor = .systemBlue
        }
        content.imageProperties.maximumSize = CGSize(width: 22, height: 22)

        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty && indexPath.section == 0 {
            return
        }

        guard indexPath.row < files.count else { return }
        let item = files[indexPath.row]

        if item.offlineHLSRecord != nil {
            playDownloadedMedia(item)
            return
        }

        if item.isDirectory {
            let subVC = DownloadManagerViewController(directoryURL: item.url)
            navigationController?.pushViewController(subVC, animated: true)
            return
        }

        let cell = tableView.cellForRow(at: indexPath) ?? tableView
        showFileActionMenu(for: item, sourceView: cell)
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty && indexPath.section == 0 {
            return nil
        }

        guard indexPath.row < files.count else { return nil }
        let file = files[indexPath.row]
        let cell = tableView.cellForRow(at: indexPath) ?? tableView
        let ext = file.url.pathExtension.lowercased()
        let isArchive = (ext == "zip" || ext == "gz")

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var actions: [UIAction] = []

            if let hlsRecord = file.offlineHLSRecord {
                actions.append(UIAction(
                    title: "播放",
                    image: UIImage(systemName: "play.fill")
                ) { _ in
                    self?.playDownloadedMedia(file)
                })
                if hlsRecord.isLocalHLSPackage {
                    let exportTitle = hlsRecord.isAudioOnly ? "导出为 M4A" : "导出为 MP4"
                    actions.append(UIAction(
                        title: exportTitle,
                        image: UIImage(systemName: "square.and.arrow.up")
                    ) { _ in
                        self?.exportOfflineHLS(record: hlsRecord, sourceView: cell)
                    })
                }
                actions.append(UIAction(
                    title: "删除",
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in
                    self?.deleteFile(file)
                })
                return UIMenu(title: file.name, children: actions)
            }

            if !file.isDirectory && CustomPlayerMediaItem.isPlayableLocalMedia(url: file.url) {
                actions.append(UIAction(
                    title: "使用内置播放器播放",
                    image: UIImage(systemName: "play.circle")
                ) { _ in
                    self?.playDownloadedMedia(file)
                })
            }

            if isArchive {
                let unzipAction = UIAction(
                    title: "解压",
                    image: UIImage(systemName: "doc.zipper")
                ) { _ in
                    self?.unzipArchiveFile(file)
                }
                actions.append(unzipAction)
            }

            let shareAction = UIAction(
                title: "分享",
                image: UIImage(systemName: "square.and.arrow.up")
            ) { _ in
                self?.shareFile(file, sourceView: cell)
            }
            actions.append(shareAction)

            if !file.isDirectory {
                let previewAction = UIAction(
                    title: "文件预览",
                    image: UIImage(systemName: "eye")
                ) { _ in
                    self?.previewFile(file)
                }
                actions.append(previewAction)
            }

            let deleteAction = UIAction(
                title: "删除",
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { _ in
                self?.deleteFile(file)
            }
            actions.append(deleteAction)

            return UIMenu(title: file.name, children: actions)
        }
    }

    private func showFileActionMenu(for file: DownloadedItem, sourceView: UIView) {
        let sheet = UIAlertController(title: file.name, message: nil, preferredStyle: .actionSheet)
        let ext = file.url.pathExtension.lowercased()
        let isArchive = (ext == "zip" || ext == "gz")

        if !file.isDirectory && CustomPlayerMediaItem.isPlayableLocalMedia(url: file.url) {
            sheet.addAction(UIAlertAction(title: "使用内置播放器播放", style: .default) { [weak self] _ in
                self?.playDownloadedMedia(file)
            })
        }

        if isArchive {
            sheet.addAction(UIAlertAction(title: "解压", style: .default) { [weak self] _ in
                self?.unzipArchiveFile(file)
            })
        }

        sheet.addAction(UIAlertAction(title: "分享", style: .default) { [weak self] _ in
            self?.shareFile(file, sourceView: sourceView)
        })

        if !file.isDirectory {
            sheet.addAction(UIAlertAction(title: "文件预览", style: .default) { [weak self] _ in
                self?.previewFile(file)
            })
        }

        sheet.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            self?.deleteFile(file)
        })

        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
            popover.permittedArrowDirections = [.up, .down]
        }

        present(sheet, animated: true)
    }

    private func showToastNotice(_ text: String) {
        currentToastView?.layer.removeAllAnimations()
        currentToastView?.removeFromSuperview()

        guard let hostView = navigationController?.view ?? view else { return }

        let toast = UIView()
        toast.translatesAutoresizingMaskIntoConstraints = false
        toast.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.22, alpha: 1.0) : UIColor.white
        }
        toast.layer.cornerRadius = 16
        toast.layer.cornerCurve = .continuous
        toast.layer.borderWidth = 0.5
        toast.layer.borderColor = UIColor { trait in
            trait.userInterfaceStyle == .dark ? UIColor(white: 0.32, alpha: 1.0) : UIColor(white: 0.88, alpha: 1.0)
        }.cgColor
        toast.layer.shadowColor = UIColor.black.cgColor
        toast.layer.shadowOpacity = 0.08
        toast.layer.shadowOffset = CGSize(width: 0, height: 3)
        toast.layer.shadowRadius = 8

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = text
        label.font = .systemFont(ofSize: 13.5, weight: .medium)
        label.textColor = .label
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.numberOfLines = 1
        toast.addSubview(label)

        hostView.addSubview(toast)
        currentToastView = toast

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: toast.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: toast.bottomAnchor, constant: -9),
            label.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 18),
            label.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -18),

            toast.centerXAnchor.constraint(equalTo: hostView.centerXAnchor),
            toast.leadingAnchor.constraint(greaterThanOrEqualTo: hostView.leadingAnchor, constant: 24),
            toast.trailingAnchor.constraint(lessThanOrEqualTo: hostView.trailingAnchor, constant: -24),
            toast.bottomAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.bottomAnchor, constant: -32)
        ])

        toast.alpha = 0
        toast.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)

        UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut, animations: {
            toast.alpha = 1
            toast.transform = .identity
        })

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak toast] in
            guard let toast = toast else { return }
            UIView.animate(withDuration: 0.2, animations: {
                toast.alpha = 0
                toast.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            }) { _ in
                toast.removeFromSuperview()
            }
        }
    }

    private func unzipArchiveFile(_ file: DownloadedItem) {
        let rawBase = (file.name as NSString).deletingPathExtension
        var destDir = currentDirectory.appendingPathComponent(rawBase, isDirectory: true)
        let fm = FileManager.default
        var counter = 1
        while fm.fileExists(atPath: destDir.path) {
            destDir = currentDirectory.appendingPathComponent("\(rawBase)_\(counter)", isDirectory: true)
            counter += 1
        }
        do {
            try ZipExtractor.unzip(archiveURL: file.url, destinationURL: destDir)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destDir.path)
            loadDownloadedFiles()
            showToastNotice("已解压至: \(destDir.lastPathComponent)")
        } catch {
            let alert = UIAlertController(title: "解压失败", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            present(alert, animated: true)
        }
    }

    private func shareFile(_ file: DownloadedItem, sourceView: UIView) {
        docController = UIDocumentInteractionController(url: file.url)
        docController?.delegate = self
        docController?.name = file.name

        let presented = docController?.presentOptionsMenu(from: sourceView.bounds, in: sourceView, animated: true) ?? false
        if !presented {
            let openInPresented = docController?.presentOpenInMenu(from: sourceView.bounds, in: sourceView, animated: true) ?? false
            if !openInPresented {
                let activity = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
                if let popover = activity.popoverPresentationController {
                    popover.sourceView = sourceView
                    popover.sourceRect = sourceView.bounds
                }
                present(activity, animated: true)
            }
        }
    }

    private func previewFile(_ file: DownloadedItem) {
        docController = UIDocumentInteractionController(url: file.url)
        docController?.delegate = self
        if !docController!.presentPreview(animated: true) {
            shareFile(file, sourceView: view)
        }
    }

    private func playDownloadedMedia(_ file: DownloadedItem) {
        let mediaItem: CustomPlayerMediaItem
        if let record = file.offlineHLSRecord {
            guard let resolvedURL = DownloadCoordinator.shared.resolveOfflineHLSAssetURL(record) else {
                showToastNotice("未找到离线缓存文件")
                loadDownloadedFiles()
                return
            }
            mediaItem = record.makeMediaItem(resolvedURL: resolvedURL)
        } else {
            let ext = file.url.pathExtension.lowercased()
            let isAudio = CustomPlayerMediaItem.audioExtensions.contains(ext)
            mediaItem = CustomPlayerMediaItem(
                url: file.url,
                title: file.url.deletingPathExtension().lastPathComponent,
                pageURL: nil,
                referer: nil,
                origin: nil,
                posterURL: nil,
                initialTime: 0,
                duration: 0,
                width: 0,
                height: 0,
                sourceIndex: 0,
                isLive: false,
                userAgent: nil,
                customHeaders: [:],
                mediaKind: isAudio ? .audio : .video,
                artist: nil,
                album: nil,
                pageTheme: .light
            )
        }

        let presenter = navigationController?.presentingViewController ?? presentingViewController
        if let browserVC = presenter as? BrowserViewController {
            dismiss(animated: true) {
                browserVC.presentDownloadedMedia(item: mediaItem)
            }
            return
        }

        if mediaItem.isAudioOnly {
            AudioPlaybackManager.shared.play(item: mediaItem, candidates: [mediaItem], ownerTabID: UUID())
            let audioVC = CustomAudioPlayerViewController()
            present(audioVC, animated: true)
        } else {
            let playerVC = CustomVideoPlayerViewController(item: mediaItem, candidates: [mediaItem], ownerTabID: UUID())
            playerVC.modalPresentationStyle = .fullScreen
            present(playerVC, animated: true)
        }
    }

    private func exportOfflineHLS(record: OfflineHLSAssetRecord, sourceView: UIView) {
        guard let dir = DownloadCoordinator.shared.resolveOfflineHLSStorageURL(record) else {
            showToastNotice("未找到离线分片目录")
            return
        }
        let targetFormat = record.isAudioOnly ? "M4A" : "MP4"
        let progressAlert = UIAlertController(
            title: "正在导出 \(targetFormat)",
            message: "无损封装中 0%…",
            preferredStyle: .alert
        )
        present(progressAlert, animated: true)

        HLSMediaExporter.exportOfflineHLS(
            record: record,
            directory: dir,
            onProgress: { [weak progressAlert] progress in
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                progressAlert?.message = "无损封装中 \(pct)%…"
            },
            completion: { [weak self, weak progressAlert] result in
                guard let self = self else { return }
                let handleResult = {
                    switch result {
                    case .success(let exportResult):
                        self.loadDownloadedFiles()
                        let fileItem = DownloadedItem(
                            name: exportResult.fileURL.lastPathComponent,
                            url: exportResult.fileURL,
                            sizeString: "",
                            dateString: "",
                            date: Date(),
                            isDirectory: false,
                            offlineHLSRecord: nil
                        )
                        let upperFmt = exportResult.formatExtension.uppercased()
                        let msg = exportResult.note ?? "已保存为 \(exportResult.fileURL.lastPathComponent)"
                        let doneAlert = UIAlertController(title: "导出完成（\(upperFmt)）", message: msg, preferredStyle: .alert)
                        doneAlert.addAction(UIAlertAction(title: "分享 / 保存", style: .default) { [weak self] _ in
                            self?.shareFile(fileItem, sourceView: sourceView)
                        })
                        if exportResult.formatExtension.lowercased() == "mp4",
                           UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(exportResult.fileURL.path) {
                            doneAlert.addAction(UIAlertAction(title: "保存到相册", style: .default) { [weak self] _ in
                                guard let self = self else { return }
                                UISaveVideoAtPathToSavedPhotosAlbum(
                                    exportResult.fileURL.path,
                                    self,
                                    #selector(self.handleVideoSaved(_:didFinishSavingWithError:contextInfo:)),
                                    nil
                                )
                            })
                        }
                        doneAlert.addAction(UIAlertAction(title: "完成", style: .cancel))
                        self.present(doneAlert, animated: true)
                    case .failure(let error):
                        let errAlert = UIAlertController(title: "导出失败", message: error.localizedDescription, preferredStyle: .alert)
                        errAlert.addAction(UIAlertAction(title: "好", style: .default))
                        self.present(errAlert, animated: true)
                    }
                }
                if let alert = progressAlert, alert.presentingViewController != nil {
                    alert.dismiss(animated: true, completion: handleResult)
                } else {
                    handleResult()
                }
            }
        )
    }

    @objc private func handleVideoSaved(_ videoPath: String, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer?) {
        DispatchQueue.main.async { [weak self] in
            if let error = error {
                self?.showToastNotice("保存相册失败：\(error.localizedDescription)")
            } else {
                self?.showToastNotice("已保存到相册")
            }
        }
    }

    private func deleteFile(_ file: DownloadedItem) {
        if let record = file.offlineHLSRecord {
            DownloadCoordinator.shared.deleteOfflineHLSAsset(id: record.id)
        } else {
            try? FileManager.default.removeItem(at: file.url)
        }
        loadDownloadedFiles()
    }

    func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
        self
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let isRoot = (currentDirectory == DownloadCoordinator.getDownloadsDirectory())
        let active = getActiveTasks()
        if isRoot && !active.isEmpty && indexPath.section == 0 {
            let task = active[indexPath.row]
            let deleteAction = UIContextualAction(style: .destructive, title: "移除") { _, _, completion in
                DownloadCoordinator.shared.removeActiveTask(id: task.id)
                completion(true)
            }
            return UISwipeActionsConfiguration(actions: [deleteAction])
        }

        guard indexPath.row < files.count else { return nil }
        let file = files[indexPath.row]
        let ext = file.url.pathExtension.lowercased()
        let isArchive = (ext == "zip" || ext == "gz")

        var contextualActions: [UIContextualAction] = []

        let deleteAction = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, completion in
            self?.deleteFile(file)
            completion(true)
        }
        contextualActions.append(deleteAction)

        if let hlsRecord = file.offlineHLSRecord {
            let playAction = UIContextualAction(style: .normal, title: "播放") { [weak self] _, _, completion in
                self?.playDownloadedMedia(file)
                completion(true)
            }
            playAction.backgroundColor = .systemIndigo
            contextualActions.append(playAction)

            if hlsRecord.isLocalHLSPackage {
                let exportAction = UIContextualAction(style: .normal, title: "导出") { [weak self] _, _, completion in
                    let cell = self?.tableView.cellForRow(at: indexPath) ?? self?.view ?? UIView()
                    self?.exportOfflineHLS(record: hlsRecord, sourceView: cell)
                    completion(true)
                }
                exportAction.backgroundColor = .systemBlue
                contextualActions.append(exportAction)
            }
            return UISwipeActionsConfiguration(actions: contextualActions)
        }

        let shareAction = UIContextualAction(style: .normal, title: "分享") { [weak self] _, _, completion in
            let cell = self?.tableView.cellForRow(at: indexPath) ?? self?.view ?? UIView()
            self?.shareFile(file, sourceView: cell)
            completion(true)
        }
        shareAction.backgroundColor = .systemBlue
        contextualActions.append(shareAction)

        if isArchive {
            let unzipAction = UIContextualAction(style: .normal, title: "解压") { [weak self] _, _, completion in
                self?.unzipArchiveFile(file)
                completion(true)
            }
            unzipAction.backgroundColor = .systemOrange
            contextualActions.append(unzipAction)
        }

        return UISwipeActionsConfiguration(actions: contextualActions)
    }
}
