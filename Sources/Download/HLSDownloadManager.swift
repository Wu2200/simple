import Foundation
import UIKit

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
    var storageKind: String?
    var entryFilename: String?

    var isLocalHLSPackage: Bool {
        storageKind == HLSDownloadManager.localHLSStorageKind
    }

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
    var writtenBytes: Int64?
    var isFailed: Bool
    var errorMessage: String?
    var statusText: String?
    var bookmarkData: Data?
    var relativePath: String?
}

private final class HLSDownloadJob {
    let id: String
    var isCancelled = false
    var activeTasks: [URLSessionDataTask] = []
    var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private let lock = NSLock()

    init(id: String) {
        self.id = id
    }

    func addTask(_ task: URLSessionDataTask) {
        lock.lock()
        let cancelled = isCancelled
        if !cancelled {
            activeTasks.append(task)
        }
        lock.unlock()
        if cancelled {
            task.cancel()
        }
    }

    func removeTask(_ task: URLSessionDataTask) {
        lock.lock()
        activeTasks.removeAll { $0 === task }
        lock.unlock()
    }

    func cancel() -> Bool {
        lock.lock()
        if isCancelled {
            lock.unlock()
            return false
        }
        isCancelled = true
        let tasks = activeTasks
        activeTasks.removeAll()
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
        return true
    }

    func checkCancelled() -> Bool {
        lock.lock()
        let value = isCancelled
        lock.unlock()
        return value
    }
}

final class HLSDownloadManager: NSObject {
    static let shared = HLSDownloadManager()
    static let backgroundSessionIdentifier = "com.example.SimpleBrowser.hls-download"
    static let localHLSStorageKind = "hls-local"
    static let offlineAssetsChangedNotification = NSNotification.Name("OfflineHLSAssetsChangedNotification")

    private let persistedTasksKey = "saved_hls_download_tasks_v1"
    private let offlineAssetsKey = "saved_offline_hls_assets_v1"
    private let defaultUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    private let maxConcurrentSegments = 4
    private let maxSegmentRetries = 4

    private let workQueue = DispatchQueue(label: "com.example.SimpleBrowser.hls-download.work", qos: .userInitiated, attributes: .concurrent)
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30.0
        config.timeoutIntervalForResource = 120.0
        config.waitsForConnectivity = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = 6
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }()

    private var activeJobs: [String: HLSDownloadJob] = [:]
    private var persistedTasks: [String: PersistedHLSDownloadTask] = [:]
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

    static func offlineRootDirectory() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = appSupport.appendingPathComponent("HLSOffline", isDirectory: true)
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return root
    }

    static func assetDirectory(for taskID: String) -> URL {
        let fm = FileManager.default
        let dir = offlineRootDirectory().appendingPathComponent(taskID, isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func restoreInFlightTasksIfNeeded() {
        let interruptedIDs = persistedTasks.compactMap { id, task in
            (!task.isFailed && activeJobs[id] == nil) ? id : nil
        }
        guard !interruptedIDs.isEmpty else { return }
        for id in interruptedIDs {
            guard var record = persistedTasks[id] else { continue }
            record.isFailed = true
            record.statusText = "下载失败"
            record.errorMessage = "任务已中断，请点击重试继续下载"
            persistedTasks[id] = record
            onTaskUpdated?(makeActiveItem(from: record))
        }
        savePersistedTasks()
    }

    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    func containsTask(id: String) -> Bool {
        persistedTasks[id] != nil || activeJobs[id] != nil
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
        let relPath = Self.relativePathFromHome(for: Self.assetDirectory(for: taskID))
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
            writtenBytes: 0,
            isFailed: false,
            errorMessage: nil,
            statusText: "正在解析播放列表...",
            bookmarkData: nil,
            relativePath: relPath
        )

        persistedTasks[taskID] = record
        savePersistedTasks()

        let activeItem = makeActiveItem(from: record)
        onTaskUpdated?(activeItem)
        onTaskStarted?(taskID, cleanTitle)

        launchJob(for: record)
        return taskID
    }

    func cancelTask(id: String) {
        guard containsTask(id: id) else { return }
        if let job = activeJobs.removeValue(forKey: id) {
            _ = job.cancel()
            endBackgroundTask(for: job)
        }
        LocalHLSPlaybackServer.shared.unregister(assetID: id)
        if let dir = storageURLForTask(id: id) {
            try? FileManager.default.removeItem(at: dir)
        }
        persistedTasks.removeValue(forKey: id)
        savePersistedTasks()
        onTaskRemoved?(id)
    }

    func retryTask(id: String) {
        guard var record = persistedTasks[id] else { return }
        if let oldJob = activeJobs.removeValue(forKey: id) {
            _ = oldJob.cancel()
            endBackgroundTask(for: oldJob)
        }

        record.isFailed = false
        record.errorMessage = nil
        record.statusText = "正在重新连接..."
        persistedTasks[id] = record
        savePersistedTasks()

        onTaskUpdated?(makeActiveItem(from: record))
        launchJob(for: record)
    }

    func resolveAssetURL(for record: OfflineHLSAssetRecord) -> URL? {
        guard let storageURL = resolveStorageURL(for: record) else { return nil }
        if record.isLocalHLSPackage {
            let entry = record.entryFilename ?? "index.m3u8"
            let entryFile = storageURL.appendingPathComponent(entry)
            guard FileManager.default.fileExists(atPath: entryFile.path) else { return nil }
            return LocalHLSPlaybackServer.shared.playbackURL(for: record.id, directory: storageURL, entryFilename: entry)
        }
        return storageURL
    }

    func deleteOfflineAsset(id: String) {
        guard let index = offlineAssets.firstIndex(where: { $0.id == id }) else { return }
        let record = offlineAssets.remove(at: index)
        LocalHLSPlaybackServer.shared.unregister(assetID: record.id)
        if let storageURL = resolveStorageURL(for: record) {
            try? FileManager.default.removeItem(at: storageURL)
        }
        saveOfflineAssets()
        postAssetsChanged()
    }

    func clearAllOfflineAssets() {
        guard !offlineAssets.isEmpty else { return }
        for record in offlineAssets {
            LocalHLSPlaybackServer.shared.unregister(assetID: record.id)
            if let storageURL = resolveStorageURL(for: record) {
                try? FileManager.default.removeItem(at: storageURL)
            }
        }
        offlineAssets.removeAll()
        saveOfflineAssets()
        postAssetsChanged()
    }

    private func storageURLForTask(id: String) -> URL? {
        if let rel = persistedTasks[id]?.relativePath,
           let resolved = Self.resolveAssetURL(bookmarkData: Data(), relativePath: rel) {
            return resolved
        }
        let dir = Self.offlineRootDirectory().appendingPathComponent(id, isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    private func resolveStorageURL(for record: OfflineHLSAssetRecord) -> URL? {
        Self.resolveAssetURL(bookmarkData: record.bookmarkData, relativePath: record.relativePath)
    }

    private func endBackgroundTask(for job: HLSDownloadJob) {
        let taskID = job.backgroundTaskID
        job.backgroundTaskID = .invalid
        if taskID != .invalid {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }
    }

    private func launchJob(for record: PersistedHLSDownloadTask) {
        let job = HLSDownloadJob(id: record.id)
        activeJobs[record.id] = job

        job.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "HLSDownload.\(record.id)") { [weak self, weak job] in
            guard let self = self, let job = job else { return }
            self.endBackgroundTask(for: job)
        }

        workQueue.async { [weak self] in
            self?.runDownloadPipeline(record: record, job: job)
        }
    }

    private func runDownloadPipeline(record: PersistedHLSDownloadTask, job: HLSDownloadJob) {
        defer {
            endBackgroundTask(for: job)
        }

        guard let sourceURL = URL(string: record.urlString) else {
            finishWithError(recordID: record.id, job: job, error: makeError("无效的流媒体链接"))
            return
        }

        let directory = Self.assetDirectory(for: record.id)
        let headers = normalizedHeaders(from: record.headers)

        do {
            // 1. Fetch initial playlist
            let (playlistData, finalPlaylistURL) = try fetchDataSync(
                url: sourceURL,
                headers: headers,
                byteRange: nil,
                job: job,
                retries: 2
            )
            guard !job.checkCancelled() else { return }

            let playlistText = String(data: playlistData, encoding: .utf8)
                ?? String(data: playlistData, encoding: .isoLatin1)
                ?? ""
            let parsed = try HLSM3U8Parser.parse(text: playlistText, baseURL: finalPlaylistURL)

            let videoPlaylist: HLSMediaPlaylist
            var selectedVariant: HLSVariant?
            var audioPlaylist: HLSMediaPlaylist?
            var selectedAudioRendition: HLSAudioRendition?

            switch parsed {
            case .media(let media):
                videoPlaylist = media
            case .master(let master):
                guard let best = master.bestVariant() else {
                    throw HLSParseError.noVariantsFound
                }
                selectedVariant = best
                updateStatus(recordID: record.id, job: job, progress: 0.02, writtenBytes: 0, text: "正在解析视频画质...")

                let (videoData, finalVideoURL) = try fetchDataSync(
                    url: best.url,
                    headers: headers,
                    byteRange: nil,
                    job: job,
                    retries: 2
                )
                guard !job.checkCancelled() else { return }

                let videoText = String(data: videoData, encoding: .utf8)
                    ?? String(data: videoData, encoding: .isoLatin1)
                    ?? ""
                guard case .media(let media) = try HLSM3U8Parser.parse(text: videoText, baseURL: finalVideoURL) else {
                    throw makeError("无法解析视频分片列表")
                }
                videoPlaylist = media

                if !record.isAudioOnly, let audioRendition = master.matchingAudioRendition(for: best) {
                    if let (audioData, finalAudioURL) = try? fetchDataSync(
                        url: audioRendition.url,
                        headers: headers,
                        byteRange: nil,
                        job: job,
                        retries: 2
                    ),
                       let audioText = String(data: audioData, encoding: .utf8) ?? String(data: audioData, encoding: .isoLatin1),
                       case .media(let parsedAudio) = try? HLSM3U8Parser.parse(text: audioText, baseURL: finalAudioURL) {
                        audioPlaylist = parsedAudio
                        selectedAudioRendition = audioRendition
                    }
                }
            }

            guard !job.checkCancelled() else { return }

            let totalSegments = videoPlaylist.segments.count + (audioPlaylist?.segments.count ?? 0)
            let progressLock = NSLock()
            var completedSegments = 0
            var totalWrittenBytes: Int64 = 0
            var lastNotifyTime: TimeInterval = 0
            var keyCache: [String: Data] = [:]

            func reportProgress(force: Bool = false) {
                progressLock.lock()
                let done = completedSegments
                let written = totalWrittenBytes
                let now = Date().timeIntervalSince1970
                let shouldEmit = force || done == totalSegments || (now - lastNotifyTime) >= 0.15
                if shouldEmit {
                    lastNotifyTime = now
                }
                progressLock.unlock()

                guard shouldEmit, !job.checkCancelled() else { return }
                let ratio = totalSegments > 0 ? Float(done) / Float(totalSegments) : 0
                let sizeStr = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                let pct = Int(ratio * 100)
                let text = written > 0
                    ? "离线缓存 \(done)/\(totalSegments) • \(sizeStr)"
                    : "离线缓存 \(done)/\(totalSegments) • \(pct)%"
                updateStatus(recordID: record.id, job: job, progress: max(0.02, min(0.99, ratio)), writtenBytes: written, text: text)
            }

            func fetchKey(for enc: HLSEncryptionKey) throws -> Data {
                let cacheKey = enc.url.absoluteString
                progressLock.lock()
                let cached = keyCache[cacheKey]
                progressLock.unlock()
                if let cached = cached { return cached }

                let (keyData, _) = try fetchDataSync(url: enc.url, headers: headers, byteRange: nil, job: job, retries: 3)
                guard keyData.count == 16 else {
                    throw makeError("AES-128 密钥长度异常（\(keyData.count) 字节）")
                }
                progressLock.lock()
                keyCache[cacheKey] = keyData
                progressLock.unlock()
                return keyData
            }

            func downloadPlaylistAssets(
                playlist: HLSMediaPlaylist,
                prefix: String,
                playlistFilename: String
            ) throws {
                let ext = playlist.usesFragmentedMP4 ? "m4s" : "ts"
                var initMapFilenames: [Int: String] = [:]

                for (mapIdx, initMap) in playlist.initMaps.enumerated() {
                    guard !job.checkCancelled() else { throw makeError("已取消", code: NSURLErrorCancelled) }
                    let mapName = "\(prefix)_init_\(mapIdx).mp4"
                    let mapURL = directory.appendingPathComponent(mapName)
                    if !Self.nonEmptyFileExists(at: mapURL) {
                        let (mapData, _) = try fetchDataSync(
                            url: initMap.url,
                            headers: headers,
                            byteRange: initMap.byteRange,
                            job: job,
                            retries: maxSegmentRetries
                        )
                        try mapData.write(to: mapURL, options: .atomic)
                    }
                    initMapFilenames[mapIdx] = mapName
                }

                let segFilenames = playlist.segments.map { String(format: "%@_seg_%05d.%@", prefix, $0.index, ext) }
                let semaphore = DispatchSemaphore(value: maxConcurrentSegments)
                let group = DispatchGroup()
                let errLock = NSLock()
                var firstError: Error?

                for segment in playlist.segments {
                    guard !job.checkCancelled() else { break }
                    errLock.lock()
                    let hasError = (firstError != nil)
                    errLock.unlock()
                    if hasError { break }

                    semaphore.wait()
                    group.enter()
                    workQueue.async {
                        defer {
                            semaphore.signal()
                            group.leave()
                        }
                        guard !job.checkCancelled() else { return }
                        errLock.lock()
                        let aborted = (firstError != nil)
                        errLock.unlock()
                        if aborted { return }

                        let targetFile = directory.appendingPathComponent(segFilenames[segment.index])
                        if let existingSize = Self.fileSizeIfNonEmpty(at: targetFile) {
                            progressLock.lock()
                            completedSegments += 1
                            totalWrittenBytes += existingSize
                            progressLock.unlock()
                            reportProgress()
                            return
                        }

                        do {
                            let (rawData, _) = try self.fetchDataSync(
                                url: segment.url,
                                headers: headers,
                                byteRange: segment.byteRange,
                                job: job,
                                retries: self.maxSegmentRetries
                            )
                            let finalData: Data
                            if let enc = segment.encryptionKey {
                                let key = try fetchKey(for: enc)
                                let iv = enc.iv ?? HLSM3U8Parser.sequenceIV(for: segment.sequenceNumber)
                                guard let decrypted = HLSDecryptor.decryptAES128CBC(data: rawData, key: key, iv: iv) else {
                                    throw self.makeError("分片 AES-128 解密失败")
                                }
                                finalData = decrypted
                            } else {
                                finalData = rawData
                            }
                            try finalData.write(to: targetFile, options: .atomic)

                            progressLock.lock()
                            completedSegments += 1
                            totalWrittenBytes += Int64(finalData.count)
                            progressLock.unlock()
                            reportProgress()
                        } catch {
                            errLock.lock()
                            if firstError == nil {
                                firstError = error
                            }
                            errLock.unlock()
                        }
                    }
                }

                group.wait()

                if job.checkCancelled() {
                    throw makeError("已取消", code: NSURLErrorCancelled)
                }
                if let err = firstError {
                    throw err
                }

                let rewritten = HLSM3U8Parser.rewriteMediaPlaylist(
                    playlist: playlist,
                    segmentFilenames: segFilenames,
                    initMapFilenames: initMapFilenames
                )
                try rewritten.write(to: directory.appendingPathComponent(playlistFilename), atomically: true, encoding: .utf8)
            }

            reportProgress(force: true)

            let entryFilename: String
            if let audioPlaylist = audioPlaylist, let audioRendition = selectedAudioRendition {
                try downloadPlaylistAssets(playlist: videoPlaylist, prefix: "vid", playlistFilename: "video.m3u8")
                try downloadPlaylistAssets(playlist: audioPlaylist, prefix: "aud", playlistFilename: "audio.m3u8")
                let masterText = HLSM3U8Parser.rewriteMasterPlaylist(
                    videoPlaylistFilename: "video.m3u8",
                    audioPlaylistFilename: "audio.m3u8",
                    audioName: audioRendition.name,
                    language: audioRendition.language,
                    bandwidth: selectedVariant?.bandwidth ?? 2_000_000,
                    width: selectedVariant?.width ?? Int(record.width),
                    height: selectedVariant?.height ?? Int(record.height),
                    codecs: selectedVariant?.codecs
                )
                entryFilename = "master.m3u8"
                try masterText.write(to: directory.appendingPathComponent(entryFilename), atomically: true, encoding: .utf8)
            } else {
                entryFilename = "index.m3u8"
                try downloadPlaylistAssets(playlist: videoPlaylist, prefix: "vid", playlistFilename: entryFilename)
            }

            guard !job.checkCancelled() else { return }

            let totalSize = Self.directorySize(at: directory)
            let relPath = Self.relativePathFromHome(for: directory)
            let finalDuration = videoPlaylist.totalDuration > 0 ? videoPlaylist.totalDuration : record.duration
            let finalWidth = (selectedVariant?.width ?? 0) > 0 ? Double(selectedVariant!.width) : record.width
            let finalHeight = (selectedVariant?.height ?? 0) > 0 ? Double(selectedVariant!.height) : record.height

            let offlineRecord = OfflineHLSAssetRecord(
                id: record.id,
                title: record.title,
                originalURLString: record.urlString,
                bookmarkData: Data(),
                relativePath: relPath,
                sizeBytes: totalSize,
                createdAt: Date(),
                isAudioOnly: record.isAudioOnly,
                duration: finalDuration,
                width: finalWidth,
                height: finalHeight,
                artist: record.artist,
                album: record.album,
                storageKind: Self.localHLSStorageKind,
                entryFilename: entryFilename
            )

            DispatchQueue.main.async { [weak self] in
                guard let self = self, !job.checkCancelled() else { return }
                self.activeJobs.removeValue(forKey: record.id)
                self.persistedTasks.removeValue(forKey: record.id)
                self.savePersistedTasks()
                self.offlineAssets.removeAll { $0.id == record.id }
                self.offlineAssets.insert(offlineRecord, at: 0)
                self.saveOfflineAssets()
                self.postAssetsChanged()
                self.onTaskFinished?(record.id, record.title)
            }
        } catch {
            if job.checkCancelled() {
                return
            }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            finishWithError(recordID: record.id, job: job, error: error)
        }
    }

    private func fetchDataSync(
        url: URL,
        headers: [String: String],
        byteRange: HLSByteRange?,
        job: HLSDownloadJob,
        retries: Int
    ) throws -> (Data, URL) {
        var lastError: Error = makeError("请求失败")
        for attempt in 0...retries {
            if job.checkCancelled() {
                throw makeError("已取消", code: NSURLErrorCancelled)
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30.0)
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if let byteRange = byteRange {
                request.setValue(byteRange.httpRangeHeaderValue, forHTTPHeaderField: "Range")
            }

            let sem = DispatchSemaphore(value: 0)
            var responseData: Data?
            var httpResponse: URLResponse?
            var requestError: Error?

            let task = urlSession.dataTask(with: request) { data, response, error in
                responseData = data
                httpResponse = response
                requestError = error
                sem.signal()
            }
            job.addTask(task)
            task.resume()
            sem.wait()
            job.removeTask(task)

            if job.checkCancelled() {
                throw makeError("已取消", code: NSURLErrorCancelled)
            }

            if let error = requestError {
                lastError = Self.formatNetworkError(error)
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                    throw error
                }
            } else if let http = httpResponse as? HTTPURLResponse {
                if (200...299).contains(http.statusCode), let data = responseData {
                    return (data, http.url ?? url)
                }
                let permanent = (400...499).contains(http.statusCode) && http.statusCode != 408 && http.statusCode != 429
                lastError = Self.formatHTTPError(statusCode: http.statusCode)
                if permanent {
                    throw lastError
                }
            } else {
                lastError = makeError("服务器返回异常响应")
            }

            if attempt < retries {
                let delay = min(Double(attempt + 1) * 1.0, 3.0)
                Thread.sleep(forTimeInterval: delay)
            }
        }
        throw lastError
    }

    private func normalizedHeaders(from raw: [String: String]) -> [String: String] {
        var headers = raw
        if headers["User-Agent"] == nil {
            headers["User-Agent"] = defaultUA
        }
        if headers["Accept"] == nil {
            headers["Accept"] = "*/*"
        }
        return headers
    }

    private func updateStatus(recordID: String, job: HLSDownloadJob, progress: Float, writtenBytes: Int64, text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  !job.checkCancelled(),
                  var record = self.persistedTasks[recordID] else {
                return
            }
            record.progress = progress
            record.writtenBytes = writtenBytes
            record.isFailed = false
            record.errorMessage = nil
            record.statusText = text
            self.persistedTasks[recordID] = record
            self.onTaskUpdated?(self.makeActiveItem(from: record))
        }
    }

    private func finishWithError(recordID: String, job: HLSDownloadJob, error: Error) {
        let formatted = Self.formatNetworkError(error)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !job.checkCancelled() else { return }
            self.activeJobs.removeValue(forKey: recordID)
            guard var record = self.persistedTasks[recordID] else { return }
            record.isFailed = true
            record.errorMessage = formatted.localizedDescription
            record.statusText = "下载失败"
            self.persistedTasks[recordID] = record
            self.savePersistedTasks()
            self.onTaskUpdated?(self.makeActiveItem(from: record))
            self.onTaskFailed?(recordID, record.title, formatted)
        }
    }

    private func makeActiveItem(from record: PersistedHLSDownloadTask) -> ActiveDownloadItem {
        ActiveDownloadItem(
            id: record.id,
            filename: record.title,
            progress: record.progress,
            writtenBytes: record.writtenBytes ?? 0,
            totalBytes: 0,
            isFailed: record.isFailed,
            errorMessage: record.errorMessage,
            statusText: record.statusText,
            isRetrying: false
        )
    }

    private func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(domain: "HLSDownloadError", code: code, userInfo: [NSLocalizedDescriptionKey: message])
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
            offlineAssets = list.filter { resolveStorageURL(for: $0) != nil }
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

    // MARK: - Error Formatting

    static func formatHTTPError(statusCode: Int) -> NSError {
        let message: String
        switch statusCode {
        case 401, 403:
            message = "HTTP \(statusCode)：服务器拒绝访问（可能需要登录或链接防盗链）"
        case 404, 410:
            message = "HTTP \(statusCode)：视频链接已失效，请重新打开视频后再试"
        case 429:
            message = "HTTP 429：请求过于频繁，请稍后重试"
        default:
            message = "HTTP 状态码 \(statusCode)"
        }
        return NSError(domain: "HLSHttpError", code: statusCode, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func formatNetworkError(_ error: Error) -> NSError {
        let ns = error as NSError
        if ns.domain == "HLSDownloadError" || ns.domain == "HLSHttpError" || error is HLSParseError {
            return ns
        }
        let desc = ns.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if desc.isEmpty || desc == "未知错误" || desc.lowercased().contains("could not be completed") {
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                return NSError(
                    domain: ns.domain,
                    code: ns.code,
                    userInfo: [NSLocalizedDescriptionKey: "\(desc.isEmpty ? "下载出错" : desc) (\(ns.domain) \(ns.code) / \(underlying.domain) \(underlying.code))"]
                )
            }
            return NSError(
                domain: ns.domain,
                code: ns.code,
                userInfo: [NSLocalizedDescriptionKey: "\(desc.isEmpty ? "下载出错" : desc) (\(ns.domain) \(ns.code))"]
            )
        }
        return ns
    }

    // MARK: - Helpers

    private static func fileSizeIfNonEmpty(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            return nil
        }
        return size.int64Value
    }

    private static func nonEmptyFileExists(at url: URL) -> Bool {
        fileSizeIfNonEmpty(at: url) != nil
    }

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
