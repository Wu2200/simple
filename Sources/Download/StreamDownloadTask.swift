import Foundation

struct PersistedDownloadTask: Codable {
    let id: String
    let filename: String
    let urlString: String
    let targetFilename: String
    var writtenBytes: Int64
    var totalBytes: Int64
    var isFailed: Bool
    var errorMessage: String?
    var statusText: String?
}

struct ActiveDownloadItem {
    let id: String
    let filename: String
    var progress: Float
    var writtenBytes: Int64
    var totalBytes: Int64
    var isFailed: Bool
    var errorMessage: String?
    var statusText: String?
    var isRetrying: Bool
}

final class StreamDownloadTask: NSObject, URLSessionDataDelegate {
    let id: String
    let filename: String
    let originalURL: URL
    let targetURL: URL
    let tempURL: URL
    private(set) var writtenBytes: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var retryCount: Int = 0
    private let maxInitialRetries: Int = 5
    private let maxConsecutiveFailuresAfterData: Int = 8
    private let maxTotalRetries: Int = 30
    private var consecutiveFailureCount: Int = 0
    private var totalRetryCount: Int = 0
    private var hasReceivedAnyData: Bool = false
    private var hasReceivedNewDataInAttempt: Bool = false
    private var expectedETag: String?
    private var hasResetRangeMismatch: Bool = false
    private var pendingRetryWorkItem: DispatchWorkItem?
    private var fileHandle: FileHandle?
    private var dataTask: URLSessionDataTask?
    private var session: URLSession?
    private var isCancelled: Bool = false

    var onProgress: ((StreamDownloadTask) -> Void)?
    var onFinished: ((StreamDownloadTask, String) -> Void)?
    var onFailed: ((StreamDownloadTask, Error) -> Void)?

    init(id: String, filename: String, url: URL, targetURL: URL) {
        self.id = id
        self.filename = filename
        self.originalURL = url
        self.targetURL = targetURL
        let tempDir = DownloadCoordinator.getDownloadsDirectory()
        self.tempURL = tempDir.appendingPathComponent(".tmp_\(id).part")
        super.init()
    }

    func start() {
        guard !isCancelled else { return }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60.0
        config.timeoutIntervalForResource = 86400.0
        config.waitsForConnectivity = false
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = 6

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)

        resumeDownload()
    }

    private func resumeDownload() {
        guard !isCancelled, let session = session else { return }
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        hasReceivedNewDataInAttempt = false

        let fm = FileManager.default
        var existingSize: Int64 = 0
        if fm.fileExists(atPath: tempURL.path) {
            existingSize = Int64((try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? UInt64) ?? 0)
        } else {
            fm.createFile(atPath: tempURL.path, contents: nil)
        }
        self.writtenBytes = existingSize

        var request = URLRequest(url: originalURL)
        request.timeoutInterval = 60.0
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh-Hans;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        if existingSize > 0 {
            request.setValue("bytes=\(existingSize)-", forHTTPHeaderField: "Range")
            if let etag = expectedETag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-Range")
            }
        }

        let task = session.dataTask(with: request)
        self.dataTask = task
        task.resume()
    }

    func cancel() {
        isCancelled = true
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        dataTask?.cancel()
        dataTask = nil
        closeFile()
        session?.invalidateAndCancel()
        session = nil
        try? FileManager.default.removeItem(at: tempURL)
    }

    private func closeFile() {
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
    }

    func retryManually() {
        guard !isCancelled else { return }
        retryCount = 0
        consecutiveFailureCount = 0
        totalRetryCount = 0
        hasResetRangeMismatch = false
        pendingRetryWorkItem?.cancel()
        pendingRetryWorkItem = nil
        dataTask?.cancel()
        closeFile()
        resumeDownload()
    }

    private func parseContentRangeStart(from header: String?) -> Int64? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let lower = header.lowercased()
        guard lower.hasPrefix("bytes ") else { return nil }
        let rangePart = lower.dropFirst(6)
        guard let dashIndex = rangePart.firstIndex(of: "-") else { return nil }
        return Int64(rangePart[..<dashIndex])
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !isCancelled, dataTask == self.dataTask else {
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        let fm = FileManager.default
        let responseETag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)

        if http.statusCode == 206 {
            let etagChanged = (expectedETag != nil && responseETag != nil && expectedETag != responseETag)
            let rangeStart = parseContentRangeStart(from: http.value(forHTTPHeaderField: "Content-Range"))
            let offsetMismatch = (rangeStart != nil && rangeStart != self.writtenBytes)

            if etagChanged || offsetMismatch {
                completionHandler(.cancel)
                closeFile()
                try? fm.removeItem(at: tempURL)
                fm.createFile(atPath: tempURL.path, contents: nil)
                self.writtenBytes = 0
                self.totalBytes = 0
                self.expectedETag = nil
                if !hasResetRangeMismatch {
                    hasResetRangeMismatch = true
                    resumeDownload()
                } else {
                    let err = NSError(domain: "HTTPError", code: 206, userInfo: [NSLocalizedDescriptionKey: "续传校验失败，服务器文件已变更"])
                    handleFailure(error: err, allowRetry: false)
                }
                return
            }

            if let curETag = responseETag, !curETag.isEmpty {
                expectedETag = curETag
            }
            if let handle = try? FileHandle(forWritingTo: tempURL) {
                _ = try? handle.seekToEnd()
                self.fileHandle = handle
            }
            if response.expectedContentLength > 0 {
                self.totalBytes = self.writtenBytes + response.expectedContentLength
            }
            hasResetRangeMismatch = false
            completionHandler(.allow)
            return
        }

        if http.statusCode == 200 {
            closeFile()
            try? fm.removeItem(at: tempURL)
            fm.createFile(atPath: tempURL.path, contents: nil)
            self.writtenBytes = 0
            self.expectedETag = responseETag
            self.hasResetRangeMismatch = false
            if response.expectedContentLength > 0 {
                self.totalBytes = response.expectedContentLength
            } else {
                self.totalBytes = 0
            }
            self.fileHandle = try? FileHandle(forWritingTo: tempURL)
            completionHandler(.allow)
            return
        }

        if http.statusCode == 416 {
            completionHandler(.cancel)
            if self.totalBytes > 0 && self.writtenBytes >= self.totalBytes {
                finishSuccess()
                return
            }
            closeFile()
            try? fm.removeItem(at: tempURL)
            fm.createFile(atPath: tempURL.path, contents: nil)
            self.writtenBytes = 0
            self.expectedETag = nil
            if !hasResetRangeMismatch {
                hasResetRangeMismatch = true
                resumeDownload()
            } else {
                let err = NSError(domain: "HTTPError", code: 416, userInfo: [NSLocalizedDescriptionKey: "服务器拒绝续传范围请求 (416)"])
                handleFailure(error: err, allowRetry: false)
            }
            return
        }

        completionHandler(.cancel)
        let isPermanentHTTP = (400...499).contains(http.statusCode) && http.statusCode != 408 && http.statusCode != 429
        let err = NSError(domain: "HTTPError", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP状态码 \(http.statusCode)"])
        handleFailure(error: err, allowRetry: !isPermanentHTTP)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isCancelled, dataTask == self.dataTask, let handle = fileHandle else { return }
        do {
            try handle.write(contentsOf: data)
            writtenBytes += Int64(data.count)
            if !data.isEmpty {
                hasReceivedAnyData = true
                hasReceivedNewDataInAttempt = true
                consecutiveFailureCount = 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onProgress?(self)
            }
        } catch {
            dataTask.cancel()
            handleFailure(error: error, allowRetry: false)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !isCancelled, task == self.dataTask else { return }
        closeFile()

        if let error = error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                return
            }
            let nonRetryableCodes: Set<Int> = [
                NSURLErrorBadURL,
                NSURLErrorUnsupportedURL,
                NSURLErrorAppTransportSecurityRequiresSecureConnection,
                NSURLErrorServerCertificateUntrusted,
                NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateNotYetValid,
                NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorClientCertificateRejected,
                NSURLErrorCannotOpenFile,
                NSURLErrorNoPermissionsToReadFile
            ]
            let allowRetry = !(ns.domain == NSURLErrorDomain && nonRetryableCodes.contains(ns.code))
            handleFailure(error: error, allowRetry: allowRetry)
            return
        }

        let fm = FileManager.default
        let currentSize = Int64((try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? UInt64) ?? 0)

        if totalBytes > 0 && currentSize < totalBytes {
            let truncatedError = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNetworkConnectionLost,
                userInfo: [NSLocalizedDescriptionKey: "连接中断，文件不完整"]
            )
            handleFailure(error: truncatedError)
            return
        }

        finishSuccess()
    }

    private func finishSuccess() {
        closeFile()
        let fm = FileManager.default
        do {
            let destDir = targetURL.deletingLastPathComponent()
            let finalURL = DownloadCoordinator.uniqueDestinationURL(for: targetURL.lastPathComponent, in: destDir)
            try fm.moveItem(at: tempURL, to: finalURL)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onFinished?(self, finalURL.lastPathComponent)
            }
        } catch {
            handleFailure(error: error, allowRetry: false)
        }
    }

    private func handleFailure(error: Error, allowRetry: Bool = true) {
        guard !isCancelled else { return }
        closeFile()

        if !hasReceivedNewDataInAttempt {
            consecutiveFailureCount += 1
        }
        totalRetryCount += 1
        retryCount = consecutiveFailureCount

        let limit = hasReceivedAnyData ? maxConsecutiveFailuresAfterData : maxInitialRetries
        let canRetry = allowRetry && consecutiveFailureCount <= limit && totalRetryCount <= maxTotalRetries

        if canRetry {
            let displayLimit = hasReceivedAnyData ? maxConsecutiveFailuresAfterData : maxInitialRetries
            let displayCount = min(max(consecutiveFailureCount, 1), displayLimit)
            let retryMsg = hasReceivedAnyData
                ? "网络波动，正在重试 (\(displayCount)/\(displayLimit))"
                : "连接失败，正在重试 \(displayCount)/\(displayLimit)"
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                NotificationCenter.default.post(
                    name: NSNotification.Name("DownloadProgressNotification"),
                    object: self.filename,
                    userInfo: [
                        "taskId": self.id,
                        "progress": self.totalBytes > 0 ? Float(self.writtenBytes) / Float(self.totalBytes) : 0,
                        "written": self.writtenBytes,
                        "total": self.totalBytes,
                        "statusText": retryMsg,
                        "isRetrying": true
                    ]
                )
            }
            let delay: Double = min(Double(max(consecutiveFailureCount, 1)) * 1.5, 4.0)
            let workItem = DispatchWorkItem { [weak self] in
                self?.resumeDownload()
            }
            pendingRetryWorkItem = workItem
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: workItem)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onFailed?(self, error)
            }
        }
    }
}
