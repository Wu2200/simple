import UIKit
import WebKit

private var downloadTaskIDKey: UInt8 = 0
private var downloadPreferredFilenameKey: UInt8 = 0

extension WKDownload {
    var associatedTaskID: String? {
        get {
            objc_getAssociatedObject(self, &downloadTaskIDKey) as? String
        }
        set {
            objc_setAssociatedObject(self, &downloadTaskIDKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    var preferredFilename: String? {
        get {
            objc_getAssociatedObject(self, &downloadPreferredFilenameKey) as? String
        }
        set {
            objc_setAssociatedObject(self, &downloadPreferredFilenameKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
}

final class DownloadCoordinator: NSObject, WKDownloadDelegate {
    static let shared = DownloadCoordinator()

    private var activeStreamTasks: [String: StreamDownloadTask] = [:]
    private var pendingWKDownloads: [ObjectIdentifier: WKDownload] = [:]
    private var wkDownloads: [ObjectIdentifier: String] = [:]
    private var wkDownloadInstances: [String: WKDownload] = [:]
    private var progressObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var cancelledTaskIDs: Set<String> = []
    private var finishedTaskIDs: Set<String> = []
    private var persistedTasks: [String: PersistedDownloadTask] = [:]
    private var lastPersistTime: [String: TimeInterval] = [:]

    private(set) var activeTasks: [String: ActiveDownloadItem] = [:]

    private override init() {
        super.init()
        bindHLSDownloadManager()
        loadPersistedTasks()
        HLSDownloadManager.shared.restoreInFlightTasksIfNeeded()
    }

    private func bindHLSDownloadManager() {
        let hls = HLSDownloadManager.shared
        for item in hls.persistedActiveItems() {
            activeTasks[item.id] = item
        }
        hls.onTaskUpdated = { [weak self] item in
            guard let self = self,
                  !self.finishedTaskIDs.contains(item.id),
                  !self.cancelledTaskIDs.contains(item.id) else {
                return
            }
            self.activeTasks[item.id] = item
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadProgressNotification"),
                object: item.filename,
                userInfo: [
                    "taskId": item.id,
                    "progress": item.progress,
                    "written": item.writtenBytes,
                    "total": item.totalBytes,
                    "statusText": item.statusText as Any
                ]
            )
        }
        hls.onTaskStarted = { [weak self] taskID, title in
            guard let self = self else { return }
            self.finishedTaskIDs.remove(taskID)
            self.cancelledTaskIDs.remove(taskID)
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadStartedNotification"),
                object: title,
                userInfo: ["taskId": taskID]
            )
        }
        hls.onTaskFinished = { [weak self] taskID, title in
            guard let self = self else { return }
            self.finishedTaskIDs.insert(taskID)
            self.activeTasks.removeValue(forKey: taskID)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("DownloadFinishedNotification"),
                    object: title,
                    userInfo: ["taskId": taskID]
                )
            }
        }
        hls.onTaskFailed = { [weak self] taskID, title, error in
            guard let self = self, !self.finishedTaskIDs.contains(taskID) else { return }
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadFailedNotification"),
                object: title,
                userInfo: ["taskId": taskID, "error": error.localizedDescription]
            )
        }
        hls.onTaskRemoved = { [weak self] taskID in
            guard let self = self else { return }
            self.cancelledTaskIDs.insert(taskID)
            self.activeTasks.removeValue(forKey: taskID)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: NSNotification.Name("ActiveDownloadTasksChangedNotification"), object: nil)
            }
        }
    }

    var offlineHLSAssets: [OfflineHLSAssetRecord] {
        HLSDownloadManager.shared.offlineAssets
    }

    func resolveOfflineHLSAssetURL(_ record: OfflineHLSAssetRecord) -> URL? {
        HLSDownloadManager.shared.resolveAssetURL(for: record)
    }

    func resolveOfflineHLSStorageURL(_ record: OfflineHLSAssetRecord) -> URL? {
        HLSDownloadManager.shared.resolveStorageURL(for: record)
    }

    func deleteOfflineHLSAsset(id: String) {
        HLSDownloadManager.shared.deleteOfflineAsset(id: id)
    }

    func clearAllOfflineHLSAssets() {
        HLSDownloadManager.shared.clearAllOfflineAssets()
    }

    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == HLSDownloadManager.backgroundSessionIdentifier {
            HLSDownloadManager.shared.handleBackgroundEvents(completionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }

    func startHLSDownload(
        url: URL,
        title: String,
        headers: [String: String],
        isAudioOnly: Bool,
        duration: TimeInterval,
        width: CGFloat,
        height: CGFloat,
        artist: String?,
        album: String?
    ) {
        HLSDownloadManager.shared.startDownload(
            url: url,
            title: title,
            headers: headers,
            isAudioOnly: isAudioOnly,
            duration: duration,
            width: width,
            height: height,
            artist: artist,
            album: album
        )
    }

    static func getDownloadsDirectory() -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let downloads = docs.appendingPathComponent("Downloads", isDirectory: true)
        if !fm.fileExists(atPath: downloads.path) {
            try? fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        }
        return downloads
    }

    static func uniqueDestinationURL(for filename: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let raw = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseFilename = raw.isEmpty ? "download_\(Int(Date().timeIntervalSince1970))" : raw
        var targetURL = directory.appendingPathComponent(baseFilename)
        var counter = 1
        let nameWithoutExt = (baseFilename as NSString).deletingPathExtension
        let ext = (baseFilename as NSString).pathExtension

        while fm.fileExists(atPath: targetURL.path) {
            let newName = ext.isEmpty ? "\(nameWithoutExt)_\(counter)" : "\(nameWithoutExt)_\(counter).\(ext)"
            targetURL = directory.appendingPathComponent(newName)
            counter += 1
        }
        return targetURL
    }

    private func savePersistedTasks() {
        let list = Array(persistedTasks.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: "saved_download_tasks_v2")
    }

    private func updatePersistedProgress(id: String, written: Int64, total: Int64) {
        guard var task = persistedTasks[id] else { return }
        task.writtenBytes = written
        task.totalBytes = total
        task.isFailed = false
        task.errorMessage = nil
        task.statusText = nil
        persistedTasks[id] = task

        let now = Date().timeIntervalSince1970
        if now - (lastPersistTime[id] ?? 0) > 1.5 {
            lastPersistTime[id] = now
            savePersistedTasks()
        }
    }

    private func markPersistedFailed(id: String, error: String) {
        if var task = persistedTasks[id] {
            task.isFailed = true
            task.errorMessage = error
            task.statusText = "下载失败"
            persistedTasks[id] = task
            savePersistedTasks()
        }
    }

    func removePersistedTask(id: String) {
        persistedTasks.removeValue(forKey: id)
        lastPersistTime.removeValue(forKey: id)
        savePersistedTasks()
    }

    private func loadPersistedTasks() {
        guard let data = UserDefaults.standard.data(forKey: "saved_download_tasks_v2"),
              let list = try? JSONDecoder().decode([PersistedDownloadTask].self, from: data) else {
            return
        }
        let destDir = Self.getDownloadsDirectory()
        let fm = FileManager.default

        for item in list {
            guard let url = URL(string: item.urlString) else { continue }
            let tempURL = destDir.appendingPathComponent(".tmp_\(item.id).part")
            var currentWritten = item.writtenBytes
            if fm.fileExists(atPath: tempURL.path) {
                let actualSize = Int64((try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? UInt64) ?? 0)
                if actualSize > 0 {
                    currentWritten = actualSize
                }
            }
            let targetURL = destDir.appendingPathComponent(item.targetFilename)
            persistedTasks[item.id] = PersistedDownloadTask(
                id: item.id,
                filename: item.filename,
                urlString: item.urlString,
                targetFilename: item.targetFilename,
                writtenBytes: currentWritten,
                totalBytes: item.totalBytes,
                isFailed: item.isFailed,
                errorMessage: item.errorMessage,
                statusText: item.statusText
            )

            let progress = item.totalBytes > 0 ? Float(currentWritten) / Float(item.totalBytes) : 0
            activeTasks[item.id] = ActiveDownloadItem(
                id: item.id,
                filename: item.filename,
                progress: progress,
                writtenBytes: currentWritten,
                totalBytes: item.totalBytes,
                isFailed: item.isFailed,
                errorMessage: item.errorMessage,
                statusText: item.statusText ?? (item.isFailed ? "下载失败" : "正在恢复下载"),
                isRetrying: !item.isFailed
            )

            let streamTask = StreamDownloadTask(id: item.id, filename: item.filename, url: url, targetURL: targetURL)
            activeStreamTasks[item.id] = streamTask
            attachCallbacks(to: streamTask)
            if !item.isFailed {
                streamTask.start()
            }
        }
    }

    private func finishTask(id: String, filename: String) {
        finishedTaskIDs.insert(id)
        activeTasks.removeValue(forKey: id)
        activeStreamTasks.removeValue(forKey: id)
        removePersistedTask(id: id)

        if let download = wkDownloadInstances.removeValue(forKey: id) {
            let downloadID = ObjectIdentifier(download)
            progressObservations[downloadID]?.invalidate()
            progressObservations.removeValue(forKey: downloadID)
            wkDownloads.removeValue(forKey: downloadID)
        }

        let tempURL = Self.getDownloadsDirectory().appendingPathComponent(".tmp_\(id).part")
        try? FileManager.default.removeItem(at: tempURL)

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadFinishedNotification"),
                object: filename,
                userInfo: ["taskId": id]
            )
        }
    }

    private func attachCallbacks(to streamTask: StreamDownloadTask) {
        streamTask.onProgress = { [weak self] t in
            guard let self = self,
                  !self.finishedTaskIDs.contains(t.id),
                  !self.cancelledTaskIDs.contains(t.id),
                  self.activeTasks[t.id] != nil else {
                return
            }

            let p = t.totalBytes > 0 ? Float(t.writtenBytes) / Float(t.totalBytes) : 0
            self.activeTasks[t.id] = ActiveDownloadItem(
                id: t.id,
                filename: t.filename,
                progress: p,
                writtenBytes: t.writtenBytes,
                totalBytes: t.totalBytes,
                isFailed: false,
                errorMessage: nil,
                statusText: nil,
                isRetrying: false
            )
            self.updatePersistedProgress(id: t.id, written: t.writtenBytes, total: t.totalBytes)
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadProgressNotification"),
                object: t.filename,
                userInfo: [
                    "taskId": t.id,
                    "progress": p,
                    "written": t.writtenBytes,
                    "total": t.totalBytes
                ]
            )
        }

        streamTask.onFinished = { [weak self] t, finalName in
            self?.finishTask(id: t.id, filename: finalName)
        }

        streamTask.onFailed = { [weak self] t, err in
            guard let self = self, !self.finishedTaskIDs.contains(t.id) else { return }
            self.activeTasks[t.id] = ActiveDownloadItem(
                id: t.id,
                filename: t.filename,
                progress: t.totalBytes > 0 ? Float(t.writtenBytes) / Float(t.totalBytes) : 0,
                writtenBytes: t.writtenBytes,
                totalBytes: t.totalBytes,
                isFailed: true,
                errorMessage: err.localizedDescription,
                statusText: "下载失败",
                isRetrying: false
            )
            self.markPersistedFailed(id: t.id, error: err.localizedDescription)
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadFailedNotification"),
                object: t.filename,
                userInfo: ["taskId": t.id, "error": err.localizedDescription]
            )
        }
    }

    func startDownload(url: URL, filename: String) {
        let destDir = Self.getDownloadsDirectory()
        let rawName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = "download_\(Int(Date().timeIntervalSince1970))"
        let baseFilename = rawName.isEmpty ? fallbackName : rawName

        let targetURL = Self.uniqueDestinationURL(for: baseFilename, in: destDir)
        let uniqueName = targetURL.lastPathComponent

        let taskID = UUID().uuidString
        finishedTaskIDs.remove(taskID)
        cancelledTaskIDs.remove(taskID)

        let streamTask = StreamDownloadTask(id: taskID, filename: uniqueName, url: url, targetURL: targetURL)
        activeStreamTasks[taskID] = streamTask

        activeTasks[taskID] = ActiveDownloadItem(
            id: taskID,
            filename: uniqueName,
            progress: 0.01,
            writtenBytes: 0,
            totalBytes: 0,
            isFailed: false,
            errorMessage: nil,
            statusText: nil,
            isRetrying: false
        )

        persistedTasks[taskID] = PersistedDownloadTask(
            id: taskID,
            filename: uniqueName,
            urlString: url.absoluteString,
            targetFilename: uniqueName,
            writtenBytes: 0,
            totalBytes: 0,
            isFailed: false,
            errorMessage: nil,
            statusText: nil
        )
        savePersistedTasks()

        attachCallbacks(to: streamTask)
        streamTask.start()

        NotificationCenter.default.post(
            name: NSNotification.Name("DownloadStartedNotification"),
            object: uniqueName,
            userInfo: ["taskId": taskID]
        )
    }

    func removeActiveTask(id: String) {
        cancelledTaskIDs.insert(id)

        if HLSDownloadManager.shared.containsTask(id: id) {
            HLSDownloadManager.shared.cancelTask(id: id)
            activeTasks.removeValue(forKey: id)
            return
        }

        if let streamTask = activeStreamTasks.removeValue(forKey: id) {
            streamTask.cancel()
        }

        if let download = wkDownloadInstances.removeValue(forKey: id) {
            download.cancel { _ in }
            let downloadID = ObjectIdentifier(download)
            wkDownloads.removeValue(forKey: downloadID)
            progressObservations[downloadID]?.invalidate()
            progressObservations.removeValue(forKey: downloadID)
        }

        activeTasks.removeValue(forKey: id)
        removePersistedTask(id: id)

        let destDir = Self.getDownloadsDirectory()
        let tempURL = destDir.appendingPathComponent(".tmp_\(id).part")
        try? FileManager.default.removeItem(at: tempURL)

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSNotification.Name("ActiveDownloadTasksChangedNotification"), object: nil)
        }
    }

    func manualRetry(taskId: String) {
        cancelledTaskIDs.remove(taskId)
        finishedTaskIDs.remove(taskId)

        if HLSDownloadManager.shared.containsTask(id: taskId) {
            HLSDownloadManager.shared.retryTask(id: taskId)
            return
        }

        if let streamTask = activeStreamTasks[taskId] {
            activeTasks[taskId] = ActiveDownloadItem(
                id: taskId,
                filename: streamTask.filename,
                progress: streamTask.totalBytes > 0 ? Float(streamTask.writtenBytes) / Float(streamTask.totalBytes) : 0,
                writtenBytes: streamTask.writtenBytes,
                totalBytes: streamTask.totalBytes,
                isFailed: false,
                errorMessage: nil,
                statusText: "正在重新连接",
                isRetrying: true
            )
            if var task = persistedTasks[taskId] {
                task.isFailed = false
                task.errorMessage = nil
                task.statusText = "正在重新连接"
                persistedTasks[taskId] = task
                savePersistedTasks()
            }
            NotificationCenter.default.post(
                name: NSNotification.Name("DownloadProgressNotification"),
                object: streamTask.filename,
                userInfo: [
                    "taskId": taskId,
                    "progress": streamTask.totalBytes > 0 ? Float(streamTask.writtenBytes) / Float(streamTask.totalBytes) : 0,
                    "written": streamTask.writtenBytes,
                    "total": streamTask.totalBytes,
                    "statusText": "正在重新连接"
                ]
            )
            streamTask.retryManually()
        } else if let pTask = persistedTasks[taskId], let url = URL(string: pTask.urlString) {
            let destDir = Self.getDownloadsDirectory()
            let targetURL = destDir.appendingPathComponent(pTask.targetFilename)
            let streamTask = StreamDownloadTask(id: taskId, filename: pTask.filename, url: url, targetURL: targetURL)
            activeStreamTasks[taskId] = streamTask
            attachCallbacks(to: streamTask)
            activeTasks[taskId] = ActiveDownloadItem(
                id: taskId,
                filename: pTask.filename,
                progress: pTask.totalBytes > 0 ? Float(pTask.writtenBytes) / Float(pTask.totalBytes) : 0,
                writtenBytes: pTask.writtenBytes,
                totalBytes: pTask.totalBytes,
                isFailed: false,
                errorMessage: nil,
                statusText: "正在重新连接",
                isRetrying: true
            )
            if var task = persistedTasks[taskId] {
                task.isFailed = false
                task.errorMessage = nil
                task.statusText = "正在重新连接"
                persistedTasks[taskId] = task
                savePersistedTasks()
            }
            streamTask.start()
        }
    }

    func attachDownload(_ download: WKDownload, preferredFilename: String? = nil) {
        let downloadID = ObjectIdentifier(download)
        if let preferredFilename = preferredFilename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferredFilename.isEmpty {
            download.preferredFilename = preferredFilename
        }
        pendingWKDownloads[downloadID] = download
        download.delegate = self
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let preferred = download.preferredFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenRaw = (preferred?.isEmpty == false) ? preferred! : suggestedFilename
        let filename = chosenRaw.isEmpty ? "download_\(Int(Date().timeIntervalSince1970))" : chosenRaw
        let host = response.url?.host ?? response.url?.absoluteString ?? "未知来源"
        let downloadID = ObjectIdentifier(download)

        var isHandled = false
        let safeCompletion: (URL?) -> Void = { [weak self] dest in
            guard !isHandled else { return }
            isHandled = true
            self?.pendingWKDownloads.removeValue(forKey: downloadID)
            completionHandler(dest)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NSNotification.Name("PromptDownloadNotification"),
                object: response.url,
                userInfo: [
                    "filename": filename,
                    "host": host,
                    "onConfirm": { [weak self] (shouldDownload: Bool) in
                        guard let self = self else {
                            safeCompletion(nil)
                            return
                        }
                        if shouldDownload {
                            let destDir = Self.getDownloadsDirectory()
                            let targetURL = Self.uniqueDestinationURL(for: filename, in: destDir)

                            let taskID = UUID().uuidString
                            download.associatedTaskID = taskID
                            self.finishedTaskIDs.remove(taskID)
                            self.cancelledTaskIDs.remove(taskID)

                            self.wkDownloads[downloadID] = taskID
                            self.wkDownloadInstances[taskID] = download

                            self.activeTasks[taskID] = ActiveDownloadItem(
                                id: taskID,
                                filename: targetURL.lastPathComponent,
                                progress: 0.01,
                                writtenBytes: 0,
                                totalBytes: response.expectedContentLength > 0 ? response.expectedContentLength : 0,
                                isFailed: false,
                                errorMessage: nil,
                                statusText: nil,
                                isRetrying: false
                            )

                            let obs = download.progress.observe(\.fractionCompleted) { [weak self] p, _ in
                                guard let self = self else { return }
                                let currentProgress = Float(p.fractionCompleted)
                                let written = p.completedUnitCount
                                let total = p.totalUnitCount
                                DispatchQueue.main.async {
                                    guard !self.finishedTaskIDs.contains(taskID),
                                          !self.cancelledTaskIDs.contains(taskID),
                                          self.activeTasks[taskID] != nil else {
                                        return
                                    }

                                    self.activeTasks[taskID] = ActiveDownloadItem(
                                        id: taskID,
                                        filename: targetURL.lastPathComponent,
                                        progress: currentProgress,
                                        writtenBytes: written,
                                        totalBytes: total,
                                        isFailed: false,
                                        errorMessage: nil,
                                        statusText: nil,
                                        isRetrying: false
                                    )
                                    NotificationCenter.default.post(
                                        name: NSNotification.Name("DownloadProgressNotification"),
                                        object: targetURL.lastPathComponent,
                                        userInfo: [
                                            "taskId": taskID,
                                            "progress": currentProgress,
                                            "written": written,
                                            "total": total
                                        ]
                                    )

                                    if currentProgress >= 1.0 || (total > 0 && written >= total) {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                                            guard let self = self,
                                                  self.activeTasks[taskID] != nil,
                                                  !self.finishedTaskIDs.contains(taskID) else {
                                                return
                                            }
                                            let checkFile = destDir.appendingPathComponent(targetURL.lastPathComponent)
                                            if FileManager.default.fileExists(atPath: checkFile.path) {
                                                self.finishTask(id: taskID, filename: targetURL.lastPathComponent)
                                            }
                                        }
                                    }
                                }
                            }
                            self.progressObservations[downloadID] = obs

                            NotificationCenter.default.post(
                                name: NSNotification.Name("DownloadStartedNotification"),
                                object: targetURL.lastPathComponent,
                                userInfo: ["taskId": taskID]
                            )
                            safeCompletion(targetURL)
                        } else {
                            safeCompletion(nil)
                        }
                    } as (Bool) -> Void
                ]
            )
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let downloadID = ObjectIdentifier(download)
        pendingWKDownloads.removeValue(forKey: downloadID)
        let taskID = download.associatedTaskID ?? wkDownloads[downloadID]
        guard let taskID = taskID else { return }
        let filename = activeTasks[taskID]?.filename ?? "文件"
        finishTask(id: taskID, filename: filename)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let downloadID = ObjectIdentifier(download)
        pendingWKDownloads.removeValue(forKey: downloadID)
        let taskID = download.associatedTaskID ?? wkDownloads.removeValue(forKey: downloadID)
        guard let taskID = taskID else { return }
        progressObservations[downloadID]?.invalidate()
        progressObservations.removeValue(forKey: downloadID)
        wkDownloadInstances.removeValue(forKey: taskID)

        if cancelledTaskIDs.contains(taskID) || finishedTaskIDs.contains(taskID) {
            activeTasks.removeValue(forKey: taskID)
            return
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            activeTasks.removeValue(forKey: taskID)
            return
        }
        if nsError.domain == "WebKitErrorDomain" && (nsError.code == 1 || nsError.code == 102) {
            activeTasks.removeValue(forKey: taskID)
            return
        }

        let fname = activeTasks[taskID]?.filename ?? "文件"
        activeTasks[taskID] = ActiveDownloadItem(
            id: taskID,
            filename: fname,
            progress: activeTasks[taskID]?.progress ?? 0,
            writtenBytes: activeTasks[taskID]?.writtenBytes ?? 0,
            totalBytes: activeTasks[taskID]?.totalBytes ?? 0,
            isFailed: true,
            errorMessage: error.localizedDescription,
            statusText: "下载失败",
            isRetrying: false
        )

        NotificationCenter.default.post(
            name: NSNotification.Name("DownloadFailedNotification"),
            object: fname,
            userInfo: ["taskId": taskID, "error": error.localizedDescription]
        )
    }
}
