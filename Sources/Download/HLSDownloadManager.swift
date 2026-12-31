import AVFoundation
import Foundation

struct OfflineHLSAssetRecord: Codable, Equatable {
    let id: String
    let title: String
    let originalURLString: String
    var bookmarkData: Data
    var relativePath: String?
    var sizeBytes: Int64
    let createdAt: Date
    let isAudioOnly: Bool
    let duration: TimeInterval
    let width: Double
    let height: Double
    let artist: String?
    let album: String?

    func makeMediaItem(resolvedURL: URL) -> CustomPlayerMediaItem {
        CustomPlayerMediaItem(
            url: resolvedURL,
            title: title,
            pageURL: nil,
            referer: nil,
            origin: nil,
            posterURL: nil,
            initialTime: 0,
            duration: duration,
            width: CGFloat(width),
            height: CGFloat(height),
            sourceIndex: 0,
            isLive: false,
            userAgent: nil,
            customHeaders: [:],
            mediaKind: isAudioOnly ? .audio : .video,
            artist: artist,
            album: album,
            pageTheme: .light
        )
    }
}

struct PersistedHLSDownloadTask: Codable {
    let id: String
    let title: String
    let urlString: String
    let headers: [String: String]
    let isAudioOnly: Bool
    let duration: TimeInterval
    let width: Double
    let height: Double
    let artist: String?
    let album: String?
    var progress: Float
    var isFailed: Bool
    var errorMessage: String?
    var statusText: String?
    var bookmarkData: Data?
    var relativePath: String?
}

final class HLSDownloadManager: NSObject, AVAssetDownloadDelegate {
    static let shared = HLSDownloadManager()
    static let backgroundSessionIdentifier = "com.example.SimpleBrowser.hls-download"
    static let offlineAssetsChangedNotification = NSNotification.Name("OfflineHLSAssetsChangedNotification")

    private let persistedTasksKey = "saved_hls_download_tasks_v1"
    private let offlineAssetsKey = "saved_offline_hls_assets_v1"

    private var downloadSession: AVAssetDownloadURLSession?
    private var activeDownloadTasks: [String: AVAssetDownloadTask] = [:]
    private var progressObservations: [String: NSKeyValueObservation] = [:]
    private var downloadLocations: [String: URL] = [:]
    private var cancelledTaskIDs: Set<String> = []
    private var persistedTasks: [String: PersistedHLSDownloadTask] = [:]
    private var backgroundCompletionHandler: (() -> Void)?

    private(set) var offlineAssets: [OfflineHLSAssetRecord] = []

    var onTaskUpdated: ((ActiveDownloadItem) -> Void)?
    var onTaskStarted: ((String, String) -> Void)?
    var onTaskFinished: ((String, String) -> Void)?
    var onTaskFailed: ((String, String, Error) -> Void)?
    var onTaskRemoved: ((String) -> Void)?

    private override init() {
        super.init()
        loadPersistedState()
    }

    private func ensureSession() -> AVAssetDownloadURLSession {
        if let existing = downloadSession {
            return existing
        }
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        let session = AVAssetDownloadURLSession(
            configuration: config,
            assetDownloadDelegate: self,
            delegateQueue: .main
        )
        downloadSession = session
        return session
    }

    func restoreInFlightTasksIfNeeded() {
        guard !persistedTasks.isEmpty else { return }
        let session = ensureSession()
        session.getAllTasks { [weak self] tasks in
            DispatchQueue.main.async {
                guard let self = self else { return }
                var liveIDs: Set<String> = []
                for task in tasks {
                    guard let assetTask = task as? AVAssetDownloadTask,
                          let taskID = assetTask.taskDescription,
                          self.persistedTasks[taskID] != nil else {
                        continue
                    }
                    liveIDs.insert(taskID)
                    self.activeDownloadTasks[taskID] = assetTask
                    self.observeProgress(for: assetTask, taskID: taskID)
                }

                for (id, pTask) in self.persistedTasks where !liveIDs.contains(id) && !pTask.isFailed {
                    var failed = pTask
                    failed.isFailed = true
                    failed.statusText = "下载失败"
                    failed.errorMessage = "任务已中断，请点击重试"
                    self.persistedTasks[id] = failed
                    let item = self.makeActiveItem(from: failed)
                    self.onTaskUpdated?(item)
                }
                self.savePersistedTasks()
            }
        }
    }

    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        backgroundCompletionHandler = completionHandler
        _ = ensureSession()
    }

    func containsTask(id: String) -> Bool {
        persistedTasks[id] != nil || activeDownloadTasks[id] != nil
    }

    func persistedActiveItems() -> [ActiveDownloadItem] {
        persistedTasks.values.map { makeActiveItem(from: $0) }
    }

    @discardableResult
    func startDownload(
        url: URL,
        title: String,
        headers: [String: String],
        isAudioOnly: Bool,
        duration: TimeInterval,
        width: CGFloat,
        height: CGFloat,
        artist: String?,
        album: String?
    ) -> String {
        let taskID = UUID().uuidString
        let cleanTitle = Self.normalizedTitle(title, fallbackURL: url, isAudioOnly: isAudioOnly)
        let record = PersistedHLSDownloadTask(
            id: taskID,
            title: cleanTitle,
            urlString: url.absoluteString,
            headers: headers,
            isAudioOnly: isAudioOnly,
            duration: duration.isFinite ? max(0, duration) : 0,
            width: Double(max(0, width)),
            height: Double(max(0, height)),
            artist: artist,
            album: album,
            progress: 0.01,
            isFailed: false,
            errorMessage: nil,
            statusText: "准备离线缓存...",
            bookmarkData: nil,
            relativePath: nil
        )

        cancelledTaskIDs.remove(taskID)
        persistedTasks[taskID] = record
        savePersistedTasks()

        let activeItem = makeActiveItem(from: record)
        onTaskUpdated?(activeItem)
        onTaskStarted?(taskID, cleanTitle)

        launchTask(for: record)
        return taskID
    }

    func cancelTask(id: String) {
        guard containsTask(id: id) else { return }
        cancelledTaskIDs.insert(id)
        progressObservations[id]?.invalidate()
        progressObservations.removeValue(forKey: id)

        if let task = activeDownloadTasks.removeValue(forKey: id) {
            task.cancel()
        }
        if let loc = downloadLocations.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: loc)
        } else if let rel = persistedTasks[id]?.relativePath,
                  let loc = Self.resolveAssetURL(bookmarkData: persistedTasks[id]?.bookmarkData ?? Data(), relativePath: rel) {
            try? FileManager.default.removeItem(at: loc)
        }

        persistedTasks.removeValue(forKey: id)
        savePersistedTasks()
        onTaskRemoved?(id)
    }

    func retryTask(id: String) {
        guard var record = persistedTasks[id] else { return }
        cancelledTaskIDs.remove(id)
        progressObservations[id]?.invalidate()
        progressObservations.removeValue(forKey: id)
        if let existing = activeDownloadTasks.removeValue(forKey: id) {
            existing.cancel()
        }
        if let loc = downloadLocations.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: loc)
        } else if let rel = record.relativePath,
                  let loc = Self.resolveAssetURL(bookmarkData: record.bookmarkData ?? Data(), relativePath: rel) {
            try? FileManager.default.removeItem(at: loc)
        }

        record.progress = 0.01
        record.isFailed = false
        record.errorMessage = nil
        record.statusText = "正在重新连接..."
        record.bookmarkData = nil
        record.relativePath = nil
        persistedTasks[id] = record
        savePersistedTasks()

        onTaskUpdated?(makeActiveItem(from: record))
        launchTask(for: record)
    }

    func resolveAssetURL(for record: OfflineHLSAssetRecord) -> URL? {
        Self.resolveAssetURL(bookmarkData: record.bookmarkData, relativePath: record.relativePath)
    }

    func deleteOfflineAsset(id: String) {
        guard let index = offlineAssets.firstIndex(where: { $0.id == id }) else { return }
        let record = offlineAssets.remove(at: index)
        if let url = resolveAssetURL(for: record) {
            try? FileManager.default.removeItem(at: url)
        }
        saveOfflineAssets()
        postAssetsChanged()
    }

    func clearAllOfflineAssets() {
        guard !offlineAssets.isEmpty else { return }
        for record in offlineAssets {
            if let url = resolveAssetURL(for: record) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        offlineAssets.removeAll()
        saveOfflineAssets()
        postAssetsChanged()
    }

    private func launchTask(for record: PersistedHLSDownloadTask) {
        guard let url = URL(string: record.urlString) else {
            let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL, userInfo: [NSLocalizedDescriptionKey: "无效的流媒体链接"])
            handleTaskFailure(id: record.id, error: err)
            return
        }

        let asset: AVURLAsset
        if record.headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": record.headers])
        }

        let configuration = AVAssetDownloadConfiguration(asset: asset, title: record.title)
        let session = ensureSession()
        let task = session.makeAssetDownloadTask(downloadConfiguration: configuration)
        task.taskDescription = record.id
        activeDownloadTasks[record.id] = task
        observeProgress(for: task, taskID: record.id)
        task.resume()
    }

    private func observeProgress(for task: AVAssetDownloadTask, taskID: String) {
        progressObservations[taskID]?.invalidate()
        progressObservations[taskID] = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            let clamped = Float(min(max(progress.fractionCompleted, 0), 1))
            DispatchQueue.main.async {
                guard let self = self,
                      !self.cancelledTaskIDs.contains(taskID),
                      var record = self.persistedTasks[taskID] else {
                    return
                }
                record.progress = clamped
                record.isFailed = false
                record.errorMessage = nil
                let pct = Int(clamped * 100)
                record.statusText = pct > 0 ? "离线缓存 • \(pct)%" : "正在连接流媒体..."
                self.persistedTasks[taskID] = record
                self.onTaskUpdated?(self.makeActiveItem(from: record))
            }
        }
    }

    private func makeActiveItem(from record: PersistedHLSDownloadTask) -> ActiveDownloadItem {
        ActiveDownloadItem(
            id: record.id,
            filename: record.title,
            progress: record.progress,
            writtenBytes: 0,
            totalBytes: 0,
            isFailed: record.isFailed,
            errorMessage: record.errorMessage,
            statusText: record.statusText,
            isRetrying: false
        )
    }

    private func handleTaskFailure(id: String, error: Error) {
        progressObservations[id]?.invalidate()
        progressObservations.removeValue(forKey: id)
        activeDownloadTasks.removeValue(forKey: id)
        if let loc = downloadLocations.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: loc)
        }
        guard var record = persistedTasks[id] else { return }
        record.isFailed = true
        record.errorMessage = error.localizedDescription
        record.statusText = "下载失败"
        persistedTasks[id] = record
        savePersistedTasks()
        onTaskUpdated?(makeActiveItem(from: record))
        onTaskFailed?(id, record.title, error)
    }

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: persistedTasksKey),
           let list = try? JSONDecoder().decode([PersistedHLSDownloadTask].self, from: data) {
            for item in list {
                persistedTasks[item.id] = item
            }
        }
        if let data = UserDefaults.standard.data(forKey: offlineAssetsKey),
           let list = try? JSONDecoder().decode([OfflineHLSAssetRecord].self, from: data) {
            offlineAssets = list.filter { resolveAssetURL(for: $0) != nil }
            if offlineAssets.count != list.count {
                saveOfflineAssets()
            }
        }
    }

    private func savePersistedTasks() {
        let list = Array(persistedTasks.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: persistedTasksKey)
    }

    private func saveOfflineAssets() {
        guard let data = try? JSONEncoder().encode(offlineAssets) else { return }
        UserDefaults.standard.set(data, forKey: offlineAssetsKey)
    }

    private func postAssetsChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.offlineAssetsChangedNotification, object: nil)
        }
    }

    // MARK: - AVAssetDownloadDelegate

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        guard let taskID = assetDownloadTask.taskDescription,
              !cancelledTaskIDs.contains(taskID) else {
            return
        }
        downloadLocations[taskID] = location
        if var record = persistedTasks[taskID] {
            record.relativePath = Self.relativePathFromHome(for: location)
            record.bookmarkData = try? location.bookmarkData()
            persistedTasks[taskID] = record
            savePersistedTasks()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let taskID = task.taskDescription else { return }
        progressObservations[taskID]?.invalidate()
        progressObservations.removeValue(forKey: taskID)
        activeDownloadTasks.removeValue(forKey: taskID)

        if cancelledTaskIDs.remove(taskID) != nil {
            if let loc = downloadLocations.removeValue(forKey: taskID) {
                try? FileManager.default.removeItem(at: loc)
            }
            return
        }

        if let error = error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                persistedTasks.removeValue(forKey: taskID)
                savePersistedTasks()
                onTaskRemoved?(taskID)
                return
            }
            handleTaskFailure(id: taskID, error: error)
            return
        }

        guard let record = persistedTasks.removeValue(forKey: taskID) else {
            return
        }
        savePersistedTasks()

        let resolvedURL = downloadLocations.removeValue(forKey: taskID)
            ?? Self.resolveAssetURL(bookmarkData: record.bookmarkData ?? Data(), relativePath: record.relativePath)

        guard let finalURL = resolvedURL, FileManager.default.fileExists(atPath: finalURL.path) else {
            persistedTasks[taskID] = record
            let err = NSError(domain: "HLSDownloadError", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到离线缓存文件"])
            handleTaskFailure(id: taskID, error: err)
            return
        }

        let bookmark = (try? finalURL.bookmarkData()) ?? record.bookmarkData ?? Data()
        let relPath = Self.relativePathFromHome(for: finalURL) ?? record.relativePath
        let size = Self.directorySize(at: finalURL)

        let offlineRecord = OfflineHLSAssetRecord(
            id: record.id,
            title: record.title,
            originalURLString: record.urlString,
            bookmarkData: bookmark,
            relativePath: relPath,
            sizeBytes: size,
            createdAt: Date(),
            isAudioOnly: record.isAudioOnly,
            duration: record.duration,
            width: record.width,
            height: record.height,
            artist: record.artist,
            album: record.album
        )

        offlineAssets.removeAll { $0.id == record.id }
        offlineAssets.insert(offlineRecord, at: 0)
        saveOfflineAssets()
        postAssetsChanged()
        onTaskFinished?(taskID, record.title)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let handler = self.backgroundCompletionHandler
            self.backgroundCompletionHandler = nil
            handler?()
        }
    }

    // MARK: - Helpers

    static func normalizedTitle(_ rawTitle: String, fallbackURL: URL, isAudioOnly: Bool) -> String {
        let trimmed = rawTitle
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let stem = fallbackURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stem.isEmpty {
            return stem
        }
        return isAudioOnly ? "离线音频" : "离线视频"
    }

    static func relativePathFromHome(for url: URL, homeDirectoryPath: String = NSHomeDirectory()) -> String? {
        let filePath = url.standardizedFileURL.path
        let normalizedHome = URL(fileURLWithPath: homeDirectoryPath).standardizedFileURL.path
        let prefix = normalizedHome.hasSuffix("/") ? normalizedHome : normalizedHome + "/"
        guard filePath.hasPrefix(prefix) else { return nil }
        return String(filePath.dropFirst(prefix.count))
    }

    static func resolveAssetURL(
        bookmarkData: Data,
        relativePath: String?,
        homeDirectoryPath: String = NSHomeDirectory()
    ) -> URL? {
        let fm = FileManager.default
        if !bookmarkData.isEmpty {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale),
               fm.fileExists(atPath: url.path) {
                return url
            }
        }
        if let rel = relativePath, !rel.isEmpty {
            let cleanRel = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
            let candidate = URL(fileURLWithPath: homeDirectoryPath).appendingPathComponent(cleanRel)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true, let fileSize = values?.fileSize {
                total += Int64(fileSize)
            }
        }
        return total
    }
}
