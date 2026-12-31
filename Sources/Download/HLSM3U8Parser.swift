import CommonCrypto
import Foundation

enum HLSParseError: LocalizedError {
    case emptyPlaylist
    case notM3U8Playlist
    case unsupportedDRM(String)
    case noVariantsFound
    case noSegmentsFound

    var errorDescription: String? {
        switch self {
        case .emptyPlaylist:
            return "播放列表内容为空"
        case .notM3U8Playlist:
            return "返回的不是有效 m3u8 播放列表（可能链接已失效或被拦截）"
        case .unsupportedDRM(let method):
            return "视频受加密保护（\(method)），不支持离线下载"
        case .noVariantsFound:
            return "未在播放列表中找到可用画质"
        case .noSegmentsFound:
            return "未在播放列表中找到有效视频分片"
        }
    }
}

struct HLSByteRange: Equatable {
    let length: Int64
    let offset: Int64

    var httpRangeHeaderValue: String {
        "bytes=\(offset)-\(offset + length - 1)"
    }
}

struct HLSEncryptionKey: Equatable {
    let method: String
    let url: URL
    let iv: Data?
}

struct HLSInitMap: Equatable {
    let url: URL
    let byteRange: HLSByteRange?
}

struct HLSMediaSegment: Equatable {
    let index: Int
    let sequenceNumber: Int64
    let duration: Double
    let url: URL
    let byteRange: HLSByteRange?
    let encryptionKey: HLSEncryptionKey?
    let initMapIndex: Int?
    let isDiscontinuity: Bool
    let title: String?
}

struct HLSAudioRendition: Equatable {
    let groupID: String
    let name: String
    let language: String?
    let isDefault: Bool
    let url: URL
}

struct HLSVariant: Equatable {
    let url: URL
    let bandwidth: Int64
    let averageBandwidth: Int64
    let width: Int
    let height: Int
    let codecs: String?
    let audioGroupID: String?

    var pixelCount: Int64 {
        Int64(max(0, width)) * Int64(max(0, height))
    }
}

struct HLSMasterPlaylist: Equatable {
    let variants: [HLSVariant]
    let audioRenditions: [HLSAudioRendition]

    func bestVariant() -> HLSVariant? {
        variants.max { lhs, rhs in
            if lhs.pixelCount != rhs.pixelCount {
                return lhs.pixelCount < rhs.pixelCount
            }
            let lhsRate = lhs.averageBandwidth > 0 ? lhs.averageBandwidth : lhs.bandwidth
            let rhsRate = rhs.averageBandwidth > 0 ? rhs.averageBandwidth : rhs.bandwidth
            return lhsRate < rhsRate
        }
    }

    func matchingAudioRendition(for variant: HLSVariant) -> HLSAudioRendition? {
        guard let groupID = variant.audioGroupID, !groupID.isEmpty else {
            return nil
        }
        let candidates = audioRenditions.filter { $0.groupID == groupID }
        return candidates.first(where: { $0.isDefault }) ?? candidates.first
    }
}

struct HLSMediaPlaylist: Equatable {
    let targetDuration: Int
    let mediaSequence: Int64
    let initMaps: [HLSInitMap]
    let segments: [HLSMediaSegment]
    let totalDuration: Double

    var usesFragmentedMP4: Bool {
        !initMaps.isEmpty
    }
}

enum HLSPlaylistParseResult: Equatable {
    case master(HLSMasterPlaylist)
    case media(HLSMediaPlaylist)
}

enum HLSM3U8Parser {
    static func parse(text: String, baseURL: URL) throws -> HLSPlaylistParseResult {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let lines = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else {
            throw HLSParseError.emptyPlaylist
        }
        guard lines.contains(where: { $0.hasPrefix("#EXTM3U") }) else {
            throw HLSParseError.notM3U8Playlist
        }

        let isMaster = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        if isMaster {
            let master = try parseMaster(lines: lines, baseURL: baseURL)
            return .master(master)
        } else {
            let media = try parseMedia(lines: lines, baseURL: baseURL)
            return .media(media)
        }
    }

    private static func parseMaster(lines: [String], baseURL: URL) throws -> HLSMasterPlaylist {
        var variants: [HLSVariant] = []
        var audioRenditions: [HLSAudioRendition] = []
        var pendingStreamAttrs: [String: String]?

        for line in lines {
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrStr = String(line.dropFirst("#EXT-X-MEDIA:".count))
                let attrs = parseAttributes(attrStr)
                if attrs["TYPE"]?.uppercased() == "AUDIO",
                   let groupID = attrs["GROUP-ID"],
                   let uriStr = attrs["URI"],
                   let url = resolveURL(uriStr, relativeTo: baseURL) {
                    let isDefault = attrs["DEFAULT"]?.uppercased() == "YES"
                    let name = attrs["NAME"] ?? "Audio"
                    let lang = attrs["LANGUAGE"]
                    audioRenditions.append(HLSAudioRendition(
                        groupID: groupID,
                        name: name,
                        language: lang,
                        isDefault: isDefault,
                        url: url
                    ))
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrStr = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                pendingStreamAttrs = parseAttributes(attrStr)
            } else if line.hasPrefix("#") {
                continue
            } else if let attrs = pendingStreamAttrs {
                pendingStreamAttrs = nil
                guard let url = resolveURL(line, relativeTo: baseURL) else { continue }
                let bw = Int64(attrs["BANDWIDTH"] ?? "") ?? 0
                let avgBw = Int64(attrs["AVERAGE-BANDWIDTH"] ?? "") ?? 0
                var w = 0
                var h = 0
                if let res = attrs["RESOLUTION"] {
                    let parts = res.lowercased().split(separator: "x")
                    if parts.count == 2 {
                        w = Int(parts[0]) ?? 0
                        h = Int(parts[1]) ?? 0
                    }
                }
                variants.append(HLSVariant(
                    url: url,
                    bandwidth: bw,
                    averageBandwidth: avgBw,
                    width: w,
                    height: h,
                    codecs: attrs["CODECS"],
                    audioGroupID: attrs["AUDIO"]
                ))
            }
        }

        guard !variants.isEmpty else {
            throw HLSParseError.noVariantsFound
        }
        return HLSMasterPlaylist(variants: variants, audioRenditions: audioRenditions)
    }

    private static func parseMedia(lines: [String], baseURL: URL) throws -> HLSMediaPlaylist {
        var targetDuration = 0
        var mediaSequence: Int64 = 0
        var activeKey: HLSEncryptionKey?
        var initMaps: [HLSInitMap] = []
        var activeInitMapIndex: Int?
        var segments: [HLSMediaSegment] = []

        var pendingDuration: Double?
        var pendingTitle: String?
        var pendingByteRange: HLSByteRange?
        var pendingDiscontinuity = false
        var lastByteRangeEndByURI: [String: Int64] = [:]
        var totalDuration: Double = 0

        for line in lines {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                let raw = String(line.dropFirst("#EXT-X-TARGETDURATION:".count)).trimmingCharacters(in: .whitespaces)
                if let v = Double(raw), v.isFinite {
                    targetDuration = max(targetDuration, Int(ceil(v)))
                }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let raw = String(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)).trimmingCharacters(in: .whitespaces)
                if let v = Int64(raw) {
                    mediaSequence = v
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrStr = String(line.dropFirst("#EXT-X-KEY:".count))
                let attrs = parseAttributes(attrStr)
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    activeKey = nil
                } else if method == "AES-128" {
                    if let keyFormat = attrs["KEYFORMAT"]?.lowercased(), !keyFormat.isEmpty, keyFormat != "identity" {
                        throw HLSParseError.unsupportedDRM("AES-128/\(keyFormat)")
                    }
                    guard let uri = attrs["URI"], let keyURL = resolveURL(uri, relativeTo: baseURL) else {
                        throw HLSParseError.unsupportedDRM("AES-128 密钥地址无效")
                    }
                    let iv = attrs["IV"].flatMap { parseHexIV($0) }
                    activeKey = HLSEncryptionKey(method: method, url: keyURL, iv: iv)
                } else {
                    throw HLSParseError.unsupportedDRM(method)
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrStr = String(line.dropFirst("#EXT-X-MAP:".count))
                let attrs = parseAttributes(attrStr)
                guard let uri = attrs["URI"], let mapURL = resolveURL(uri, relativeTo: baseURL) else { continue }
                let mapRange = attrs["BYTERANGE"].flatMap { parseByteRange($0, previousEnd: nil) }
                let initMap = HLSInitMap(url: mapURL, byteRange: mapRange)
                if let existingIdx = initMaps.firstIndex(of: initMap) {
                    activeInitMapIndex = existingIdx
                } else {
                    initMaps.append(initMap)
                    activeInitMapIndex = initMaps.count - 1
                }
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                pendingDiscontinuity = true
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                pendingByteRange = parseByteRange(raw, previousEnd: nil)
            } else if line.hasPrefix("#EXTINF:") {
                let rest = String(line.dropFirst("#EXTINF:".count))
                let parts = rest.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
                pendingDuration = Double(parts[0].trimmingCharacters(in: .whitespaces)) ?? 0
                if parts.count > 1 {
                    let title = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    pendingTitle = title.isEmpty ? nil : title
                } else {
                    pendingTitle = nil
                }
            } else if line.hasPrefix("#") {
                continue
            } else if let duration = pendingDuration {
                guard let segURL = resolveURL(line, relativeTo: baseURL) else {
                    pendingDuration = nil
                    pendingTitle = nil
                    pendingByteRange = nil
                    continue
                }

                var finalByteRange = pendingByteRange
                if let br = pendingByteRange {
                    if br.offset < 0 {
                        let prev = lastByteRangeEndByURI[segURL.absoluteString] ?? 0
                        finalByteRange = HLSByteRange(length: br.length, offset: prev)
                    }
                    if let resolved = finalByteRange {
                        lastByteRangeEndByURI[segURL.absoluteString] = resolved.offset + resolved.length
                    }
                }

                let idx = segments.count
                let clampedDur = (duration.isFinite && duration > 0) ? duration : 0
                totalDuration += clampedDur
                segments.append(HLSMediaSegment(
                    index: idx,
                    sequenceNumber: mediaSequence + Int64(idx),
                    duration: clampedDur,
                    url: segURL,
                    byteRange: finalByteRange,
                    encryptionKey: activeKey,
                    initMapIndex: activeInitMapIndex,
                    isDiscontinuity: pendingDiscontinuity,
                    title: pendingTitle
                ))
                pendingDuration = nil
                pendingTitle = nil
                pendingByteRange = nil
                pendingDiscontinuity = false
            }
        }

        guard !segments.isEmpty else {
            throw HLSParseError.noSegmentsFound
        }

        let maxSegDur = Int(ceil(segments.map(\.duration).max() ?? 0))
        let finalTarget = max(1, max(targetDuration, maxSegDur))

        return HLSMediaPlaylist(
            targetDuration: finalTarget,
            mediaSequence: mediaSequence,
            initMaps: initMaps,
            segments: segments,
            totalDuration: totalDuration
        )
    }

    static func rewriteMediaPlaylist(
        playlist: HLSMediaPlaylist,
        segmentFilenames: [String],
        initMapFilenames: [Int: String]
    ) -> String {
        var out: [String] = []
        out.append("#EXTM3U")
        out.append(playlist.usesFragmentedMP4 ? "#EXT-X-VERSION:7" : "#EXT-X-VERSION:3")
        out.append("#EXT-X-PLAYLIST-TYPE:VOD")
        out.append("#EXT-X-TARGETDURATION:\(playlist.targetDuration)")
        out.append("#EXT-X-MEDIA-SEQUENCE:0")

        var lastInitMapIndex: Int?
        for (idx, seg) in playlist.segments.enumerated() {
            if seg.isDiscontinuity {
                out.append("#EXT-X-DISCONTINUITY")
            }
            if let mapIdx = seg.initMapIndex, mapIdx != lastInitMapIndex, let mapName = initMapFilenames[mapIdx] {
                out.append("#EXT-X-MAP:URI=\"\(mapName)\"")
                lastInitMapIndex = mapIdx
            }
            let durStr = String(format: "%.6f", max(0.001, seg.duration))
            out.append("#EXTINF:\(durStr),")
            out.append(segmentFilenames[idx])
        }
        out.append("#EXT-X-ENDLIST")
        return out.joined(separator: "\n") + "\n"
    }

    static func rewriteMasterPlaylist(
        videoPlaylistFilename: String,
        audioPlaylistFilename: String,
        audioName: String,
        language: String?,
        bandwidth: Int64,
        width: Int,
        height: Int,
        codecs: String?
    ) -> String {
        var out: [String] = ["#EXTM3U"]
        let safeName = audioName.replacingOccurrences(of: "\"", with: "")
        var mediaAttrs: [String] = [
            "TYPE=AUDIO",
            "GROUP-ID=\"audio\"",
            "NAME=\"\(safeName)\"",
            "DEFAULT=YES",
            "AUTOSELECT=YES",
            "URI=\"\(audioPlaylistFilename)\""
        ]
        if let lang = language, !lang.isEmpty {
            mediaAttrs.append("LANGUAGE=\"\(lang)\"")
        }
        out.append("#EXT-X-MEDIA:\(mediaAttrs.joined(separator: ","))")

        var streamAttrs: [String] = [
            "BANDWIDTH=\(max(128_000, bandwidth))",
            "AUDIO=\"audio\""
        ]
        if width > 0 && height > 0 {
            streamAttrs.append("RESOLUTION=\(width)x\(height)")
        }
        if let codecs = codecs, !codecs.isEmpty {
            streamAttrs.append("CODECS=\"\(codecs)\"")
        }
        out.append("#EXT-X-STREAM-INF:\(streamAttrs.joined(separator: ","))")
        out.append(videoPlaylistFilename)
        return out.joined(separator: "\n") + "\n"
    }

    static func parseAttributes(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var readingKey = true
        var inQuotes = false
        var escaped = false

        for ch in raw {
            if readingKey {
                if ch == "=" {
                    readingKey = false
                } else if ch != "," {
                    key.append(ch)
                }
            } else if inQuotes {
                if escaped {
                    value.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inQuotes = false
                } else {
                    value.append(ch)
                }
            } else {
                if ch == "\"" && value.isEmpty {
                    inQuotes = true
                } else if ch == "," {
                    let trimmedKey = key.trimmingCharacters(in: .whitespaces).uppercased()
                    if !trimmedKey.isEmpty {
                        result[trimmedKey] = value.trimmingCharacters(in: .whitespaces)
                    }
                    key = ""
                    value = ""
                    readingKey = true
                } else {
                    value.append(ch)
                }
            }
        }

        let trimmedKey = key.trimmingCharacters(in: .whitespaces).uppercased()
        if !trimmedKey.isEmpty {
            result[trimmedKey] = value.trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    static func parseByteRange(_ raw: String, previousEnd: Int64?) -> HLSByteRange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let length = Int64(parts[0]), length > 0 else { return nil }
        if parts.count == 2, let offset = Int64(parts[1]), offset >= 0 {
            return HLSByteRange(length: length, offset: offset)
        }
        return HLSByteRange(length: length, offset: previousEnd ?? -1)
    }

    static func resolveURL(_ uriString: String, relativeTo baseURL: URL) -> URL? {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        if trimmed.hasPrefix("//"), let scheme = baseURL.scheme {
            return URL(string: "\(scheme):\(trimmed)")
        }
        return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
    }

    static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hex.hasPrefix("0x") {
            hex = String(hex.dropFirst(2))
        }
        guard !hex.isEmpty, hex.count <= 32 else { return nil }
        let padded = String(repeating: "0", count: max(0, 32 - hex.count)) + hex
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var idx = padded.startIndex
        while idx < padded.endIndex {
            let nextIdx = padded.index(idx, offsetBy: 2)
            guard let byte = UInt8(padded[idx..<nextIdx], radix: 16) else { return nil }
            bytes.append(byte)
            idx = nextIdx
        }
        return Data(bytes)
    }

    static func sequenceIV(for sequenceNumber: Int64) -> Data {
        var value = sequenceNumber.bigEndian
        var data = Data(repeating: 0, count: 8)
        withUnsafeBytes(of: &value) { raw in
            data.append(contentsOf: raw)
        }
        return data
    }
}

enum HLSDecryptor {
    static func decryptAES128CBC(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            return nil
        }
        if data.isEmpty {
            return data
        }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var decryptedLength: size_t = 0
        let capacity = output.count

        let status = output.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            key.count,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress,
                            data.count,
                            outPtr.baseAddress,
                            capacity,
                            &decryptedLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            return nil
        }
        output.removeSubrange(decryptedLength..<output.count)
        return output
    }
}
