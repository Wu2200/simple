import Foundation
import UIKit

struct SubtitleCue: Equatable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

enum CustomPlayerSubtitleParser {
    static let supportedExtensions: Set<String> = ["srt", "vtt", "ass", "ssa"]

    static func isSubtitleFile(url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func loadSubtitleFile(at url: URL) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: url)
        let content = decodeText(from: data)
        return parse(content: content, fileExtension: url.pathExtension)
    }

    static func decodeText(from data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return stripBOM(utf8)
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return stripBOM(utf16)
        }
        let gb18030Raw = CFStringEncodings.GB_18030_2000.rawValue
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(gb18030Raw)))
        if let gb = String(data: data, encoding: gbEncoding) {
            return stripBOM(gb)
        }
        if let sjis = String(data: data, encoding: .shiftJIS) {
            return stripBOM(sjis)
        }
        return stripBOM(String(data: data, encoding: .isoLatin1) ?? "")
    }

    private static func stripBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    static func parse(content rawContent: String, fileExtension: String) -> [SubtitleCue] {
        let normalized = stripBOM(rawContent)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let ext = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let rawCues: [SubtitleCue]
        if ext == "ass" || ext == "ssa" || normalized.contains("[Events]") {
            rawCues = parseASS(normalized)
        } else if ext == "vtt" || normalized.hasPrefix("WEBVTT") {
            rawCues = parseSRTOrVTT(normalized, isVTT: true)
        } else {
            rawCues = parseSRTOrVTT(normalized, isVTT: false)
        }

        return rawCues
            .filter { !$0.text.isEmpty && $0.end > $0.start }
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }
    }

    private static func parseSRTOrVTT(_ text: String, isVTT: Bool) -> [SubtitleCue] {
        let blocks = text.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard !lines.isEmpty else { continue }

            let first = lines[0]
            if isVTT && (first.hasPrefix("WEBVTT") || first.hasPrefix("NOTE") || first.hasPrefix("STYLE") || first.hasPrefix("REGION")) {
                continue
            }

            guard let timeLineIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }

            let timeParts = lines[timeLineIndex].components(separatedBy: "-->")
            guard timeParts.count >= 2 else { continue }
            let startToken = timeParts[0].trimmingCharacters(in: .whitespaces)
            let endToken = timeParts[1]
                .trimmingCharacters(in: .whitespaces)
                .components(separatedBy: .whitespaces)
                .first ?? ""

            guard let start = parseTimestamp(startToken),
                  let end = parseTimestamp(endToken),
                  end > start else {
                continue
            }

            let bodyLines = lines[(timeLineIndex + 1)...].filter { !$0.isEmpty }
            guard !bodyLines.isEmpty else { continue }
            let cleaned = stripInlineMarkup(bodyLines.joined(separator: "\n"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var inEvents = false
        var startIdx = 1
        var endIdx = 2
        var textIdx = 9
        var columnCount = 10
        var cues: [SubtitleCue] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inEvents = (line.lowercased() == "[events]")
                continue
            }
            guard inEvents else { continue }

            let lower = line.lowercased()
            if lower.hasPrefix("format:") {
                let fields = line.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = fields.firstIndex(of: "start"),
                   let e = fields.firstIndex(of: "end"),
                   let t = fields.firstIndex(of: "text") {
                    startIdx = s
                    endIdx = e
                    textIdx = t
                    columnCount = fields.count
                }
                continue
            }

            guard lower.hasPrefix("dialogue:") else { continue }
            let payload = String(line.dropFirst("dialogue:".count))
            let parts = splitASSFields(payload, expectedCount: max(columnCount, textIdx + 1))
            guard parts.count > textIdx, parts.count > max(startIdx, endIdx) else { continue }

            guard let start = parseTimestamp(parts[startIdx]),
                  let end = parseTimestamp(parts[endIdx]),
                  end > start else {
                continue
            }

            let rawText = parts[textIdx]
            if rawText.contains("\\p1") || rawText.contains("\\p2") {
                continue
            }
            let cleaned = cleanASSText(rawText)
            if !cleaned.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func splitASSFields(_ payload: String, expectedCount: Int) -> [String] {
        guard expectedCount > 1 else { return [payload] }
        var fields: [String] = []
        fields.reserveCapacity(expectedCount)
        var start = payload.startIndex
        var commaCount = 0

        while commaCount < expectedCount - 1, let commaIdx = payload[start...].firstIndex(of: ",") {
            fields.append(String(payload[start..<commaIdx]).trimmingCharacters(in: .whitespaces))
            start = payload.index(after: commaIdx)
            commaCount += 1
        }
        fields.append(String(payload[start...]).trimmingCharacters(in: .whitespaces))
        return fields
    }

    private static func cleanASSText(_ raw: String) -> String {
        var text = raw
        if let braceRegex = try? NSRegularExpression(pattern: "\\{[^}]*\\}", options: []) {
            text = braceRegex.stringByReplacingMatches(
                in: text,
                options: [],
                range: NSRange(location: 0, length: text.utf16.count),
                withTemplate: ""
            )
        }
        text = text
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        return stripInlineMarkup(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripInlineMarkup(_ raw: String) -> String {
        guard raw.contains("<") else { return raw }
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            return tagRegex.stringByReplacingMatches(
                in: raw,
                options: [],
                range: NSRange(location: 0, length: raw.utf16.count),
                withTemplate: ""
            )
        }
        return raw
    }

    static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":")
        if parts.count == 3 {
            guard let h = Double(parts[0]),
                  let m = Double(parts[1]),
                  let s = Double(parts[2]),
                  h >= 0, m >= 0, s >= 0 else { return nil }
            return h * 3600 + m * 60 + s
        } else if parts.count == 2 {
            guard let m = Double(parts[0]),
                  let s = Double(parts[1]),
                  m >= 0, s >= 0 else { return nil }
            return m * 60 + s
        }
        return nil
    }

    static func activeText(in cues: [SubtitleCue], at playbackTime: TimeInterval, offset: TimeInterval = 0) -> String? {
        guard !cues.isEmpty, playbackTime.isFinite else { return nil }
        let target = playbackTime - offset

        // Binary search to locate the first cue that starts after target, then walk backward.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= target {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var activeLines: [String] = []
        var idx = low - 1
        let maxLookback = max(0, idx - 24)
        while idx >= maxLookback {
            let cue = cues[idx]
            if cue.start <= target && target <= cue.end {
                activeLines.append(cue.text)
            }
            if idx == 0 { break }
            idx -= 1
        }
        guard !activeLines.isEmpty else { return nil }
        return activeLines.reversed().joined(separator: "\n")
    }

    static func collectSubtitleFiles(in rootDirectory: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var results: [URL] = []
        for case let fileURL as URL in enumerator {
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDir && isSubtitleFile(url: fileURL) {
                results.append(fileURL)
            }
        }
        return results
    }

    static func matchScore(mediaTitle: String, candidateName: String) -> Int {
        let cleanMedia = mediaTitle.lowercased()
        let cleanCand = candidateName.lowercased()
        if cleanMedia == cleanCand { return 100 }
        if cleanCand.contains(cleanMedia) || cleanMedia.contains(cleanCand) { return 70 }

        let mediaTokens = Set(
            cleanMedia.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
        )
        let candTokens = Set(
            cleanCand.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
        )
        return mediaTokens.intersection(candTokens).count * 10
    }

    static func rankedSubtitles(for mediaTitle: String, in rootDirectory: URL) -> [URL] {
        let all = collectSubtitleFiles(in: rootDirectory)
        return all.sorted { lhs, rhs in
            let s1 = matchScore(mediaTitle: mediaTitle, candidateName: lhs.deletingPathExtension().lastPathComponent)
            let s2 = matchScore(mediaTitle: mediaTitle, candidateName: rhs.deletingPathExtension().lastPathComponent)
            if s1 != s2 { return s1 > s2 }
            return lhs.lastPathComponent.localizedCaseInsensitiveCompare(rhs.lastPathComponent) == .orderedAscending
        }
    }
}
