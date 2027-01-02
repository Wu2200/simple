import Foundation
import UIKit
import WebKit

enum CustomPlayerMediaKind: String, Equatable {
    case video
    case audio
}

enum CustomPlayerPageTheme: String, Equatable {
    case light
    case dark

    static func resolve(from raw: String?) -> CustomPlayerPageTheme {
        let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return lower == "dark" ? .dark : .light
    }
}

struct CustomPlayerMediaItem: Equatable {
    let url: URL
    let title: String
    let pageURL: URL?
    let referer: String?
    let origin: String?
    let posterURL: URL?
    let initialTime: TimeInterval
    let duration: TimeInterval
    let width: CGFloat
    let height: CGFloat
    let sourceIndex: Int
    let isLive: Bool
    let userAgent: String?
    let customHeaders: [String: String]
    let mediaKind: CustomPlayerMediaKind
    let artist: String?
    let album: String?
    let pageTheme: CustomPlayerPageTheme

    var prefersDarkAudioTheme: Bool {
        pageTheme == .dark
    }

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "oga", "weba", "caf", "aiff", "aif"
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "m3u8", "m3u", "mov", "m4v", "webm", "mkv", "avi", "flv"
    ]

    var isAudioOnly: Bool {
        mediaKind == .audio
    }

    static let minSniffedVideoShortEdge: CGFloat = 481
    static let seekSafetyTimeout: TimeInterval = 15.0
    static let seekLandingTolerance: TimeInterval = 0.75

    static func isSameActivePlayback(
        existingTabID: UUID?,
        existingURL: URL?,
        existingFailed: Bool,
        requestedTabID: UUID,
        requestedURL: URL
    ) -> Bool {
        guard !existingFailed,
              existingTabID == requestedTabID,
              existingURL == requestedURL else {
            return false
        }
        return true
    }

    static func effectiveBufferedEnd(
        ranges: [(start: TimeInterval, duration: TimeInterval)],
        playhead: TimeInterval
    ) -> TimeInterval? {
        let valid = ranges.compactMap { entry -> (start: TimeInterval, end: TimeInterval)? in
            guard entry.start.isFinite, entry.duration.isFinite, entry.duration > 0 else { return nil }
            let start = max(0, entry.start)
            let end = start + entry.duration
            guard end > start else { return nil }
            return (start, end)
        }
        guard !valid.isEmpty else { return nil }

        let target = max(0, playhead)
        if let containing = valid
            .filter({ $0.start <= target + 1.0 && $0.end >= target - 0.5 })
            .max(by: { $0.end < $1.end }) {
            return containing.end
        }
        return nil
    }

    static func bufferedDurationAhead(
        ranges: [(start: TimeInterval, duration: TimeInterval)],
        playhead: TimeInterval
    ) -> TimeInterval {
        let target = max(0, playhead)
        guard let end = effectiveBufferedEnd(ranges: ranges, playhead: target) else {
            return 0
        }
        return max(0, end - target)
    }

    static func isSeekTargetBuffered(
        ranges: [(start: TimeInterval, duration: TimeInterval)],
        target: TimeInterval,
        minLeadSeconds: TimeInterval = 0.25
    ) -> Bool {
        guard target.isFinite else { return false }
        let clamped = max(0, target)
        let lead = max(0, minLeadSeconds)
        return ranges.contains { entry in
            guard entry.start.isFinite, entry.duration.isFinite, entry.duration > 0 else { return false }
            let start = max(0, entry.start)
            let end = start + entry.duration
            return clamped >= start && end >= clamped + lead
        }
    }

    static func isPreviewURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        if !host.isEmpty {
            if host.range(of: #"^(?:.*\.)?(?:thumbs?|previews?)(?:[-.]|$)"#, options: .regularExpression) != nil {
                return true
            }
        }
        let path = url.path.lowercased()
        if !path.isEmpty {
            if path.range(of: #"(?:^|[/_.-])(?:previews?|video[_-]?previews?|hover[_-]?previews?|card[_-]?previews?|vidpreviews?|teasers?|storyboards?|sprites?|thumbs?|thumbnails?)(?:[/_.-]|$)"#, options: .regularExpression) != nil {
                return true
            }
        }
        let query = (url.query ?? "").lowercased()
        if !query.isEmpty {
            if query.range(of: #"(?:^|&)(?:(?:is_?preview|preview)=(?:1|true|yes)|(?:type|kind|role|mode)=(?:preview|hover_?preview|video_?preview|teaser|storyboard|sprite))(?:&|$)"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    static func recognizedResolutionBounds(in url: URL) -> (min: Int, max: Int)? {
        let absolute = url.absoluteString
        let withoutHash = absolute.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? absolute
        let lower = withoutHash.lowercased()
        let nsRange = NSRange(lower.startIndex..., in: lower)

        var values: [Int] = []
        var hasHighResWord = false

        if let highRe = try? NSRegularExpression(pattern: #"(?:^|[,/_?&=.-])(?:2k|4k|8k|uhd|fhd)(?=$|[,/_?&=.#-])"#, options: [.caseInsensitive]),
           highRe.firstMatch(in: lower, options: [], range: nsRange) != nil {
            hasHighResWord = true
            values.append(1440)
        }

        if let pRe = try? NSRegularExpression(pattern: #"(?:^|[,/_?&=.-])(\d{2,4})p(?=$|[,/_?&=.#-])"#, options: [.caseInsensitive]) {
            for match in pRe.matches(in: lower, options: [], range: nsRange) {
                guard let range = Range(match.range(at: 1), in: lower),
                      let n = Int(lower[range]),
                      n >= 100 && n <= 4320 else { continue }
                values.append(n)
            }
        }

        if let wxhRe = try? NSRegularExpression(pattern: #"(?:^|[,/_?&=.-])(\d{2,4})x(\d{2,4})(?=$|[,/_?&=.#-])"#, options: [.caseInsensitive]) {
            for match in wxhRe.matches(in: lower, options: [], range: nsRange) {
                guard let r1 = Range(match.range(at: 1), in: lower),
                      let r2 = Range(match.range(at: 2), in: lower),
                      let a = Int(lower[r1]),
                      let b = Int(lower[r2]) else { continue }
                let shortEdge = min(a, b)
                let longEdge = max(a, b)
                guard shortEdge >= 120 && shortEdge <= 4320 && longEdge >= 160 else { continue }
                guard Double(longEdge) / Double(shortEdge) <= 3.2 else { continue }
                values.append(shortEdge)
            }
        }

        if let query = url.query?.lowercased(), !query.isEmpty,
           let qRe = try? NSRegularExpression(pattern: #"(?:^|&)(?:quality|res|resolution|height|q)=(\d{2,4})p?(?=&|$)"#, options: [.caseInsensitive]) {
            let qRange = NSRange(query.startIndex..., in: query)
            for match in qRe.matches(in: query, options: [], range: qRange) {
                guard let range = Range(match.range(at: 1), in: query),
                      let n = Int(query[range]),
                      n >= 100 && n <= 4320 else { continue }
                values.append(n)
            }
        }

        guard let minVal = values.min(), let maxVal = values.max() else {
            return hasHighResWord ? (1440, 1440) : nil
        }
        return (min: minVal, max: maxVal)
    }

    static func isLowResolutionURL(_ url: URL) -> Bool {
        guard let bounds = recognizedResolutionBounds(in: url) else { return false }
        return bounds.max <= 480
    }

    static func shouldFilterFromSniffing(
        url: URL,
        isAudio: Bool,
        videoWidth: CGFloat = 0,
        videoHeight: CGFloat = 0
    ) -> Bool {
        if isAudio { return false }
        if isPreviewURL(url) { return true }
        if videoWidth.isFinite && videoHeight.isFinite && videoWidth > 0 && videoHeight > 0 {
            return min(videoWidth, videoHeight) < minSniffedVideoShortEdge
        }
        return isLowResolutionURL(url)
    }

    var isLandscapePreferred: Bool {
        !isAudioOnly && width > 0 && height > 0 && width >= height
    }

    var isLikelyHLS: Bool {
        let pathExt = url.pathExtension.lowercased()
        if pathExt == "m3u8" || pathExt == "m3u" {
            return true
        }
        return url.absoluteString.lowercased().contains(".m3u8")
    }

    var isLocalPlaybackURL: Bool {
        if url.isFileURL { return true }
        let host = url.host?.lowercased() ?? ""
        return host == "127.0.0.1" || host == "localhost"
    }

    var canDownload: Bool {
        guard !isLive, !isLocalPlaybackURL else { return false }
        return url.scheme?.lowercased().hasPrefix("http") == true
    }

    func buildRequestHeaders(cookieHeader: String?) -> [String: String] {
        var headers = customHeaders
        if let ua = userAgent, !ua.isEmpty, headers["User-Agent"] == nil {
            headers["User-Agent"] = ua
        }
        if let ref = referer, !ref.isEmpty, headers["Referer"] == nil {
            headers["Referer"] = ref
        }
        if let origin = origin, !origin.isEmpty, headers["Origin"] == nil {
            headers["Origin"] = origin
        }
        if let cookie = cookieHeader, !cookie.isEmpty, headers["Cookie"] == nil {
            headers["Cookie"] = cookie
        }
        return headers
    }

    static func volumeHUDDescriptor(for volume: Float) -> (iconName: String, text: String, progress: Float) {
        let clamped = min(max(volume.isFinite ? volume : 0, 0), 1)
        let icon: String
        if clamped <= 0.01 {
            icon = "speaker.slash.fill"
        } else if clamped < 0.34 {
            icon = "speaker.wave.1.fill"
        } else if clamped < 0.67 {
            icon = "speaker.wave.2.fill"
        } else {
            icon = "speaker.wave.3.fill"
        }
        return (icon, "音量 \(Int((clamped * 100).rounded()))%", clamped)
    }

    static func sanitizedDownloadFilename(title: String, url: URL, defaultExt: String) -> String {
        let ext = url.pathExtension.isEmpty ? defaultExt : url.pathExtension
        let safeTitle = title
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if safeTitle.isEmpty {
            return defaultExt == "mp3" ? "audio.\(ext)" : "video.\(ext)"
        }
        if safeTitle.lowercased().hasSuffix(".\(ext.lowercased())") {
            return safeTitle
        }
        return "\(safeTitle).\(ext)"
    }

    static func isPlayableLocalMedia(url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "movpkg" { return true }
        return audioExtensions.contains(ext) || ["mp4", "mov", "m4v"].contains(ext)
    }

    var formatBadgeText: String {
        let ext = url.pathExtension.uppercased()
        if isLive { return "LIVE" }
        if ext == "MOVPKG" || (isLocalPlaybackURL && isLikelyHLS) { return "离线" }
        if !ext.isEmpty && ext.count <= 5 {
            if ext == "M3U8" || ext == "M3U" { return "HLS" }
            return ext
        }
        if isLikelyHLS { return "HLS" }
        return isAudioOnly ? "AUDIO" : "VIDEO"
    }

    var metadataSubtitle: String {
        var parts: [String] = []
        parts.append(formatBadgeText)
        if !isAudioOnly && width > 0 && height > 0 {
            let shortEdge = Int(min(width, height).rounded())
            if shortEdge >= 360 {
                parts.append("\(shortEdge)P")
            }
        }
        if let artist = artist, !artist.isEmpty {
            parts.append(artist)
        } else if let host = pageURL?.host ?? url.host, !host.isEmpty {
            parts.append(host.replacingOccurrences(of: "www.", with: ""))
        }
        return parts.joined(separator: " · ")
    }

    static func detectMediaKind(
        url: URL,
        explicitKind: String? = nil,
        tagName: String? = nil,
        mimeType: String? = nil,
        width: CGFloat = 0,
        height: CGFloat = 0
    ) -> CustomPlayerMediaKind {
        let kindLower = explicitKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if kindLower == "audio" { return .audio }
        if tagName?.uppercased() == "AUDIO" { return .audio }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("audio/") {
            return .audio
        }
        let ext = url.pathExtension.lowercased()
        if audioExtensions.contains(ext) {
            return .audio
        }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("video/") {
            return .video
        }
        if videoExtensions.contains(ext) {
            return .video
        }
        if kindLower == "video" { return .video }
        if width > 0 && height > 0 { return .video }
        return .video
    }

    static func parse(
        from dict: [String: Any],
        fallbackPageURL: URL? = nil,
        fallbackTitle: String? = nil,
        userAgent: String? = nil
    ) -> CustomPlayerMediaItem? {
        guard let rawURL = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            return nil
        }

        let lowerRaw = rawURL.lowercased()
        if lowerRaw.hasPrefix("blob:") || lowerRaw.hasPrefix("data:") || lowerRaw.hasPrefix("javascript:") || lowerRaw.hasPrefix("about:") {
            return nil
        }

        let pageURLString = (dict["pageUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = pageURLString.flatMap { URL(string: $0) } ?? fallbackPageURL

        let resolvedURL: URL?
        if let direct = URL(string: rawURL), let scheme = direct.scheme, !scheme.isEmpty {
            resolvedURL = direct
        } else if let base = pageURL {
            resolvedURL = URL(string: rawURL, relativeTo: base)?.absoluteURL
        } else {
            resolvedURL = nil
        }

        guard let finalURL = resolvedURL,
              let scheme = finalURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "file" else {
            return nil
        }

        let rawTitle = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title: String
        if !rawTitle.isEmpty {
            title = rawTitle
        } else if let fb = fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            title = fb
        } else if !finalURL.lastPathComponent.isEmpty && finalURL.lastPathComponent != "/" {
            title = finalURL.lastPathComponent
        } else {
            title = finalURL.host ?? "媒体播放"
        }

        let rawReferer = (dict["referer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let referer = (rawReferer?.isEmpty == false) ? rawReferer : pageURL?.absoluteString

        let rawOrigin = (dict["origin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin: String?
        if let rawOrigin = rawOrigin, !rawOrigin.isEmpty, rawOrigin != "null" {
            origin = rawOrigin
        } else if let refURL = referer.flatMap(URL.init(string:)),
                  let s = refURL.scheme,
                  let h = refURL.host {
            if let port = refURL.port {
                origin = "\(s)://\(h):\(port)"
            } else {
                origin = "\(s)://\(h)"
            }
        } else {
            origin = nil
        }

        let posterURL: URL?
        if let rawPoster = (dict["poster"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPoster.isEmpty {
            if let p = URL(string: rawPoster), let ps = p.scheme?.lowercased(), ps == "http" || ps == "https" {
                posterURL = p
            } else if let base = pageURL, let p = URL(string: rawPoster, relativeTo: base)?.absoluteURL,
                      let ps = p.scheme?.lowercased(), ps == "http" || ps == "https" {
                posterURL = p
            } else {
                posterURL = nil
            }
        } else {
            posterURL = nil
        }

        let rawCurrentTime = (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0
        let initialTime = (rawCurrentTime.isFinite && rawCurrentTime > 0) ? rawCurrentTime : 0

        let rawDuration = (dict["duration"] as? NSNumber)?.doubleValue ?? 0
        let isLive = (dict["isLive"] as? Bool) ?? rawDuration.isInfinite
        let duration = (rawDuration.isFinite && rawDuration > 0) ? rawDuration : 0

        let width = CGFloat(max(0, (dict["width"] as? NSNumber)?.doubleValue ?? 0))
        let height = CGFloat(max(0, (dict["height"] as? NSNumber)?.doubleValue ?? 0))
        let sourceIndex = (dict["index"] as? NSNumber)?.intValue ?? 0

        let explicitKind = dict["mediaKind"] as? String
        let tagName = dict["tagName"] as? String
        let mimeType = dict["mimeType"] as? String
        let mediaKind = detectMediaKind(
            url: finalURL,
            explicitKind: explicitKind,
            tagName: tagName,
            mimeType: mimeType,
            width: width,
            height: height
        )

        let rawArtist = (dict["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (rawArtist?.isEmpty == false) ? rawArtist : nil
        let rawAlbum = (dict["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = (rawAlbum?.isEmpty == false) ? rawAlbum : nil
        let pageTheme = CustomPlayerPageTheme.resolve(from: dict["pageTheme"] as? String)

        var headers: [String: String] = [:]
        if let rawHeaders = dict["headers"] as? [String: Any] {
            for (k, v) in rawHeaders {
                headers[k] = "\(v)"
            }
        }

        return CustomPlayerMediaItem(
            url: finalURL,
            title: title,
            pageURL: pageURL,
            referer: referer,
            origin: origin,
            posterURL: posterURL,
            initialTime: initialTime,
            duration: duration,
            width: width,
            height: height,
            sourceIndex: sourceIndex,
            isLive: isLive,
            userAgent: userAgent,
            customHeaders: headers,
            mediaKind: mediaKind,
            artist: artist,
            album: album,
            pageTheme: pageTheme
        )
    }

    func withMediaKind(_ kind: CustomPlayerMediaKind) -> CustomPlayerMediaItem {
        CustomPlayerMediaItem(
            url: url,
            title: title,
            pageURL: pageURL,
            referer: referer,
            origin: origin,
            posterURL: posterURL,
            initialTime: initialTime,
            duration: duration,
            width: width,
            height: height,
            sourceIndex: sourceIndex,
            isLive: isLive,
            userAgent: userAgent,
            customHeaders: customHeaders,
            mediaKind: kind,
            artist: artist,
            album: album,
            pageTheme: pageTheme
        )
    }

    func withInitialTime(_ time: TimeInterval) -> CustomPlayerMediaItem {
        CustomPlayerMediaItem(
            url: url,
            title: title,
            pageURL: pageURL,
            referer: referer,
            origin: origin,
            posterURL: posterURL,
            initialTime: max(0, time),
            duration: duration,
            width: width,
            height: height,
            sourceIndex: sourceIndex,
            isLive: isLive,
            userAgent: userAgent,
            customHeaders: customHeaders,
            mediaKind: mediaKind,
            artist: artist,
            album: album,
            pageTheme: pageTheme
        )
    }

    static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatNetworkSpeed(bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite && bytesPerSecond > 0 else { return "0.00 MB/s" }
        let mbPerSec = bytesPerSecond / (1024.0 * 1024.0)
        if mbPerSec >= 100.0 {
            return String(format: "%.0f MB/s", mbPerSec)
        }
        if mbPerSec >= 10.0 {
            return String(format: "%.1f MB/s", mbPerSec)
        }
        return String(format: "%.2f MB/s", mbPerSec)
    }

    static func formatResolution(size: CGSize) -> String {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return ""
        }
        let shortEdge = Int(min(size.width, size.height).rounded())
        let longEdge = Int(max(size.width, size.height).rounded())
        guard shortEdge >= 144 else { return "" }
        if shortEdge >= 2100 || (longEdge >= 3800 && shortEdge >= 1550) { return "4K" }
        if shortEdge >= 1400 || (longEdge >= 2500 && shortEdge >= 1150) { return "2K" }
        if shortEdge >= 1000 || (longEdge >= 1900 && shortEdge >= 780) { return "1080P" }
        if shortEdge >= 700 || (longEdge >= 1260 && shortEdge >= 520) { return "720P" }
        return "\(shortEdge)P"
    }

    static func preferredSeekToleranceSeconds(
        isHLS: Bool,
        isLocal: Bool,
        presentationSize: CGSize
    ) -> TimeInterval {
        if isLocal { return 0 }
        let isUHD = formatResolution(size: presentationSize) == "4K"
        if isHLS { return isUHD ? 0.5 : 0.2 }
        if isUHD { return 0.5 }
        return 0
    }

    static func memoryPressureBufferCap(
        configuredSeconds: TimeInterval,
        presentationSize: CGSize
    ) -> TimeInterval {
        let safeConfigured = max(configuredSeconds, CustomPlayerSettings.minForwardBufferDuration)
        switch formatResolution(size: presentationSize) {
        case "4K":
            return min(safeConfigured, 12.0)
        case "2K":
            return min(safeConfigured, 18.0)
        default:
            return min(safeConfigured, 25.0)
        }
    }

    static func isRecoverableDecoderErrorCode(_ code: Int) -> Bool {
        switch code {
        case -11819, // AVErrorMediaServicesWereReset
             -11847, // AVErrorDecodeFailed
             -12902, // kVTInvalidSessionErr
             -12903, // kVTAllocationFailedErr
             -12909, // kVTVideoDecoderBadDataErr
             -12911, // kVTVideoDecoderMalfunctionErr
             -12918: // kVTVideoDecoderReferenceMissingErr
            return true
        default:
            return false
        }
    }

    enum PlaybackStallDiagnosis: Equatable {
        case unknown
        case noNetwork
        case captivePortal
        case networkTimeout
        case dnsFailure
        case cannotConnect
        case sslOrHijacked
        case httpError(Int)
        case decoderFreeze
        case mediaServicesReset
    }

    static func classifyErrorCode(_ code: Int, domain: String? = nil) -> PlaybackStallDiagnosis {
        if code >= 400 && code < 600 {
            return .httpError(code)
        }
        switch code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            return .noNetwork
        case NSURLErrorTimedOut:
            return .networkTimeout
        case NSURLErrorCannotFindHost:
            return .dnsFailure
        case NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost:
            return .cannotConnect
        case NSURLErrorSecureConnectionFailed,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid,
             NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return .sslOrHijacked
        case -11819:
            return .mediaServicesReset
        default:
            if isRecoverableDecoderErrorCode(code) {
                return .decoderFreeze
            }
            return .unknown
        }
    }

    static func classifyErrorComment(_ comment: String?) -> PlaybackStallDiagnosis? {
        guard let raw = comment?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.contains("offline") || lower.contains("not connected to the internet") {
            return .noNetwork
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .networkTimeout
        }
        if lower.contains("cannot find host") || lower.contains("dns") || lower.contains("host name could not be found") {
            return .dnsFailure
        }
        if lower.contains("could not connect to the server") || lower.contains("connection was lost") {
            return .cannotConnect
        }
        if lower.contains("ssl") || lower.contains("certificate") || lower.contains("secure connection") {
            return .sslOrHijacked
        }
        return nil
    }

    static func classifyHTTPProbeResult(
        statusCode: Int?,
        contentType: String?,
        errorCode: Int?
    ) -> PlaybackStallDiagnosis {
        if let errorCode = errorCode {
            return classifyErrorCode(errorCode, domain: nil)
        }
        guard let code = statusCode else {
            return .unknown
        }
        if code >= 400 && code < 600 {
            return .httpError(code)
        }
        if code >= 200 && code < 400, let ct = contentType?.lowercased() {
            if ct.contains("text/html") || ct.contains("application/xhtml") {
                return .captivePortal
            }
        }
        return .unknown
    }

    static func isFatalNetworkDiagnosis(_ diagnosis: PlaybackStallDiagnosis) -> Bool {
        switch diagnosis {
        case .noNetwork, .captivePortal, .dnsFailure, .sslOrHijacked:
            return true
        case .httpError(let code):
            return code == 401 || code == 403 || code == 404 || code == 410 || code == 451
        default:
            return false
        }
    }

    static func formatErrorLogHint(statusCode: Int, domain: String?, comment: String? = nil) -> String? {
        if statusCode > 0 {
            return "HTTP \(statusCode)"
        }
        if statusCode < 0 {
            if let domain = domain, !domain.isEmpty {
                return "\(domain) \(statusCode)"
            }
            return "\(statusCode)"
        }
        if let domain = domain, !domain.isEmpty {
            return domain
        }
        if let comment = comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
            return String(comment.prefix(60))
        }
        return nil
    }

    static func diagnosisMessage(for diagnosis: PlaybackStallDiagnosis, fallbackHint: String? = nil) -> String {
        switch diagnosis {
        case .noNetwork:
            return "网络未连接或 Wi-Fi 无法上网，请检查网络或欠费状态后重试"
        case .captivePortal:
            return "网络返回了网页而非视频（可能是 Wi-Fi 欠费/需登录验证，或视频链接已失效）"
        case .networkTimeout:
            return "网络连接超时，请检查 Wi-Fi/流量信号后重试"
        case .dnsFailure:
            return "无法解析视频地址（DNS 失败，可能是网络异常或欠费断网）"
        case .cannotConnect:
            return "无法连接到视频服务器，请检查网络后重试"
        case .sslOrHijacked:
            return "安全连接失败（证书异常，可能是 Wi-Fi 欠费跳转或网络被拦截）"
        case .httpError(let code):
            switch code {
            case 401, 403:
                return "视频访问被拒绝（HTTP \(code)，可能是链接过期或防盗链限制）"
            case 404, 410:
                return "视频链接已失效或不存在（HTTP \(code)）"
            case 429:
                return "请求过于频繁，请稍后重试（HTTP 429）"
            case 500...599:
                return "视频服务器异常（HTTP \(code)），请稍后重试"
            default:
                return "视频请求失败（HTTP \(code)），请重试"
            }
        case .decoderFreeze:
            return "疑似视频解码器卡死（已有缓冲但画面不动），请点击重试"
        case .mediaServicesReset:
            return "系统媒体服务被重置，请点击重试"
        case .unknown:
            if let hint = fallbackHint, !hint.isEmpty {
                return "视频加载卡住（\(hint)），请重试"
            }
            return "视频加载卡住或解码异常，请点击重试"
        }
    }
}

final class CustomPlayerSettings {
    static let shared = CustomPlayerSettings()
    static let didUpdateNotification = Notification.Name("CustomPlayerSettingsDidUpdateNotification")

    private enum Keys {
        static let isEnabled = "simple_custom_player_enabled_v1"
        static let interceptFullscreen = "simple_custom_player_intercept_fullscreen_v1"
        static let showFloatingButton = "simple_custom_player_floating_button_v1"
        static let skipSeconds = "simple_custom_player_skip_seconds_v1"
        static let defaultRate = "simple_custom_player_default_rate_v1"
        static let longPressRate = "simple_custom_player_long_press_rate_v1"
        static let rememberProgress = "simple_custom_player_remember_progress_v2"
        static let autoRotateLandscape = "simple_custom_player_auto_rotate_landscape_v2"
        static let syncProgressBack = "simple_custom_player_sync_progress_back_v1"
        static let forwardBufferDuration = "simple_custom_player_forward_buffer_duration_v1"
        static let floatingButtonPosX = "simple_custom_player_floating_btn_pos_x_v2"
        static let floatingButtonPosY = "simple_custom_player_floating_btn_pos_y_v2"
        static let miniAudioBarPosX = "simple_custom_player_mini_audio_pos_x_v1"
        static let miniAudioBarPosY = "simple_custom_player_mini_audio_pos_y_v1"
    }

    static let defaultForwardBufferDuration: Double = 60
    static let minForwardBufferMinutes: Double = 0.1
    static let maxForwardBufferMinutes: Double = 30
    static let minForwardBufferDuration: Double = minForwardBufferMinutes * 60
    static let maxForwardBufferDuration: Double = maxForwardBufferMinutes * 60

    static func sanitizedForwardBufferDuration(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return defaultForwardBufferDuration }
        return min(max(value.rounded(), minForwardBufferDuration), maxForwardBufferDuration)
    }

    static func formatForwardBufferMinutesNumber(_ seconds: Double) -> String {
        let mins = sanitizedForwardBufferDuration(seconds) / 60.0
        if abs(mins - mins.rounded()) < 0.05 {
            return String(format: "%.0f", mins.rounded())
        }
        return String(format: "%.1f", mins)
    }

    static func formatForwardBufferMinutes(_ seconds: Double) -> String {
        "\(formatForwardBufferMinutesNumber(seconds)) 分钟"
    }

    static func parseForwardBufferMinutes(_ raw: String?) -> Double? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "，", with: ".")
                .replacingOccurrences(of: ",", with: "."),
              !trimmed.isEmpty,
              let parsed = Double(trimmed),
              parsed.isFinite,
              parsed >= minForwardBufferMinutes,
              parsed <= maxForwardBufferMinutes else {
            return nil
        }
        return (parsed * 60.0).rounded()
    }

    static func parseForwardBufferDuration(_ raw: String?) -> Double? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let parsed = Double(trimmed),
              parsed.isFinite,
              parsed >= minForwardBufferDuration,
              parsed <= maxForwardBufferDuration else {
            return nil
        }
        return parsed.rounded()
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults.object(forKey: Keys.isEnabled) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.isEnabled)
            notifyChanged()
        }
    }

    var interceptFullscreen: Bool {
        get { defaults.object(forKey: Keys.interceptFullscreen) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.interceptFullscreen)
            notifyChanged()
        }
    }

    var showFloatingButton: Bool {
        get { defaults.object(forKey: Keys.showFloatingButton) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.showFloatingButton)
            notifyChanged()
        }
    }

    var skipSeconds: Double {
        get {
            let v = defaults.double(forKey: Keys.skipSeconds)
            return v >= 3 ? v : 10
        }
        set {
            defaults.set(max(3, min(60, newValue)), forKey: Keys.skipSeconds)
            notifyChanged()
        }
    }

    var defaultRate: Float {
        get {
            let v = defaults.float(forKey: Keys.defaultRate)
            return v >= 0.5 ? v : 1.0
        }
        set {
            defaults.set(max(0.5, min(3.0, newValue)), forKey: Keys.defaultRate)
            notifyChanged()
        }
    }

    var longPressRate: Float {
        get {
            let v = defaults.float(forKey: Keys.longPressRate)
            return v >= 1.25 ? v : 2.0
        }
        set {
            defaults.set(max(1.25, min(4.0, newValue)), forKey: Keys.longPressRate)
            notifyChanged()
        }
    }

    var rememberProgress: Bool {
        get { defaults.object(forKey: Keys.rememberProgress) as? Bool ?? false }
        set {
            defaults.set(newValue, forKey: Keys.rememberProgress)
            notifyChanged()
        }
    }

    var autoRotateLandscape: Bool {
        get { defaults.object(forKey: Keys.autoRotateLandscape) as? Bool ?? false }
        set {
            defaults.set(newValue, forKey: Keys.autoRotateLandscape)
            notifyChanged()
        }
    }

    var syncProgressBack: Bool {
        get { defaults.object(forKey: Keys.syncProgressBack) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Keys.syncProgressBack)
            notifyChanged()
        }
    }

    var forwardBufferDuration: Double {
        get {
            guard let stored = defaults.object(forKey: Keys.forwardBufferDuration) as? NSNumber else {
                return Self.defaultForwardBufferDuration
            }
            return Self.sanitizedForwardBufferDuration(stored.doubleValue)
        }
        set {
            defaults.set(Self.sanitizedForwardBufferDuration(newValue), forKey: Keys.forwardBufferDuration)
            notifyChanged()
        }
    }

    var floatingButtonNormalizedPosition: CGPoint? {
        guard let xNum = defaults.object(forKey: Keys.floatingButtonPosX) as? NSNumber,
              let yNum = defaults.object(forKey: Keys.floatingButtonPosY) as? NSNumber else {
            return nil
        }
        let x = xNum.doubleValue
        let y = yNum.doubleValue
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    func saveFloatingButtonPosition(x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return }
        defaults.set(min(max(x, 0), 1), forKey: Keys.floatingButtonPosX)
        defaults.set(min(max(y, 0), 1), forKey: Keys.floatingButtonPosY)
    }

    var miniAudioBarNormalizedPosition: CGPoint? {
        guard let xNum = defaults.object(forKey: Keys.miniAudioBarPosX) as? NSNumber,
              let yNum = defaults.object(forKey: Keys.miniAudioBarPosY) as? NSNumber else {
            return nil
        }
        let x = xNum.doubleValue
        let y = yNum.doubleValue
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    func saveMiniAudioBarPosition(x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return }
        defaults.set(min(max(x, 0), 1), forKey: Keys.miniAudioBarPosX)
        defaults.set(min(max(y, 0), 1), forKey: Keys.miniAudioBarPosY)
    }

    func presentForwardBufferDurationPrompt(
        from viewController: UIViewController,
        userInterfaceStyle: UIUserInterfaceStyle? = nil,
        onSaved: ((Double) -> Void)? = nil,
        onInvalid: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        let currentText = Self.formatForwardBufferMinutesNumber(forwardBufferDuration)
        let defaultText = Self.formatForwardBufferMinutes(Self.defaultForwardBufferDuration)
        let minText = "0.1"
        let maxText = "30"

        let alert = UIAlertController(
            title: "设置预载时间",
            message: "预载时长范围为 \(minText)–\(maxText) 分钟（默认 \(defaultText)），保存后会立即生效。",
            preferredStyle: .alert
        )
        if let style = userInterfaceStyle {
            alert.overrideUserInterfaceStyle = style
        }
        alert.addTextField { textField in
            textField.text = currentText
            textField.placeholder = "输入分钟数（\(minText)–\(maxText)）"
            textField.keyboardType = .decimalPad
            textField.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onCancel?()
        })
        if abs(forwardBufferDuration - Self.defaultForwardBufferDuration) >= 1 {
            alert.addAction(UIAlertAction(title: "恢复默认（\(defaultText)）", style: .default) { [weak self] _ in
                self?.forwardBufferDuration = Self.defaultForwardBufferDuration
                onSaved?(Self.defaultForwardBufferDuration)
            })
        }
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            let raw = alert?.textFields?.first?.text
            guard let parsed = Self.parseForwardBufferMinutes(raw) else {
                onInvalid?()
                return
            }
            self?.forwardBufferDuration = parsed
            onSaved?(parsed)
        })
        viewController.present(alert, animated: true)
    }

    func shouldEnable(forHost host: String?) -> Bool {
        guard isEnabled else { return false }
        guard let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleanHost.isEmpty else {
            return true
        }
        return DomainSettingsStore.shared.getBool(domain: cleanHost, setting: "customPlayer", defaultVal: true)
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
    }
}

final class CustomPlayerProgressStore {
    static let shared = CustomPlayerProgressStore()

    private struct Entry: Codable {
        let time: TimeInterval
        let updatedAt: TimeInterval
    }

    private let storageKey = "simple_custom_player_progress_v1"
    private let maxEntries = 200
    private let defaults: UserDefaults
    private var cache: [String: Entry]?
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func normalizedKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        let ext = url.pathExtension.lowercased()
        let isMediaFile = CustomPlayerMediaItem.videoExtensions.contains(ext) || CustomPlayerMediaItem.audioExtensions.contains(ext)
        if isMediaFile, let items = components.queryItems, !items.isEmpty {
            let volatileKeys: Set<String> = ["token", "sig", "signature", "expires", "expire", "wsTime", "auth_key", "sv", "se", "st", "sp", "sr"]
            let kept = items.filter { !volatileKeys.contains($0.name) }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.string ?? url.absoluteString
    }

    private func loadCacheLocked() -> [String: Entry] {
        if let cache = cache {
            return cache
        }
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            cache = [:]
            return [:]
        }
        cache = decoded
        return decoded
    }

    private func persistLocked(_ map: [String: Entry]) {
        cache = map
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: storageKey)
        }
    }

    func savedProgress(for url: URL) -> TimeInterval? {
        let key = normalizedKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        let map = loadCacheLocked()
        guard let entry = map[key], entry.time.isFinite, entry.time >= 3 else {
            return nil
        }
        return entry.time
    }

    func saveProgress(_ time: TimeInterval, duration: TimeInterval, for url: URL) {
        guard time.isFinite else { return }
        let key = normalizedKey(for: url)
        lock.lock()
        defer { lock.unlock() }
        var map = loadCacheLocked()

        if time < 3 || (duration.isFinite && duration > 0 && duration - time < 5) {
            if map.removeValue(forKey: key) != nil {
                persistLocked(map)
            }
            return
        }

        map[key] = Entry(time: time, updatedAt: Date().timeIntervalSince1970)
        if map.count > maxEntries {
            let sorted = map.sorted { $0.value.updatedAt > $1.value.updatedAt }
            var trimmed: [String: Entry] = [:]
            for pair in sorted.prefix(maxEntries) {
                trimmed[pair.key] = pair.value
            }
            map = trimmed
        }
        persistLocked(map)
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        cache = [:]
        defaults.removeObject(forKey: storageKey)
    }
}

enum CustomPlayerOrientationManager {
    /// Browser and players allow portrait and both landscape orientations by default.
    /// System Control Center orientation lock is still respected automatically by UIKit.
    static var supportedOrientations: UIInterfaceOrientationMask = .allButUpsideDown
    private static var requestGeneration: Int = 0
    private static var lastNotifiedSupportedOrientations: UIInterfaceOrientationMask?
    private static var isDeviceOrientationUpdatesActive: Bool = false

    static func setDeviceOrientationUpdatesActive(_ active: Bool) {
        let apply = {
            guard isDeviceOrientationUpdatesActive != active else { return }
            isDeviceOrientationUpdatesActive = active
            if active {
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            } else {
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    static func resolveShouldAutoRotateToLandscape(
        settingEnabled: Bool,
        isLandscapeMedia: Bool,
        didAutoRotateForItem: Bool,
        isAlreadyLandscape: Bool
    ) -> Bool {
        settingEnabled && isLandscapeMedia && !didAutoRotateForItem && !isAlreadyLandscape
    }

    static func resolveShouldRestorePortraitOnExit(
        didForceAutoRotateFromPortrait: Bool,
        deviceIsLandscape: Bool
    ) -> Bool {
        didForceAutoRotateFromPortrait && !deviceIsLandscape
    }

    static func resolvePreferredLandscapeMask(
        for deviceOrientation: UIDeviceOrientation,
        allowLandscapeMask: Bool = true
    ) -> UIInterfaceOrientationMask {
        if allowLandscapeMask {
            return .landscape
        }
        // UIKit maps device landscapeRight <-> interface landscapeLeft and vice versa.
        if deviceOrientation == .landscapeRight {
            return .landscapeLeft
        }
        return .landscapeRight
    }

    static func resolveRestorePortraitMask(
        didForceAutoRotateFromPortrait: Bool,
        deviceOrientation: UIDeviceOrientation,
        sceneOrientation: UIInterfaceOrientation
    ) -> UIInterfaceOrientationMask? {
        guard resolveShouldRestorePortraitOnExit(
            didForceAutoRotateFromPortrait: didForceAutoRotateFromPortrait,
            deviceIsLandscape: deviceOrientation.isLandscape
        ) else {
            return nil
        }
        guard sceneOrientation.isLandscape else {
            return nil
        }
        return .portrait
    }

    static func mask(_ mask: UIInterfaceOrientationMask, contains orientation: UIInterfaceOrientation) -> Bool {
        switch orientation {
        case .portrait:
            return mask.contains(.portrait)
        case .portraitUpsideDown:
            return mask.contains(.portraitUpsideDown)
        case .landscapeLeft:
            return mask.contains(.landscapeLeft)
        case .landscapeRight:
            return mask.contains(.landscapeRight)
        default:
            return false
        }
    }

    static func describe(deviceOrientation: UIDeviceOrientation) -> String {
        switch deviceOrientation {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        case .faceUp: return "faceUp"
        case .faceDown: return "faceDown"
        case .unknown: return "unknown"
        @unknown default: return "unknown(\(deviceOrientation.rawValue))"
        }
    }

    static func describe(interfaceOrientation: UIInterfaceOrientation) -> String {
        switch interfaceOrientation {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        case .unknown: return "unknown"
        @unknown default: return "unknown(\(interfaceOrientation.rawValue))"
        }
    }

    static func describe(mask: UIInterfaceOrientationMask) -> String {
        if mask == .all { return "all" }
        if mask == .allButUpsideDown { return "allButUpsideDown" }
        if mask == .portrait { return "portrait" }
        if mask == .landscape { return "landscape" }
        var parts: [String] = []
        if mask.contains(.portrait) { parts.append("portrait") }
        if mask.contains(.landscapeLeft) { parts.append("landscapeLeft") }
        if mask.contains(.landscapeRight) { parts.append("landscapeRight") }
        if mask.contains(.portraitUpsideDown) { parts.append("portraitUpsideDown") }
        return parts.isEmpty ? "none" : parts.joined(separator: "|")
    }

    static func currentInterfaceOrientation(for viewController: UIViewController) -> UIInterfaceOrientation {
        if let scene = activeWindowScene(for: viewController) {
            return scene.interfaceOrientation
        }
        return .unknown
    }

    static func isSceneLandscape(for viewController: UIViewController) -> Bool {
        if let scene = activeWindowScene(for: viewController) {
            return scene.interfaceOrientation.isLandscape
        }
        let size = viewController.viewIfLoaded?.bounds.size ?? .zero
        return size.width > size.height
    }

    static func setPlayerMode(
        _ enabled: Bool,
        preferredMask: UIInterfaceOrientationMask? = nil,
        in viewController: UIViewController
    ) {
        _ = enabled
        supportedOrientations = .allButUpsideDown
        if let mask = preferredMask {
            requestOrientation(mask, in: viewController)
        } else if lastNotifiedSupportedOrientations != supportedOrientations {
            notifyOrientationUpdate(in: viewController)
        }
    }

    static func activeWindowScene(for viewController: UIViewController) -> UIWindowScene? {
        if let scene = viewController.viewIfLoaded?.window?.windowScene {
            return scene
        }
        if let scene = viewController.parent?.viewIfLoaded?.window?.windowScene {
            return scene
        }
        if let scene = viewController.presentingViewController?.viewIfLoaded?.window?.windowScene {
            return scene
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    static func requestOrientation(
        _ mask: UIInterfaceOrientationMask,
        in viewController: UIViewController,
        retryCount: Int = 0,
        generation: Int? = nil
    ) {
        let gen: Int
        if let existing = generation {
            gen = existing
        } else {
            requestGeneration += 1
            gen = requestGeneration
        }

        if lastNotifiedSupportedOrientations != supportedOrientations {
            notifyOrientationUpdate(in: viewController)
        }

        if #available(iOS 16.0, *) {
            // Defer geometry update to the next runloop turn so UIKit finishes the current layout pass.
            DispatchQueue.main.async { [weak viewController] in
                guard let viewController = viewController else { return }
                guard gen == requestGeneration else { return }
                guard supportedOrientations.contains(mask) else { return }
                guard let scene = activeWindowScene(for: viewController) else { return }
                if self.mask(mask, contains: scene.interfaceOrientation) {
                    return
                }
                let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
                PerformanceDebugManager.shared.recordEvent(
                    category: "rotation",
                    level: "info",
                    message: "请求旋转 -> \(describe(mask: mask)) (retry=\(retryCount), scene=\(describe(interfaceOrientation: scene.interfaceOrientation)), device=\(describe(deviceOrientation: UIDevice.current.orientation)))"
                )
                scene.requestGeometryUpdate(prefs) { [weak viewController] error in
                    let nsError = error as NSError
                    PerformanceDebugManager.shared.recordEvent(
                        category: "rotation",
                        level: "warn",
                        message: "requestGeometryUpdate失败 -> \(describe(mask: mask)): \(nsError.domain)(\(nsError.code)) \(nsError.localizedDescription)"
                    )
                    guard let viewController = viewController, retryCount < 1 else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak viewController] in
                        guard let viewController = viewController else { return }
                        guard gen == requestGeneration else { return }
                        guard supportedOrientations.contains(mask) else { return }
                        guard let currentScene = activeWindowScene(for: viewController),
                              !self.mask(mask, contains: currentScene.interfaceOrientation) else { return }
                        requestOrientation(mask, in: viewController, retryCount: retryCount + 1, generation: gen)
                    }
                }
            }
        } else {
            let target: UIInterfaceOrientation
            if mask == .landscape {
                target = (UIDevice.current.orientation == .landscapeRight) ? .landscapeLeft : .landscapeRight
            } else if mask == .landscapeRight {
                target = .landscapeRight
            } else if mask == .landscapeLeft {
                target = .landscapeLeft
            } else {
                target = .portrait
            }
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    static func notifyOrientationUpdate(in viewController: UIViewController) {
        lastNotifiedSupportedOrientations = supportedOrientations
        if #available(iOS 16.0, *) {
            var visited = Set<ObjectIdentifier>()
            func notify(_ vc: UIViewController?) {
                guard let vc = vc else { return }
                let id = ObjectIdentifier(vc)
                guard visited.insert(id).inserted else { return }
                vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                for child in vc.children {
                    notify(child)
                }
                notify(vc.presentedViewController)
            }
            notify(viewController)
            notify(viewController.parent)
            notify(viewController.presentingViewController)
            notify(viewController.viewIfLoaded?.window?.rootViewController)
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

enum CustomPlayerWindowLayout {
    static let maxWidthFraction: CGFloat = 2.0 / 3.0
    static let rightEdgeMargin: CGFloat = 10
    static let safeHorizontalMargin: CGFloat = 6
    static let safeTopMargin: CGFloat = 6
    static let safeBottomMargin: CGFloat = 8
    static let verticalCenterFraction: CGFloat = 0.34
    static let dragEdgeOutset: CGFloat = 0
    static let dragHorizontalInset: CGFloat = 44
    static let dragVerticalInset: CGFloat = 36

    static func cardSize(
        containerSize: CGSize,
        safeInsets: UIEdgeInsets,
        aspectRatio: CGFloat
    ) -> CGSize {
        let safeW = max(200, containerSize.width - safeInsets.left - safeInsets.right)
        let safeH = max(180, containerSize.height - safeInsets.top - safeInsets.bottom)
        let isLandscape = containerSize.width > containerSize.height
        let ratio = min(max(aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : (16.0 / 9.0), 0.56), 2.2)

        let maxAllowedWidth = floor(safeW * maxWidthFraction)
        let maxAllowedHeight = isLandscape ? max(136, floor(safeH * 0.65)) : max(136, floor(min(safeH * 0.42, 320)))

        var cardW = maxAllowedWidth
        var cardH = cardW / ratio
        if cardH > maxAllowedHeight {
            cardH = maxAllowedHeight
            cardW = min(maxAllowedWidth, cardH * ratio)
        }
        let minCardW = min(maxAllowedWidth, 190)
        cardW = min(maxAllowedWidth, max(minCardW, cardW))
        cardH = min(maxAllowedHeight, max(136, cardH))
        return CGSize(width: round(cardW), height: round(cardH))
    }

    static func defaultOrigin(
        containerSize: CGSize,
        safeInsets: UIEdgeInsets,
        cardSize: CGSize
    ) -> CGPoint {
        let safeRight = containerSize.width - safeInsets.right
        let safeTop = safeInsets.top
        let safeH = max(180, containerSize.height - safeInsets.top - safeInsets.bottom)
        let rawX = safeRight - cardSize.width - rightEdgeMargin
        let rawY = safeTop + safeH * verticalCenterFraction - cardSize.height * 0.5
        return clampedOrigin(
            CGPoint(x: rawX, y: rawY),
            containerSize: containerSize,
            safeInsets: safeInsets,
            cardSize: cardSize
        )
    }

    static func clampedOrigin(
        _ origin: CGPoint,
        containerSize: CGSize,
        safeInsets: UIEdgeInsets,
        cardSize: CGSize
    ) -> CGPoint {
        let minX = safeInsets.left + safeHorizontalMargin
        let maxX = max(minX, containerSize.width - safeInsets.right - cardSize.width - safeHorizontalMargin)
        let minY = safeInsets.top + safeTopMargin
        let maxY = max(minY, containerSize.height - safeInsets.bottom - cardSize.height - safeBottomMargin)
        return CGPoint(
            x: round(min(max(origin.x, minX), maxX)),
            y: round(min(max(origin.y, minY), maxY))
        )
    }

    static func isPointInDragEdge(
        _ point: CGPoint,
        bounds: CGRect,
        outset: CGFloat = dragEdgeOutset,
        horizontalInset: CGFloat = dragHorizontalInset,
        verticalInset: CGFloat = dragVerticalInset
    ) -> Bool {
        let outer = bounds.insetBy(dx: -outset, dy: -outset)
        guard outer.contains(point) else { return false }
        let inner = bounds.insetBy(dx: horizontalInset, dy: verticalInset)
        if inner.width <= 0 || inner.height <= 0 {
            return true
        }
        return !inner.contains(point)
    }
}

struct CustomPlayerExternalMediaStore {
    struct Entry: Equatable {
        let item: CustomPlayerMediaItem
        let isPlaying: Bool
    }

    static let maxFrames = 24
    static let maxItemsPerFrame = 12

    private var entriesByFrame: [String: [Entry]] = [:]
    private var frameOrder: [String] = []

    var isEmpty: Bool {
        entriesByFrame.isEmpty
    }

    @discardableResult
    mutating func update(frameKey: String, entries: [Entry]) -> Bool {
        let key = frameKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }

        var deduped: [Entry] = []
        var seenURLs = Set<URL>()
        for entry in entries {
            if seenURLs.insert(entry.item.url).inserted {
                deduped.append(entry)
                if deduped.count >= Self.maxItemsPerFrame {
                    break
                }
            }
        }

        let previous = entriesByFrame[key]
        if deduped.isEmpty {
            guard previous != nil else { return false }
            entriesByFrame.removeValue(forKey: key)
            frameOrder.removeAll { $0 == key }
            return true
        }

        if previous == deduped {
            return false
        }

        if entriesByFrame[key] == nil {
            frameOrder.append(key)
            while frameOrder.count > Self.maxFrames {
                let evicted = frameOrder.removeFirst()
                entriesByFrame.removeValue(forKey: evicted)
            }
        }
        entriesByFrame[key] = deduped
        return true
    }

    mutating func clear() {
        entriesByFrame.removeAll()
        frameOrder.removeAll()
    }

    func allEntries() -> [Entry] {
        var result: [Entry] = []
        var seenURLs = Set<URL>()
        for key in frameOrder {
            guard let list = entriesByFrame[key] else { continue }
            for entry in list {
                if seenURLs.insert(entry.item.url).inserted {
                    result.append(entry)
                }
            }
        }
        return result
    }

    func preferredItem() -> CustomPlayerMediaItem? {
        let entries = allEntries()
        guard let first = entries.first else { return nil }
        var best = first
        for entry in entries.dropFirst() {
            if entry.isPlaying && !best.isPlaying {
                best = entry
            } else if entry.isPlaying == best.isPlaying && !entry.item.isAudioOnly && best.item.isAudioOnly {
                best = entry
            }
        }
        return best.item
    }

    func allItems() -> [CustomPlayerMediaItem] {
        allEntries().map { $0.item }
    }

    func mergedCandidates(with primaryCandidates: [CustomPlayerMediaItem]) -> [CustomPlayerMediaItem] {
        var merged = primaryCandidates
        var seenURLs = Set(primaryCandidates.map { $0.url })
        for item in allItems() {
            if seenURLs.insert(item.url).inserted {
                merged.append(item)
            }
        }
        return merged
    }

    func summaryJSONString() -> String {
        let payload: [[String: Any]] = allEntries().map { entry in
            [
                "url": entry.item.url.absoluteString,
                "isAudio": entry.item.isAudioOnly,
                "isPlaying": entry.isPlaying
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

enum CustomPlayerScript {
    static func makeUserScript(interceptFullscreen: Bool, showFloatingButton: Bool) -> WKUserScript {
        WKUserScript(
            source: makeUserScriptSource(
                interceptFullscreen: interceptFullscreen,
                showFloatingButton: showFloatingButton
            ),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    static func makeSyncTimeScriptSource(time: TimeInterval) -> String {
        let safeTime = (time.isFinite && time >= 0) ? time : 0
        return """
        (function() {
            try {
                if (typeof window.__simple_player_sync_time__ === 'function') {
                    window.__simple_player_sync_time__(\(safeTime));
                }
            } catch(e) {}
        })();
        """
    }

    static func makeExternalMediaSyncScriptSource(summaryJSON: String) -> String {
        return """
        (function() {
            try {
                if (typeof window.__simple_player_set_external_media__ === 'function') {
                    window.__simple_player_set_external_media__(\(summaryJSON));
                }
            } catch(e) {}
        })();
        """
    }

    static let manualScanScriptSource: String = """
    (function() {
        try {
            if (typeof window.__simple_player_manual_scan__ === 'function') {
                return window.__simple_player_manual_scan__();
            }
            var mediaEls = document.querySelectorAll('video, audio');
            var list = [];
            var audioRegex = /\\.(mp3|m4a|aac|flac|wav|ogg|opus|oga|weba|caf|aiff)(\\?|#|$)/i;
            for (var i = 0; i < mediaEls.length; i++) {
                var el = mediaEls[i];
                var url = '';
                var mimeType = '';
                if (el.currentSrc && !el.currentSrc.startsWith('blob:') && !el.currentSrc.startsWith('data:')) {
                    url = el.currentSrc;
                } else if (el.src && !el.src.startsWith('blob:') && !el.src.startsWith('data:')) {
                    url = el.src;
                } else {
                    var srcs = el.querySelectorAll('source');
                    for (var j = 0; j < srcs.length; j++) {
                        var s = srcs[j].src || srcs[j].getAttribute('src') || '';
                        if (s && !s.startsWith('blob:') && !s.startsWith('data:')) {
                            url = s;
                            mimeType = srcs[j].getAttribute('type') || '';
                            break;
                        }
                    }
                }
                if (url) {
                    var isAudio = (el.tagName === 'AUDIO') || audioRegex.test(url) || (mimeType && mimeType.toLowerCase().indexOf('audio/') === 0);
                    if (!isAudio && el.videoWidth > 0 && el.videoHeight > 0 && Math.min(el.videoWidth, el.videoHeight) <= 480) {
                        continue;
                    }
                    list.push({
                        url: url,
                        title: document.title || '',
                        pageUrl: window.location.href || '',
                        referer: window.location.href || '',
                        origin: window.location.origin || '',
                        poster: el.poster || '',
                        currentTime: isFinite(el.currentTime) ? el.currentTime : 0,
                        duration: isFinite(el.duration) ? el.duration : 0,
                        isLive: el.duration === Infinity,
                        width: isAudio ? 0 : (el.videoWidth || Math.round(el.getBoundingClientRect().width) || 0),
                        height: isAudio ? 0 : (el.videoHeight || Math.round(el.getBoundingClientRect().height) || 0),
                        videoWidth: isAudio ? 0 : (Number(el.videoWidth) || 0),
                        videoHeight: isAudio ? 0 : (Number(el.videoHeight) || 0),
                        tagName: el.tagName,
                        mimeType: mimeType,
                        mediaKind: isAudio ? 'audio' : 'video',
                        index: i
                    });
                }
            }
            if (list.length > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                window.webkit.messageHandlers.PlayerBridge.postMessage({
                    action: 'open',
                    item: list[0],
                    candidates: list,
                    manual: true
                });
                return 'opened';
            }
            if (mediaEls.length > 0 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                window.webkit.messageHandlers.PlayerBridge.postMessage({
                    action: 'blobFallback',
                    count: mediaEls.length,
                    manual: true
                });
                return 'blob';
            }
            return 'none';
        } catch(e) {
            return 'error';
        }
    })();
    """

    static func makeUserScriptSource(
        interceptFullscreen: Bool,
        showFloatingButton: Bool,
        floatingButtonPosition: CGPoint? = nil
    ) -> String {
        let interceptFlag = interceptFullscreen ? "true" : "false"
        let buttonFlag = showFloatingButton ? "true" : "false"
        let savedPosJS: String
        if let pos = floatingButtonPosition, pos.x.isFinite, pos.y.isFinite {
            let cx = min(max(pos.x, 0), 1)
            let cy = min(max(pos.y, 0), 1)
            savedPosJS = String(format: "{x:%.4f,y:%.4f}", Double(cx), Double(cy))
        } else {
            savedPosJS = "null"
        }
        return """
        (function() {
            if (window.__simple_custom_player_installed__) {
                if (typeof window.__simple_player_update_config__ === 'function') {
                    window.__simple_player_update_config__(\(interceptFlag), \(buttonFlag), \(savedPosJS));
                }
                return;
            }
            window.__simple_custom_player_installed__ = true;

            var config = {
                interceptFullscreen: \(interceptFlag),
                showFloatingButton: \(buttonFlag)
            };
            var btnNormPos = \(savedPosJS);
            var bottomInsetPx = 24;
            var suppressClickUntil = 0;

            var AUDIO_EXT_RE = /\\.(mp3|m4a|aac|flac|wav|ogg|opus|oga|weba|caf|aiff)(\\?|#|$)/i;
            var VIDEO_EXT_RE = /\\.(m3u8|mp4|mov|m4v|webm|mkv)(\\?|#|$)/i;
            var MIN_VIDEO_SHORT_EDGE = 481;
            var PREVIEW_HOST_RE = /^(?:.*\\.)?(?:thumbs?|previews?)(?:[-.]|$)/i;
            var PREVIEW_PATH_RE = /(?:^|[/_.-])(?:previews?|video[_-]?previews?|hover[_-]?previews?|card[_-]?previews?|vidpreviews?|teasers?|storyboards?|sprites?|thumbs?|thumbnails?)(?:[/_.-]|$)/i;
            var PREVIEW_QUERY_RE = /(?:^|&)(?:(?:is_?preview|preview)=(?:1|true|yes)|(?:type|kind|role|mode)=(?:preview|hover_?preview|video_?preview|teaser|storyboard|sprite))(?:&|$)/i;
            var PREVIEW_ATTR_TOKEN_RE = /(?:^|[\\s_.-])(?:video[_-]?preview|thumb[_-]?preview|hover[_-]?preview|card[_-]?preview|preview[_-]?video|thumb[_-]?video|video[_-]?thumb|vidpreview)(?:$|[\\s_.-])/i;
            var PREVIEW_CONTAINER_SELECTOR = '[data-preview]:not([data-preview="false"]):not([data-preview="0"]),[data-is-preview="1"],[data-is-preview="true"],[data-role*="preview" i],[class*="video-preview" i],[class*="video_preview" i],[class*="thumb-preview" i],[class*="thumb__preview" i],[class*="thumb_preview" i],[class*="hover-preview" i],[class*="hover_preview" i],[class*="card-preview" i],[class*="card_preview" i],[class*="preview-video" i],[class*="preview_video" i],[class*="video-thumb" i],[class*="video_thumb" i]';
            var HIGH_RES_WORD_RE = /(?:^|[,/_?&=.-])(?:2k|4k|8k|uhd|fhd)(?=$|[,/_?&=.#-])/i;
            var RES_P_RE = /(?:^|[,/_?&=.-])(\\d{2,4})p(?=$|[,/_?&=.#-])/gi;
            var RES_WXH_RE = /(?:^|[,/_?&=.-])(\\d{2,4})x(\\d{2,4})(?=$|[,/_?&=.#-])/gi;
            var RES_QUERY_RE = /(?:^|&)(?:quality|res|resolution|height|q)=(\\d{2,4})p?(?=&|$)/gi;

            window.__simple_player_set_bottom_inset__ = function(px) {
                var next = Math.max(24, Number(px) || 24);
                if (Math.abs(next - bottomInsetPx) < 1) return;
                bottomInsetPx = next;
                applyOverlayPosition();
            };

            window.__simple_player_update_config__ = function(intercept, showBtn, pos) {
                config.interceptFullscreen = !!intercept;
                config.showFloatingButton = !!showBtn;
                if (pos && isFinite(pos.x) && isFinite(pos.y)) {
                    btnNormPos = { x: Math.min(Math.max(pos.x, 0), 1), y: Math.min(Math.max(pos.y, 0), 1) };
                    applyOverlayPosition();
                }
                if (!config.showFloatingButton) {
                    hideOverlay();
                } else {
                    scheduleUpdateOverlay();
                }
            };

            var IS_TOP_FRAME = (function() {
                try { return window.top === window; } catch(e) { return false; }
            })();

            var activeMedia = null;
            var trackedMedia = null;
            var overlayHost = null;
            var overlayBtn = null;
            var overlayStateKey = '';
            var seenMediaUrls = {};
            var lastDetectedUrls = [];
            var lastRenderedCount = 0;
            var lastRenderedIsAudio = false;
            var externalMediaList = [];
            var lastSubframeReportKey = '';
            var updateRaf = null;
            var pollTimer = null;
            var lastAutoOpenTime = 0;

            function parseCSSColor(raw) {
                if (!raw || typeof raw !== 'string') return null;
                var s = raw.trim().toLowerCase();
                if (!s || s === 'transparent' || s === 'none') return null;
                var rgb = s.match(/^rgba?\\(\\s*([\\d.]+)[,\\s]+([\\d.]+)[,\\s]+([\\d.]+)(?:[,\\s/]+([\\d.]+))?\\s*\\)$/);
                if (rgb) {
                    return {
                        r: parseFloat(rgb[1]),
                        g: parseFloat(rgb[2]),
                        b: parseFloat(rgb[3]),
                        a: rgb[4] !== undefined ? parseFloat(rgb[4]) : 1
                    };
                }
                var hex = s.match(/^#([0-9a-f]{3}|[0-9a-f]{6})$/i);
                if (hex) {
                    var h = hex[1];
                    if (h.length === 3) {
                        h = h[0] + h[0] + h[1] + h[1] + h[2] + h[2];
                    }
                    return {
                        r: parseInt(h.slice(0, 2), 16),
                        g: parseInt(h.slice(2, 4), 16),
                        b: parseInt(h.slice(4, 6), 16),
                        a: 1
                    };
                }
                return null;
            }

            function detectPageTheme() {
                try {
                    var candidates = [];
                    if (document.body && window.getComputedStyle) {
                        candidates.push(window.getComputedStyle(document.body).backgroundColor);
                    }
                    if (document.documentElement && window.getComputedStyle) {
                        candidates.push(window.getComputedStyle(document.documentElement).backgroundColor);
                    }
                    var themeMeta = document.querySelector && document.querySelector('meta[name="theme-color"]');
                    if (themeMeta) {
                        candidates.push(themeMeta.getAttribute('content'));
                    }
                    for (var i = 0; i < candidates.length; i++) {
                        var c = parseCSSColor(candidates[i]);
                        if (c && c.a > 0.15) {
                            var lum = (0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b) / 255;
                            return lum < 0.42 ? 'dark' : 'light';
                        }
                    }
                    if (document.documentElement && window.getComputedStyle) {
                        var scheme = (window.getComputedStyle(document.documentElement).colorScheme || '').toLowerCase();
                        if (scheme.indexOf('dark') !== -1 && scheme.indexOf('light') === -1) {
                            return 'dark';
                        }
                    }
                } catch(e) {}
                return 'light';
            }

            function postBridge(payload) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.PlayerBridge) {
                        window.webkit.messageHandlers.PlayerBridge.postMessage(payload);
                        return true;
                    }
                } catch(e) {}
                return false;
            }

            function isPlayableRemoteURL(u) {
                if (!u || typeof u !== 'string') return false;
                var trimmed = u.trim();
                if (!trimmed) return false;
                var lower = trimmed.toLowerCase();
                if (lower.indexOf('blob:') === 0 || lower.indexOf('data:') === 0 || lower.indexOf('javascript:') === 0 || lower.indexOf('about:') === 0) {
                    return false;
                }
                return lower.indexOf('http://') === 0 || lower.indexOf('https://') === 0 || trimmed.charAt(0) === '/' || trimmed.indexOf('./') === 0 || trimmed.indexOf('../') === 0;
            }

            function resolveAbsoluteURL(u) {
                try {
                    return new URL(u, window.location.href).href;
                } catch(e) {
                    return u;
                }
            }

            function isPreviewVideoURL(u) {
                if (!u || typeof u !== 'string') return false;
                try {
                    var parsed = new URL(u, window.location.href);
                    var host = (parsed.hostname || '').toLowerCase();
                    if (host && PREVIEW_HOST_RE.test(host)) return true;
                    var path = (parsed.pathname || '').toLowerCase();
                    if (path && PREVIEW_PATH_RE.test(path)) return true;
                    var query = (parsed.search || '').replace(/^\\?/, '').toLowerCase();
                    if (query && PREVIEW_QUERY_RE.test(query)) return true;
                } catch(e) {
                    var raw = u.split('#')[0];
                    var qIdx = raw.indexOf('?');
                    var rawPath = (qIdx >= 0 ? raw.slice(0, qIdx) : raw).toLowerCase();
                    var rawQuery = (qIdx >= 0 ? raw.slice(qIdx + 1) : '').toLowerCase();
                    if (rawPath && PREVIEW_PATH_RE.test(rawPath)) return true;
                    if (rawQuery && PREVIEW_QUERY_RE.test(rawQuery)) return true;
                }
                return false;
            }

            function parseResolutionBoundsFromURL(u) {
                if (!u || typeof u !== 'string') return null;
                var clean = u.split('#')[0].toLowerCase();
                var minRes = Infinity;
                var maxRes = 0;
                function record(val) {
                    if (val >= 100 && val <= 4320) {
                        if (val < minRes) minRes = val;
                        if (val > maxRes) maxRes = val;
                    }
                }
                if (HIGH_RES_WORD_RE.test(clean)) {
                    record(1440);
                }
                var m;
                RES_P_RE.lastIndex = 0;
                while ((m = RES_P_RE.exec(clean)) !== null) {
                    record(parseInt(m[1], 10));
                }
                RES_WXH_RE.lastIndex = 0;
                while ((m = RES_WXH_RE.exec(clean)) !== null) {
                    var a = parseInt(m[1], 10);
                    var b = parseInt(m[2], 10);
                    var shortEdge = Math.min(a, b);
                    var longEdge = Math.max(a, b);
                    if (shortEdge >= 120 && shortEdge <= 4320 && longEdge >= 160 && (longEdge / shortEdge) <= 3.2) {
                        record(shortEdge);
                    }
                }
                var qIdx = clean.indexOf('?');
                if (qIdx >= 0) {
                    var query = clean.slice(qIdx + 1);
                    RES_QUERY_RE.lastIndex = 0;
                    while ((m = RES_QUERY_RE.exec(query)) !== null) {
                        record(parseInt(m[1], 10));
                    }
                }
                if (maxRes <= 0) return null;
                return { min: minRes, max: maxRes };
            }

            function parseResolutionBoundsFromAttrs(node) {
                if (!node || typeof node.getAttribute !== 'function') return null;
                var attrNames = ['res', 'data-res', 'data-resolution', 'quality', 'data-quality', 'label', 'data-label', 'size', 'data-size'];
                var minRes = Infinity;
                var maxRes = 0;
                function record(val) {
                    if (val >= 100 && val <= 4320) {
                        if (val < minRes) minRes = val;
                        if (val > maxRes) maxRes = val;
                    }
                }
                for (var i = 0; i < attrNames.length; i++) {
                    var raw = node.getAttribute(attrNames[i]);
                    if (!raw || typeof raw !== 'string') continue;
                    var s = raw.trim().toLowerCase();
                    if (!s) continue;
                    if (HIGH_RES_WORD_RE.test(s) || s === '2k' || s === '4k' || s === '8k' || s === 'uhd' || s === 'fhd') {
                        record(1440);
                        continue;
                    }
                    var pure = s.match(/^(\\d{2,4})p?$/);
                    if (pure) {
                        record(parseInt(pure[1], 10));
                        continue;
                    }
                    var wxh = s.match(/^(\\d{2,4})x(\\d{2,4})$/);
                    if (wxh) {
                        var a = parseInt(wxh[1], 10);
                        var b = parseInt(wxh[2], 10);
                        var shortEdge = Math.min(a, b);
                        var longEdge = Math.max(a, b);
                        if (shortEdge >= 120 && shortEdge <= 4320 && longEdge >= 160 && (longEdge / shortEdge) <= 3.2) {
                            record(shortEdge);
                        }
                    }
                }
                if (maxRes <= 0) return null;
                return { min: minRes, max: maxRes };
            }

            function isLowResolutionVideoURL(u) {
                var bounds = parseResolutionBoundsFromURL(u);
                return !!(bounds && bounds.max < MIN_VIDEO_SHORT_EDGE);
            }

            function isLowResolutionVideoElement(el, url, sourceEl) {
                if (el && el.tagName === 'VIDEO') {
                    var vw = Number(el.videoWidth) || 0;
                    var vh = Number(el.videoHeight) || 0;
                    if (vw > 0 && vh > 0) {
                        return Math.min(vw, vh) < MIN_VIDEO_SHORT_EDGE;
                    }
                }
                var srcAttrBounds = parseResolutionBoundsFromAttrs(sourceEl);
                if (srcAttrBounds) {
                    return srcAttrBounds.max < MIN_VIDEO_SHORT_EDGE;
                }
                var elAttrBounds = parseResolutionBoundsFromAttrs(el);
                if (elAttrBounds) {
                    return elAttrBounds.max < MIN_VIDEO_SHORT_EDGE;
                }
                return isLowResolutionVideoURL(url);
            }

            function isPreviewVideoElement(el) {
                if (!el || el.tagName !== 'VIDEO') return false;
                try {
                    if (el.hasAttribute && el.hasAttribute('data-preview')) {
                        var dp = (el.getAttribute('data-preview') || '').trim().toLowerCase();
                        if (dp !== 'false' && dp !== '0') return true;
                    }
                    if (el.hasAttribute && el.hasAttribute('data-is-preview')) {
                        var dip = (el.getAttribute('data-is-preview') || '').trim().toLowerCase();
                        if (dip !== 'false' && dip !== '0') return true;
                    }
                    var selfMeta = [
                        el.getAttribute && el.getAttribute('data-role') || '',
                        el.className && typeof el.className === 'string' ? el.className : '',
                        el.id || ''
                    ].join(' ');
                    if (selfMeta && PREVIEW_ATTR_TOKEN_RE.test(selfMeta)) return true;
                    if (typeof el.closest === 'function' && el.closest('a[href]')) {
                        return true;
                    }
                    var hasControls = !!(el.controls || (el.hasAttribute && el.hasAttribute('controls')));
                    if (!hasControls) {
                        if (typeof el.closest === 'function' && el.closest(PREVIEW_CONTAINER_SELECTOR)) {
                            return true;
                        }
                        var isMuted = !!(el.muted || (el.hasAttribute && el.hasAttribute('muted')));
                        var isLoop = !!(el.loop || (el.hasAttribute && el.hasAttribute('loop')));
                        var dur = (typeof el.duration === 'number') ? el.duration : NaN;
                        if (isMuted && isLoop && isFinite(dur) && dur > 0 && dur <= 12) {
                            var vw = Number(el.videoWidth) || 0;
                            var vh = Number(el.videoHeight) || 0;
                            var knownHD = (vw > 0 && vh > 0 && Math.min(vw, vh) >= 700);
                            if (!knownHD) return true;
                        }
                    }
                } catch(e) {}
                return false;
            }

            function isFilteredVideoCandidate(el, url, mimeType, sourceEl) {
                if (detectKind(el, url, mimeType, '') === 'audio') return false;
                if (isPreviewVideoURL(url)) return true;
                if (el && isPreviewVideoElement(el)) return true;
                if (isLowResolutionVideoElement(el, url, sourceEl)) return true;
                return false;
            }

            function isAwaitingVideoMetadataFilter(el, url, sourceEl) {
                if (!el || el.tagName !== 'VIDEO') return false;
                var vw = Number(el.videoWidth) || 0;
                var vh = Number(el.videoHeight) || 0;
                if (vw > 0 && vh > 0) return false;
                var lowerURL = (url || '').toLowerCase();
                var isHLS = lowerURL.indexOf('.m3u8') !== -1 || lowerURL.indexOf('.m3u') !== -1;
                if (isHLS) return false;
                var srcAttrBounds = parseResolutionBoundsFromAttrs(sourceEl);
                var elAttrBounds = parseResolutionBoundsFromAttrs(el);
                var urlBounds = parseResolutionBoundsFromURL(url);
                var knownHD = (srcAttrBounds && srcAttrBounds.max >= MIN_VIDEO_SHORT_EDGE)
                    || (elAttrBounds && elAttrBounds.max >= MIN_VIDEO_SHORT_EDGE)
                    || (urlBounds && urlBounds.max >= MIN_VIDEO_SHORT_EDGE);
                if (knownHD) return false;
                var hasControls = !!(el.controls || (el.hasAttribute && el.hasAttribute('controls')));
                var isLoading = (el.networkState === 2) || !el.paused;
                return !hasControls || isLoading;
            }

            function collectElementRawVideoURLs(el, targetMap) {
                if (!el || el.tagName !== 'VIDEO' || !targetMap) return;
                try {
                    if (isPlayableRemoteURL(el.currentSrc)) {
                        targetMap[resolveAbsoluteURL(el.currentSrc)] = true;
                    }
                    if (isPlayableRemoteURL(el.src)) {
                        targetMap[resolveAbsoluteURL(el.src)] = true;
                    }
                    var attrSrc = el.getAttribute && el.getAttribute('src');
                    if (isPlayableRemoteURL(attrSrc)) {
                        targetMap[resolveAbsoluteURL(attrSrc)] = true;
                    }
                    var sources = el.querySelectorAll ? el.querySelectorAll('source') : [];
                    for (var i = 0; i < sources.length; i++) {
                        var s = sources[i].src || (sources[i].getAttribute && sources[i].getAttribute('src')) || '';
                        if (isPlayableRemoteURL(s)) {
                            targetMap[resolveAbsoluteURL(s)] = true;
                        }
                    }
                } catch(e) {}
            }

            function findPerformanceMediaFallback(blockedUrls) {
                try {
                    if (!window.performance || typeof performance.getEntriesByType !== 'function') return null;
                    var entries = performance.getEntriesByType('resource');
                    if (!entries || entries.length === 0) return null;
                    for (var i = entries.length - 1; i >= 0; i--) {
                        var name = entries[i].name || '';
                        if (!isPlayableRemoteURL(name)) continue;
                        if (blockedUrls && blockedUrls[name]) continue;
                        var lower = name.toLowerCase();
                        if (lower.indexOf('.ts') !== -1 || lower.indexOf('.m4s') !== -1) continue;
                        if (VIDEO_EXT_RE.test(name)) {
                            if (isPreviewVideoURL(name) || isLowResolutionVideoURL(name)) continue;
                            return { url: name, kind: 'video' };
                        }
                        if (AUDIO_EXT_RE.test(name)) {
                            return { url: name, kind: 'audio' };
                        }
                    }
                } catch(e) {}
                return null;
            }

            function extractSourceInfo(el, allowFiltered) {
                if (!el) return null;
                try {
                    var directURL = '';
                    if (isPlayableRemoteURL(el.currentSrc)) {
                        directURL = resolveAbsoluteURL(el.currentSrc);
                    } else if (isPlayableRemoteURL(el.src)) {
                        directURL = resolveAbsoluteURL(el.src);
                    } else {
                        var attrSrc = el.getAttribute && el.getAttribute('src');
                        if (isPlayableRemoteURL(attrSrc)) {
                            directURL = resolveAbsoluteURL(attrSrc);
                        }
                    }
                    if (directURL) {
                        if (allowFiltered || (!isFilteredVideoCandidate(el, directURL, '', null) && !isAwaitingVideoMetadataFilter(el, directURL, null))) {
                            return { url: directURL, mimeType: '' };
                        }
                    }
                    var sources = el.querySelectorAll ? el.querySelectorAll('source') : [];
                    var bestFallback = null;
                    var bestRes = -1;
                    for (var i = 0; i < sources.length; i++) {
                        var sourceEl = sources[i];
                        var s = sourceEl.src || (sourceEl.getAttribute && sourceEl.getAttribute('src')) || '';
                        if (!isPlayableRemoteURL(s)) continue;
                        var type = (sourceEl.getAttribute && sourceEl.getAttribute('type') || '').toLowerCase();
                        var abs = resolveAbsoluteURL(s);
                        if (!allowFiltered && (isFilteredVideoCandidate(el, abs, type, sourceEl) || isAwaitingVideoMetadataFilter(el, abs, sourceEl))) {
                            continue;
                        }
                        if (type.indexOf('mpegurl') !== -1 || abs.toLowerCase().indexOf('.m3u8') !== -1) {
                            return { url: abs, mimeType: type };
                        }
                        var attrBounds = parseResolutionBoundsFromAttrs(sourceEl);
                        var urlBounds = parseResolutionBoundsFromURL(abs);
                        var candidateRes = Math.max(attrBounds ? attrBounds.max : 0, urlBounds ? urlBounds.max : 0);
                        if (!bestFallback || candidateRes > bestRes) {
                            bestFallback = { url: abs, mimeType: type };
                            bestRes = candidateRes;
                        }
                    }
                    if (bestFallback) return bestFallback;
                } catch(e) {}
                return null;
            }

            function getMediaSessionMeta() {
                try {
                    var ms = navigator && navigator.mediaSession && navigator.mediaSession.metadata;
                    if (!ms) return {};
                    var art = '';
                    if (ms.artwork && ms.artwork.length > 0) {
                        var last = ms.artwork[ms.artwork.length - 1];
                        if (last && last.src) art = resolveAbsoluteURL(last.src);
                    }
                    return {
                        title: ms.title || '',
                        artist: ms.artist || '',
                        album: ms.album || '',
                        artwork: art
                    };
                } catch(e) {
                    return {};
                }
            }

            function detectKind(el, url, mimeType, fallbackKind) {
                if (fallbackKind === 'audio') return 'audio';
                if (el && el.tagName === 'AUDIO') return 'audio';
                if (mimeType && mimeType.toLowerCase().indexOf('audio/') === 0) return 'audio';
                if (url && AUDIO_EXT_RE.test(url)) return 'audio';
                return 'video';
            }

            function buildMediaItem(el, index, fallbackInfo, allowFiltered) {
                var srcInfo = extractSourceInfo(el, !!allowFiltered);
                var src = srcInfo ? srcInfo.url : (fallbackInfo ? fallbackInfo.url : '');
                if (!src) return null;
                var mimeType = srcInfo ? srcInfo.mimeType : '';
                var kind = detectKind(el, src, mimeType, fallbackInfo ? fallbackInfo.kind : '');
                if (!allowFiltered && fallbackInfo && !srcInfo && kind === 'video' && (isPreviewVideoURL(src) || isLowResolutionVideoURL(src))) {
                    return null;
                }
                var rect = el && el.getBoundingClientRect ? el.getBoundingClientRect() : { width: 0, height: 0 };
                var msMeta = getMediaSessionMeta();

                var title = '';
                try {
                    title = (el && el.getAttribute && (el.getAttribute('data-title') || el.getAttribute('title') || el.getAttribute('aria-label'))) || '';
                    if (!title && msMeta.title) title = msMeta.title;
                    if (!title) {
                        var ogTitle = document.querySelector('meta[property="og:title"]');
                        title = (ogTitle && ogTitle.getAttribute('content')) || document.title || '';
                    }
                } catch(e) {
                    title = document.title || '';
                }

                var poster = '';
                try {
                    if (el && el.poster) {
                        poster = resolveAbsoluteURL(el.poster);
                    } else if (msMeta.artwork) {
                        poster = msMeta.artwork;
                    } else if (kind === 'audio') {
                        var ogImg = document.querySelector('meta[property="og:image"]');
                        if (ogImg && ogImg.getAttribute('content')) {
                            poster = resolveAbsoluteURL(ogImg.getAttribute('content'));
                        }
                    }
                } catch(e) {}

                var dur = (el && typeof el.duration === 'number') ? el.duration : 0;
                var cur = (el && typeof el.currentTime === 'number' && isFinite(el.currentTime)) ? el.currentTime : 0;
                var intrinsicW = (kind === 'audio' || !el) ? 0 : (Number(el.videoWidth) || 0);
                var intrinsicH = (kind === 'audio' || !el) ? 0 : (Number(el.videoHeight) || 0);

                return {
                    url: src,
                    title: (title || '').trim(),
                    artist: msMeta.artist || '',
                    album: msMeta.album || '',
                    pageUrl: window.location.href || '',
                    referer: window.location.href || '',
                    origin: window.location.origin || '',
                    poster: poster,
                    currentTime: cur,
                    duration: isFinite(dur) ? dur : 0,
                    isLive: dur === Infinity,
                    width: kind === 'audio' ? 0 : (intrinsicW || Math.round(rect.width) || 0),
                    height: kind === 'audio' ? 0 : (intrinsicH || Math.round(rect.height) || 0),
                    videoWidth: intrinsicW,
                    videoHeight: intrinsicH,
                    tagName: el ? el.tagName : '',
                    mimeType: mimeType,
                    mediaKind: kind,
                    pageTheme: detectPageTheme(),
                    index: index || 0
                };
            }

            function collectAllMedia() {
                var nodes = document.querySelectorAll('video, audio');
                var items = [];
                var seen = {};
                var blockedUrls = {};
                for (var i = 0; i < nodes.length; i++) {
                    var item = buildMediaItem(nodes[i], i, null, false);
                    if (item && !seen[item.url]) {
                        seen[item.url] = true;
                        items.push(item);
                    } else if (!item) {
                        collectElementRawVideoURLs(nodes[i], blockedUrls);
                    }
                }
                if (items.length === 0 && nodes.length > 0) {
                    var perfInfo = findPerformanceMediaFallback(blockedUrls);
                    if (perfInfo) {
                        var fallbackItem = buildMediaItem(null, 0, perfInfo, false);
                        if (fallbackItem) {
                            items.push(fallbackItem);
                        }
                    }
                }
                return items;
            }

            function openCustomPlayerForMedia(el, manualTrigger, allowFiltered) {
                var now = Date.now();
                if (!manualTrigger && now - lastAutoOpenTime < 500) {
                    return true;
                }
                var permitFiltered = !!allowFiltered;
                var item = buildMediaItem(el, 0, null, permitFiltered);
                if (!item && !permitFiltered) {
                    var blockedMap = {};
                    collectElementRawVideoURLs(el, blockedMap);
                    var fallbackInfo = findPerformanceMediaFallback(blockedMap);
                    if (fallbackInfo) {
                        item = buildMediaItem(null, 0, fallbackInfo, false);
                    }
                }
                if (!item) {
                    var rawSrc = el ? (el.currentSrc || el.src || '') : '';
                    if (rawSrc.indexOf('blob:') === 0) {
                        if (IS_TOP_FRAME && externalMediaList.length > 0) {
                            return false;
                        }
                        postBridge({
                            action: 'blobFallback',
                            manual: !!manualTrigger,
                            pageUrl: window.location.href || ''
                        });
                    }
                    return false;
                }

                lastAutoOpenTime = now;
                activeMedia = el || null;
                var allCandidates = collectAllMedia();
                if (allCandidates.length === 0) {
                    allCandidates = [item];
                } else {
                    var found = false;
                    for (var i = 0; i < allCandidates.length; i++) {
                        if (allCandidates[i].url === item.url) {
                            found = true;
                            item.index = i;
                            break;
                        }
                    }
                    if (!found) {
                        allCandidates.unshift(item);
                    }
                }

                try {
                    if (el && typeof el.pause === 'function') {
                        el.pause();
                    }
                    if (el && typeof el.webkitExitFullscreen === 'function') {
                        el.webkitExitFullscreen();
                    }
                } catch(e) {}

                return postBridge({
                    action: 'open',
                    item: item,
                    candidates: allCandidates,
                    manual: !!manualTrigger,
                    allowFiltered: permitFiltered
                });
            }

            window.__simple_player_sync_time__ = function(seconds) {
                try {
                    if (!activeMedia) return;
                    if (typeof seconds === 'number' && isFinite(seconds) && seconds >= 0) {
                        var dur = activeMedia.duration;
                        if (isFinite(dur) && dur > 0) {
                            activeMedia.currentTime = Math.min(seconds, Math.max(0, dur - 0.5));
                        } else {
                            activeMedia.currentTime = seconds;
                        }
                    }
                } catch(e) {}
            };

            window.__simple_player_manual_scan__ = function() {
                var liveActive = (activeMedia && activeMedia.isConnected && extractSourceInfo(activeMedia, false)) ? activeMedia : null;
                var target = findBestVisibleMedia() || liveActive;
                if (!target) {
                    var scanFallback = collectMediaSummaries();
                    target = scanFallback.bestEl;
                }
                if (target) {
                    if (openCustomPlayerForMedia(target, true, false)) {
                        return 'opened';
                    }
                    return 'blob';
                }
                var perfInfo = findPerformanceMediaFallback(collectMediaSummaries().blockedUrls);
                if (perfInfo) {
                    var item = buildMediaItem(null, 0, perfInfo, false);
                    if (item) {
                        postBridge({
                            action: 'open',
                            item: item,
                            candidates: [item],
                            manual: true,
                            allowFiltered: false
                        });
                        return 'opened';
                    }
                }
                var rawVideos = document.getElementsByTagName('video');
                for (var r = 0; r < rawVideos.length; r++) {
                    var rSrc = rawVideos[r].currentSrc || rawVideos[r].src || '';
                    if (rSrc.indexOf('blob:') === 0 && !isPreviewVideoElement(rawVideos[r]) && !isLowResolutionVideoElement(rawVideos[r], rSrc, null)) {
                        return 'blob';
                    }
                }
                return 'none';
            };

            function findBestVisibleMedia() {
                var videos = document.getElementsByTagName('video');
                var best = null;
                var bestScore = 0;
                var vw = window.innerWidth || document.documentElement.clientWidth || 390;
                var vh = window.innerHeight || document.documentElement.clientHeight || 844;
                for (var i = 0; i < videos.length; i++) {
                    var v = videos[i];
                    if (!extractSourceInfo(v, false)) continue;
                    var rect = v.getBoundingClientRect();
                    if (rect.width < 140 || rect.height < 80) continue;
                    var visW = Math.min(rect.right, vw) - Math.max(rect.left, 0);
                    var visH = Math.min(rect.bottom, vh) - Math.max(rect.top, 0);
                    if (visW < 80 || visH < 50) continue;
                    var area = visW * visH;
                    var score = area + (!v.paused ? 1000000 : 0);
                    if (score > bestScore) {
                        bestScore = score;
                        best = v;
                    }
                }
                if (best) return best;

                var audios = document.getElementsByTagName('audio');
                for (var j = 0; j < audios.length; j++) {
                    var a = audios[j];
                    if (extractSourceInfo(a, false)) {
                        if (!a.paused) return a;
                        if (!best) best = a;
                    }
                }
                return best;
            }

            function ensureOverlay() {
                if (!IS_TOP_FRAME) return null;
                if (overlayHost && overlayHost.isConnected) {
                    return overlayHost;
                }
                if (!document.documentElement) return null;
                overlayHost = document.createElement('div');
                overlayHost.setAttribute('data-simple-player-host', '1');
                overlayHost.style.cssText = 'position:fixed;z-index:2147483646;pointer-events:none;display:block;left:16px;bottom:24px;width:auto;height:auto;';
                var shadow = overlayHost.attachShadow ? overlayHost.attachShadow({ mode: 'open' }) : overlayHost;
                var style = document.createElement('style');
                style.textContent =
                    '.sb-btn{pointer-events:auto;position:relative;display:inline-flex;align-items:center;justify-content:center;gap:8px;' +
                    'min-width:46px;height:46px;padding:0;border-radius:999px;' +
                    'border:1px solid rgba(255,255,255,0.20);' +
                    'background:rgba(46,50,58,0.68);backdrop-filter:blur(22px) saturate(155%);-webkit-backdrop-filter:blur(22px) saturate(155%);' +
                    'color:rgba(255,255,255,0.92);font:600 13.5px/1 -apple-system,BlinkMacSystemFont,sans-serif;' +
                    'box-shadow:0 8px 24px rgba(0,0,0,0.32);cursor:pointer;white-space:nowrap;touch-action:none;' +
                    'transition:background 0.22s ease,border-color 0.22s ease,box-shadow 0.22s ease;-webkit-tap-highlight-color:transparent;user-select:none;-webkit-user-select:none;}' +
                    '.sb-btn.sb-detected{padding:0 12px 0 13px;background:rgba(42,46,54,0.78);' +
                    'border:1px solid rgba(255,255,255,0.34);color:#fff;' +
                    'backdrop-filter:blur(24px) saturate(165%);-webkit-backdrop-filter:blur(24px) saturate(165%);' +
                    'box-shadow:0 10px 28px rgba(0,0,0,0.38);}' +
                    '.sb-btn.sb-detected.sb-has-new{box-shadow:0 10px 28px rgba(0,0,0,0.38),0 0 0 1px rgba(52,199,89,0.28);}' +
                    '.sb-btn:active{transform:scale(0.93);}' +
                    '.sb-icon-wrap{position:relative;display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;}' +
                    '.sb-icon{width:17px;height:17px;display:block;fill:currentColor;}' +
                    '.sb-dot{position:absolute;top:-2px;right:-3px;width:8px;height:8px;border-radius:50%;' +
                    'background:#B4BCC8;box-shadow:0 0 0 2px rgba(34,38,45,0.92);display:none;' +
                    'transition:background 0.2s ease,box-shadow 0.2s ease;}' +
                    '.sb-btn.sb-detected.sb-has-new .sb-dot{background:#34C759;box-shadow:0 0 0 2px rgba(34,38,45,0.92),0 0 8px rgba(52,199,89,0.9);}' +
                    '.sb-btn.sb-detected.sb-seen .sb-dot{background:#B4BCC8;box-shadow:0 0 0 2px rgba(34,38,45,0.92);}' +
                    '.sb-btn.sb-detected .sb-dot{display:block;}' +
                    '.sb-label{display:none;letter-spacing:0.2px;}' +
                    '.sb-btn.sb-detected .sb-label{display:inline;}' +
                    '.sb-badge{display:none;min-width:20px;height:20px;padding:0 6px;box-sizing:border-box;border-radius:999px;' +
                    'background:#fff;color:#111318;font:700 11.5px/20px -apple-system,BlinkMacSystemFont,sans-serif;text-align:center;}' +
                    '.sb-btn.sb-detected .sb-badge{display:inline-block;}';
                var btn = document.createElement('button');
                btn.type = 'button';
                btn.className = 'sb-btn';
                btn.setAttribute('aria-label', '浏览器媒体播放器');
                btn.innerHTML =
                    '<span class="sb-icon-wrap">' +
                        '<svg class="sb-icon" viewBox="0 0 16 16"><path d="M4.2 2.4l9.2 5.6-9.2 5.6V2.4z"/></svg>' +
                        '<span class="sb-dot"></span>' +
                    '</span>' +
                    '<span class="sb-label">播放</span>' +
                    '<span class="sb-badge">0</span>';
                btn.addEventListener('click', function(e) {
                    e.preventDefault();
                    e.stopPropagation();
                    if (Date.now() < suppressClickUntil) {
                        return;
                    }
                    markCurrentMediaSeen();
                    var liveTarget = (trackedMedia && trackedMedia.isConnected && extractSourceInfo(trackedMedia, false)) ? trackedMedia : findBestVisibleMedia();
                    if (liveTarget && openCustomPlayerForMedia(liveTarget, true, false)) {
                        return;
                    }
                    var result = window.__simple_player_manual_scan__();
                    if ((result === 'none' || result === 'blob') && externalMediaList.length > 0) {
                        postBridge({ action: 'openExternal', manual: true, pageUrl: window.location.href || '' });
                    } else if (result === 'none') {
                        postBridge({ action: 'noMedia', pageUrl: window.location.href || '' });
                    }
                }, true);
                var dragState = null;
                btn.addEventListener('touchstart', function(e) {
                    if (!e.touches || e.touches.length !== 1) return;
                    var t = e.touches[0];
                    var rect = overlayHost.getBoundingClientRect();
                    dragState = {
                        startX: t.clientX,
                        startY: t.clientY,
                        origLeft: rect.left,
                        origTop: rect.top,
                        width: rect.width || 96,
                        height: rect.height || 46,
                        moved: false
                    };
                    e.stopPropagation();
                }, { capture: true, passive: true });
                btn.addEventListener('touchmove', function(e) {
                    if (!dragState || !e.touches || e.touches.length !== 1) return;
                    var t = e.touches[0];
                    var dx = t.clientX - dragState.startX;
                    var dy = t.clientY - dragState.startY;
                    if (!dragState.moved && Math.hypot(dx, dy) < 14) return;
                    dragState.moved = true;
                    var vw = window.innerWidth || document.documentElement.clientWidth || 390;
                    var vh = window.innerHeight || document.documentElement.clientHeight || 844;
                    var pad = 8;
                    var maxL = Math.max(pad, vw - dragState.width - pad);
                    var maxT = Math.max(pad, vh - dragState.height - pad);
                    var nextL = Math.min(Math.max(dragState.origLeft + dx, pad), maxL);
                    var nextT = Math.min(Math.max(dragState.origTop + dy, pad), maxT);
                    overlayHost.style.left = Math.round(nextL) + 'px';
                    overlayHost.style.top = Math.round(nextT) + 'px';
                    overlayHost.style.bottom = 'auto';
                    overlayHost.style.right = 'auto';
                    btnNormPos = {
                        x: (maxL > pad) ? ((nextL - pad) / (maxL - pad)) : 0,
                        y: (maxT > pad) ? ((nextT - pad) / (maxT - pad)) : 0
                    };
                    e.preventDefault();
                    e.stopPropagation();
                }, { capture: true, passive: false });
                btn.addEventListener('touchend', function(e) {
                    e.stopPropagation();
                    if (dragState && dragState.moved) {
                        suppressClickUntil = Date.now() + 360;
                        if (btnNormPos) {
                            postBridge({ action: 'saveButtonPos', x: btnNormPos.x, y: btnNormPos.y });
                        }
                    }
                    dragState = null;
                }, true);
                btn.addEventListener('touchcancel', function() {
                    dragState = null;
                }, true);
                shadow.appendChild(style);
                shadow.appendChild(btn);
                overlayBtn = btn;
                overlayStateKey = '';
                document.documentElement.appendChild(overlayHost);
                return overlayHost;
            }

            function applyOverlayPosition() {
                if (!overlayHost) return;
                var vw = window.innerWidth || document.documentElement.clientWidth || 390;
                var vh = window.innerHeight || document.documentElement.clientHeight || 844;
                var rect = overlayHost.getBoundingClientRect();
                var w = rect.width || 96;
                var h = rect.height || 46;
                var pad = 8;
                if (!btnNormPos || !isFinite(btnNormPos.x) || !isFinite(btnNormPos.y)) {
                    overlayHost.style.left = '16px';
                    overlayHost.style.top = 'auto';
                    overlayHost.style.bottom = Math.round(bottomInsetPx) + 'px';
                    overlayHost.style.right = 'auto';
                    return;
                }
                var maxL = Math.max(pad, vw - w - pad);
                var maxT = Math.max(pad, vh - h - pad);
                var left = pad + (maxL - pad) * Math.min(Math.max(btnNormPos.x, 0), 1);
                var top = pad + (maxT - pad) * Math.min(Math.max(btnNormPos.y, 0), 1);
                // Keep dragged button lifted slightly above the mini audio bar if it would sit underneath it
                if (bottomInsetPx > 24) {
                    var safeMaxTop = Math.max(pad, vh - bottomInsetPx - h);
                    if (top > safeMaxTop) {
                        top = safeMaxTop;
                    }
                }
                overlayHost.style.left = Math.round(left) + 'px';
                overlayHost.style.top = Math.round(top) + 'px';
                overlayHost.style.bottom = 'auto';
                overlayHost.style.right = 'auto';
            }

            function hideOverlay() {
                if (overlayHost) {
                    overlayHost.style.display = 'none';
                }
            }

            function markCurrentMediaSeen() {
                for (var i = 0; i < lastDetectedUrls.length; i++) {
                    if (lastDetectedUrls[i]) {
                        seenMediaUrls[lastDetectedUrls[i]] = true;
                    }
                }
                if (trackedMedia) {
                    var tInfo = extractSourceInfo(trackedMedia);
                    if (tInfo && tInfo.url) {
                        seenMediaUrls[tInfo.url] = true;
                    }
                }
                if (lastRenderedCount > 0) {
                    renderOverlayState(lastRenderedCount, lastRenderedIsAudio, trackedMedia, false);
                }
            }

            function renderOverlayState(detectedCount, isAudio, mediaEl, hasNewMedia) {
                if (!IS_TOP_FRAME || !config.showFloatingButton || detectedCount <= 0) {
                    hideOverlay();
                    return;
                }
                var host = ensureOverlay();
                if (!host || !overlayBtn) return;
                trackedMedia = mediaEl || null;
                lastRenderedCount = detectedCount;
                lastRenderedIsAudio = isAudio;
                host.style.display = 'block';

                var stateFlag = hasNewMedia ? 'n' : 's';
                var nextKey = detectedCount + ':' + (isAudio ? 'a' : 'v') + ':' + stateFlag;
                if (overlayStateKey !== nextKey) {
                    overlayStateKey = nextKey;
                    overlayBtn.className = hasNewMedia ? 'sb-btn sb-detected sb-has-new' : 'sb-btn sb-detected sb-seen';
                    var iconSvg = isAudio
                        ? '<svg class="sb-icon" viewBox="0 0 16 16"><path d="M12.5 2.5v7.6a2.2 2.2 0 1 1-1.2-1.96V4.9L6 6.2v5.4a2.2 2.2 0 1 1-1.2-1.96V4.6l7.7-2.1z"/></svg>'
                        : '<svg class="sb-icon" viewBox="0 0 16 16"><path d="M4.2 2.4l9.2 5.6-9.2 5.6V2.4z"/></svg>';
                    var labelText = isAudio ? '音频' : '播放';
                    overlayBtn.innerHTML =
                        '<span class="sb-icon-wrap">' + iconSvg + '<span class="sb-dot"></span></span>' +
                        '<span class="sb-label">' + labelText + '</span>' +
                        '<span class="sb-badge">' + (detectedCount > 9 ? '9+' : String(detectedCount)) + '</span>';
                    overlayBtn.setAttribute('aria-label', '已嗅探到 ' + detectedCount + ' 个媒体资源，点击播放');
                }
                applyOverlayPosition();
            }

            function collectMediaSummaries() {
                var nodes = document.querySelectorAll('video, audio');
                var summaries = [];
                var seen = {};
                var blockedUrls = {};
                var bestEl = null;
                var bestIsAudio = false;
                for (var i = 0; i < nodes.length; i++) {
                    var el = nodes[i];
                    var srcInfo = extractSourceInfo(el, false);
                    if (!srcInfo || !srcInfo.url) {
                        collectElementRawVideoURLs(el, blockedUrls);
                        continue;
                    }
                    if (seen[srcInfo.url]) continue;
                    seen[srcInfo.url] = true;
                    var isAudio = detectKind(el, srcInfo.url, srcInfo.mimeType, '') === 'audio';
                    summaries.push({ url: srcInfo.url, isAudio: isAudio, el: el });
                    if (!bestEl) {
                        bestEl = el;
                        bestIsAudio = isAudio;
                    } else if (!el.paused && bestEl.paused) {
                        bestEl = el;
                        bestIsAudio = isAudio;
                    } else if (!isAudio && bestIsAudio && bestEl.paused) {
                        bestEl = el;
                        bestIsAudio = false;
                    }
                }
                return { summaries: summaries, blockedUrls: blockedUrls, bestEl: bestEl, bestIsAudio: bestIsAudio };
            }

            window.__simple_player_set_external_media__ = function(list) {
                if (!IS_TOP_FRAME) return;
                if (!Array.isArray(list)) {
                    externalMediaList = [];
                } else {
                    var normalized = [];
                    for (var i = 0; i < list.length; i++) {
                        var entry = list[i];
                        if (entry && entry.url) {
                            normalized.push({
                                url: String(entry.url),
                                isAudio: !!entry.isAudio,
                                isPlaying: !!entry.isPlaying
                            });
                        }
                    }
                    externalMediaList = normalized;
                }
                refreshPersistentOverlay();
            };

            function reportSubframeMedia(forceEmpty) {
                if (IS_TOP_FRAME) return;
                if (!config.showFloatingButton && !forceEmpty) return;
                if (forceEmpty) {
                    if (lastSubframeReportKey !== '') {
                        lastSubframeReportKey = '';
                        postBridge({ action: 'frameMedia', items: [], activeUrl: '' });
                    }
                    return;
                }
                var scan = collectMediaSummaries();
                var summaries = scan.summaries;
                var perfFallback = null;
                if (summaries.length === 0) {
                    perfFallback = findPerformanceMediaFallback(scan.blockedUrls);
                }
                var sigParts = [];
                for (var i = 0; i < summaries.length; i++) {
                    var s = summaries[i];
                    sigParts.push(s.url + '|' + (s.isAudio ? 'a' : 'v') + '|' + (!s.el.paused ? '1' : '0'));
                }
                if (summaries.length === 0 && perfFallback && perfFallback.url) {
                    sigParts.push(perfFallback.url + '|' + (perfFallback.kind === 'audio' ? 'a' : 'v') + '|0');
                }
                var nextKey = sigParts.join(';;');
                if (nextKey === lastSubframeReportKey) {
                    return;
                }
                lastSubframeReportKey = nextKey;
                if (nextKey === '') {
                    postBridge({ action: 'frameMedia', items: [], activeUrl: '' });
                    return;
                }
                var items = [];
                for (var j = 0; j < summaries.length; j++) {
                    var item = buildMediaItem(summaries[j].el, j, null, false);
                    if (item) {
                        item.isPlaying = !summaries[j].el.paused;
                        items.push(item);
                    }
                }
                if (items.length === 0 && perfFallback) {
                    var fbItem = buildMediaItem(null, 0, perfFallback, false);
                    if (fbItem) {
                        fbItem.isPlaying = false;
                        items.push(fbItem);
                    }
                }
                var activeUrl = '';
                if (scan.bestEl) {
                    var bInfo = extractSourceInfo(scan.bestEl);
                    if (bInfo && bInfo.url) activeUrl = bInfo.url;
                } else if (items.length > 0) {
                    activeUrl = items[0].url || '';
                }
                postBridge({ action: 'frameMedia', items: items, activeUrl: activeUrl });
            }

            function refreshPersistentOverlay() {
                if (!IS_TOP_FRAME) return;
                if (!config.showFloatingButton) {
                    hideOverlay();
                    return;
                }
                var scan = collectMediaSummaries();
                var summaries = scan.summaries;
                var detectedUrls = [];
                var seenUrlMap = {};
                for (var i = 0; i < summaries.length; i++) {
                    var sUrl = summaries[i].url;
                    if (sUrl && !seenUrlMap[sUrl]) {
                        seenUrlMap[sUrl] = true;
                        detectedUrls.push(sUrl);
                    }
                }
                var best = scan.bestEl;
                var isAudio = scan.bestIsAudio;
                var hasPerfFallback = false;
                if (detectedUrls.length === 0) {
                    var perfFallback = findPerformanceMediaFallback(scan.blockedUrls);
                    if (perfFallback) {
                        hasPerfFallback = true;
                        isAudio = perfFallback.kind === 'audio';
                        if (perfFallback.url && !seenUrlMap[perfFallback.url]) {
                            seenUrlMap[perfFallback.url] = true;
                            detectedUrls.push(perfFallback.url);
                        }
                    }
                }
                if (externalMediaList.length > 0) {
                    var extBest = null;
                    for (var k = 0; k < externalMediaList.length; k++) {
                        var ext = externalMediaList[k];
                        if (!ext || !ext.url) continue;
                        if (!seenUrlMap[ext.url]) {
                            seenUrlMap[ext.url] = true;
                            detectedUrls.push(ext.url);
                        }
                        if (!extBest) {
                            extBest = ext;
                        } else if (ext.isPlaying && !extBest.isPlaying) {
                            extBest = ext;
                        } else if (ext.isPlaying === extBest.isPlaying && !ext.isAudio && extBest.isAudio) {
                            extBest = ext;
                        }
                    }
                    if (!best && extBest && (hasPerfFallback ? (extBest.isPlaying || (!extBest.isAudio && isAudio)) : true)) {
                        isAudio = !!extBest.isAudio;
                    }
                }
                var count = detectedUrls.length;
                lastDetectedUrls = detectedUrls;
                var hasNewMedia = false;
                for (var j = 0; j < detectedUrls.length; j++) {
                    if (!seenMediaUrls[detectedUrls[j]]) {
                        hasNewMedia = true;
                        break;
                    }
                }
                renderOverlayState(count, isAudio, best, hasNewMedia);
            }

            function positionOverlayForMedia(el) {
                if (!IS_TOP_FRAME) {
                    reportSubframeMedia(false);
                    return;
                }
                refreshPersistentOverlay();
                if (el && !trackedMedia) {
                    trackedMedia = el;
                }
            }

            function scheduleUpdateOverlay() {
                if (!config.showFloatingButton) return;
                if (updateRaf) return;
                updateRaf = setTimeout(function() {
                    updateRaf = null;
                    if (IS_TOP_FRAME) {
                        refreshPersistentOverlay();
                    } else {
                        reportSubframeMedia(false);
                    }
                }, 350);
            }

            function findVideoInElement(el) {
                if (!el) return null;
                if (el.tagName === 'VIDEO') return el;
                if (typeof el.querySelector === 'function') {
                    var inner = el.querySelector('video');
                    if (inner) return inner;
                }
                return null;
            }

            function hookFullscreenAPIs() {
                if (window.HTMLVideoElement && HTMLVideoElement.prototype) {
                    var proto = HTMLVideoElement.prototype;
                    var origEnter = proto.webkitEnterFullscreen;
                    if (typeof origEnter === 'function') {
                        proto.webkitEnterFullscreen = function() {
                            if (config.interceptFullscreen && openCustomPlayerForMedia(this, false, true)) {
                                return;
                            }
                            return origEnter.apply(this, arguments);
                        };
                    }
                    var origEnterFS = proto.webkitEnterFullScreen;
                    if (typeof origEnterFS === 'function') {
                        proto.webkitEnterFullScreen = function() {
                            if (config.interceptFullscreen && openCustomPlayerForMedia(this, false, true)) {
                                return;
                            }
                            return origEnterFS.apply(this, arguments);
                        };
                    }
                    var origSetMode = proto.webkitSetPresentationMode;
                    if (typeof origSetMode === 'function') {
                        proto.webkitSetPresentationMode = function(mode) {
                            if (mode === 'fullscreen' && config.interceptFullscreen && openCustomPlayerForMedia(this, false, true)) {
                                return;
                            }
                            return origSetMode.apply(this, arguments);
                        };
                    }
                }

                if (window.Element && Element.prototype) {
                    var elProto = Element.prototype;
                    var origReq = elProto.requestFullscreen;
                    if (typeof origReq === 'function') {
                        elProto.requestFullscreen = function() {
                            if (config.interceptFullscreen) {
                                var v = findVideoInElement(this);
                                if (v && openCustomPlayerForMedia(v, false, true)) {
                                    return Promise.resolve();
                                }
                            }
                            return origReq.apply(this, arguments);
                        };
                    }
                    var origWebkitReq = elProto.webkitRequestFullscreen;
                    if (typeof origWebkitReq === 'function') {
                        elProto.webkitRequestFullscreen = function() {
                            if (config.interceptFullscreen) {
                                var v = findVideoInElement(this);
                                if (v && openCustomPlayerForMedia(v, false, true)) {
                                    return;
                                }
                            }
                            return origWebkitReq.apply(this, arguments);
                        };
                    }
                }
            }

            hookFullscreenAPIs();

            document.addEventListener('webkitbeginfullscreen', function(e) {
                if (!config.interceptFullscreen) return;
                var target = e.target;
                if (target && target.tagName === 'VIDEO') {
                    if (openCustomPlayerForMedia(target, false, true)) {
                        e.preventDefault();
                        e.stopPropagation();
                    }
                }
            }, true);

            function bindMediaEvents() {
                document.addEventListener('play', function(e) {
                    var t = e.target;
                    if (t && t.tagName === 'VIDEO') {
                        t.setAttribute('playsinline', 'true');
                        t.setAttribute('webkit-playsinline', 'true');
                        positionOverlayForMedia(t);
                    } else if (t && t.tagName === 'AUDIO') {
                        positionOverlayForMedia(t);
                    }
                }, true);
                document.addEventListener('loadedmetadata', function(e) {
                    var t = e.target;
                    if (t && t.tagName === 'VIDEO') {
                        t.setAttribute('playsinline', 'true');
                        t.setAttribute('webkit-playsinline', 'true');
                        scheduleUpdateOverlay();
                    } else if (t && t.tagName === 'AUDIO') {
                        scheduleUpdateOverlay();
                    }
                }, true);
                document.addEventListener('touchend', function(e) {
                    if (!config.showFloatingButton) return;
                    var t = e.target;
                    if (t && (t.tagName === 'VIDEO' || t.tagName === 'AUDIO' || (t.closest && t.closest('.video-player, .player-container, .html5-video-player, [class*="player"], [class*="audio"]')))) {
                        scheduleUpdateOverlay();
                    }
                }, { capture: true, passive: true });
                window.addEventListener('scroll', scheduleUpdateOverlay, { passive: true });
                window.addEventListener('resize', scheduleUpdateOverlay, { passive: true });
                document.addEventListener('DOMContentLoaded', scheduleUpdateOverlay, { once: true });
                window.addEventListener('load', scheduleUpdateOverlay, { once: true });
                if (IS_TOP_FRAME && !pollTimer) {
                    pollTimer = setInterval(function() {
                        if (!document.hidden && config.showFloatingButton) {
                            refreshPersistentOverlay();
                        }
                    }, 1500);
                } else if (!IS_TOP_FRAME) {
                    window.addEventListener('pagehide', function() {
                        reportSubframeMedia(true);
                    }, { passive: true });
                    if (!pollTimer) {
                        pollTimer = setInterval(function() {
                            if (!document.hidden && config.showFloatingButton) {
                                reportSubframeMedia(false);
                            }
                        }, 2500);
                    }
                }
            }

            bindMediaEvents();
        })();
        """
    }
}
