import Darwin
import Foundation

final class LocalHLSPlaybackServer {
    static let shared = LocalHLSPlaybackServer()

    private let stateQueue = DispatchQueue(label: "com.example.SimpleBrowser.local-hls-server.state")
    private let acceptQueue = DispatchQueue(label: "com.example.SimpleBrowser.local-hls-server.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.example.SimpleBrowser.local-hls-server.client", qos: .userInitiated, attributes: .concurrent)

    private var listenFD: Int32 = -1
    private var port: UInt16 = 0
    private var registeredDirectories: [String: URL] = [:]

    private init() {}

    func playbackURL(for assetID: String, directory: URL, entryFilename: String) -> URL? {
        let safeEntry = entryFilename.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !assetID.isEmpty, !safeEntry.isEmpty, !safeEntry.contains("..") else {
            return nil
        }
        var currentPort: UInt16 = 0
        stateQueue.sync {
            registeredDirectories[assetID] = directory.standardizedFileURL
            if listenFD < 0 {
                startLocked()
            }
            currentPort = port
        }
        guard currentPort > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(currentPort)/\(assetID)/\(safeEntry)")
    }

    func unregister(assetID: String) {
        stateQueue.sync {
            registeredDirectories.removeValue(forKey: assetID)
        }
    }

    private func startLocked() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 32) == 0 else {
            close(fd)
            return
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            return
        }

        listenFD = fd
        port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var buffer = [UInt8](repeating: 0, count: 8192)
        var received = Data()
        while received.count < 16384 {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            received.append(buffer, count: n)
            if received.range(of: Data("\r\n\r\n".utf8)) != nil {
                break
            }
        }

        guard let headerText = String(data: received, encoding: .utf8) else {
            sendSimpleError(fd: fd, status: "400 Bad Request")
            return
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleError(fd: fd, status: "400 Bad Request")
            return
        }
        let reqParts = requestLine.split(separator: " ")
        guard reqParts.count >= 2 else {
            sendSimpleError(fd: fd, status: "400 Bad Request")
            return
        }

        let method = reqParts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendSimpleError(fd: fd, status: "405 Method Not Allowed")
            return
        }

        var rawPath = String(reqParts[1])
        if let qIdx = rawPath.firstIndex(of: "?") {
            rawPath = String(rawPath[..<qIdx])
        }
        let cleanPath = rawPath.removingPercentEncoding ?? rawPath
        let components = cleanPath.split(separator: "/").map(String.init)
        guard components.count >= 2, !components.contains("..") else {
            sendSimpleError(fd: fd, status: "404 Not Found")
            return
        }

        let assetID = components[0]
        let relativeFile = components.dropFirst().joined(separator: "/")

        var baseDir: URL?
        stateQueue.sync {
            baseDir = registeredDirectories[assetID]
        }
        guard let rootDir = baseDir else {
            sendSimpleError(fd: fd, status: "404 Not Found")
            return
        }

        let fileURL = rootDir.appendingPathComponent(relativeFile).standardizedFileURL
        let rootPrefix = rootDir.path.hasSuffix("/") ? rootDir.path : rootDir.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix),
              FileManager.default.fileExists(atPath: fileURL.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            sendSimpleError(fd: fd, status: "404 Not Found")
            return
        }

        let fileSize = sizeNum.int64Value
        let contentType = Self.mimeType(for: fileURL)

        var rangeHeader: String?
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        var startOffset: Int64 = 0
        var endOffset: Int64 = max(0, fileSize - 1)
        var statusLine = "200 OK"
        var contentRangeHeader: String?

        if fileSize > 0, let rangeHeader = rangeHeader,
           let parsed = Self.parseByteRangeHeader(rangeHeader, fileSize: fileSize) {
            startOffset = parsed.start
            endOffset = parsed.end
            statusLine = "206 Partial Content"
            contentRangeHeader = "bytes \(startOffset)-\(endOffset)/\(fileSize)"
        } else if fileSize > 0, let rangeHeader = rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
            sendSimpleError(fd: fd, status: "416 Range Not Satisfiable")
            return
        }

        let contentLength = fileSize == 0 ? 0 : (endOffset - startOffset + 1)
        var responseHeader = "HTTP/1.1 \(statusLine)\r\n"
        responseHeader += "Content-Type: \(contentType)\r\n"
        responseHeader += "Content-Length: \(contentLength)\r\n"
        responseHeader += "Accept-Ranges: bytes\r\n"
        if let contentRangeHeader = contentRangeHeader {
            responseHeader += "Content-Range: \(contentRangeHeader)\r\n"
        }
        responseHeader += "Connection: close\r\n\r\n"

        guard writeAll(fd: fd, data: Data(responseHeader.utf8)) else { return }
        guard method == "GET", contentLength > 0 else { return }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(startOffset))
        } catch {
            return
        }

        var remaining = contentLength
        let chunkSize = 65536
        while remaining > 0 {
            let toRead = Int(min(Int64(chunkSize), remaining))
            guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else {
                break
            }
            if !writeAll(fd: fd, data: chunk) {
                break
            }
            remaining -= Int64(chunk.count)
        }
    }

    private func sendSimpleError(fd: Int32, status: String) {
        let body = Data(status.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        _ = writeAll(fd: fd, data: Data(header.utf8))
        _ = writeAll(fd: fd, data: body)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if sent <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalSent += sent
            }
            return true
        }
    }

    private static func parseByteRangeHeader(_ header: String, fileSize: Int64) -> (start: Int64, end: Int64)? {
        let lower = header.lowercased().trimmingCharacters(in: .whitespaces)
        guard lower.hasPrefix("bytes="), fileSize > 0 else { return nil }
        let spec = lower.dropFirst(6).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startStr = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(parts[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffix = Int64(endStr), suffix > 0 else { return nil }
            let start = max(0, fileSize - suffix)
            return (start, fileSize - 1)
        }
        guard let start = Int64(startStr), start >= 0, start < fileSize else { return nil }
        if endStr.isEmpty {
            return (start, fileSize - 1)
        }
        guard let end = Int64(endStr), end >= start else { return nil }
        return (start, min(end, fileSize - 1))
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8", "m3u":
            return "application/vnd.apple.mpegurl"
        case "ts":
            return "video/MP2T"
        case "mp4", "m4s", "m4v":
            return "video/mp4"
        case "aac":
            return "audio/aac"
        case "mp3":
            return "audio/mpeg"
        default:
            return "application/octet-stream"
        }
    }
}
