import AVFoundation
import CoreMedia
import Foundation

enum HLSVideoCodec: Equatable {
    case h264
    case hevc
}

struct HLSParsedVideoFrame {
    let payload: Data // AVCC/HVCC 4-byte length-prefixed slice NALUs
    let pts90k: Int64
    let dts90k: Int64
    let isKeyframe: Bool
}

struct HLSParsedAudioFrame {
    let payload: Data // Raw AAC frame (without ADTS header)
    let pts90k: Int64
    let sampleRate: Int
    let channelCount: Int
    let audioObjectType: Int
    let sampleRateIndex: Int
}

final class HLSTSDemuxer {
    static let packetSize = 188
    static let syncByte: UInt8 = 0x47
    private static let ptsWrap: Int64 = 1 << 33
    private static let aacSampleRates: [Int] = [
        96000, 88200, 64000, 48000, 44100, 32000,
        24000, 22050, 16000, 12000, 11025, 8000, 7350
    ]

    private(set) var pmtPID: UInt16?
    private(set) var videoPID: UInt16?
    private(set) var audioPID: UInt16?
    private(set) var videoCodec: HLSVideoCodec?

    private(set) var h264SPS: Data?
    private(set) var h264PPS: Data?
    private(set) var hevcVPS: Data?
    private(set) var hevcSPS: Data?
    private(set) var hevcPPS: Data?

    private(set) var audioSampleRate: Int = 0
    private(set) var audioChannels: Int = 0
    private(set) var audioObjectType: Int = 2
    private(set) var audioSampleRateIndex: Int = 4

    private var videoPES = Data()
    private var audioPES = Data()
    private var lastVideoPTS: Int64?
    private var lastAudioPTS: Int64?

    private var videoFramesOut: [HLSParsedVideoFrame] = []
    private var audioFramesOut: [HLSParsedAudioFrame] = []

    var hasVideoParameterSets: Bool {
        switch videoCodec {
        case .h264:
            return h264SPS != nil && h264PPS != nil
        case .hevc:
            return hevcVPS != nil && hevcSPS != nil && hevcPPS != nil
        case .none:
            return false
        }
    }

    var hasAudioConfig: Bool {
        audioSampleRate > 0 && audioChannels > 0
    }

    func feedSegment(_ data: Data) -> (video: [HLSParsedVideoFrame], audio: [HLSParsedAudioFrame]) {
        videoFramesOut.removeAll(keepingCapacity: true)
        audioFramesOut.removeAll(keepingCapacity: true)

        var offset = Self.findSyncOffset(in: data, from: 0) ?? 0
        let count = data.count
        while offset + Self.packetSize <= count {
            if data[offset] != Self.syncByte {
                guard let nextSync = Self.findSyncOffset(in: data, from: offset + 1) else {
                    break
                }
                offset = nextSync
                continue
            }
            let packet = data.subdata(in: offset..<(offset + Self.packetSize))
            parsePacket(packet)
            offset += Self.packetSize
        }

        let v = videoFramesOut
        let a = audioFramesOut
        videoFramesOut.removeAll(keepingCapacity: true)
        audioFramesOut.removeAll(keepingCapacity: true)
        return (v, a)
    }

    func flush() -> (video: [HLSParsedVideoFrame], audio: [HLSParsedAudioFrame]) {
        videoFramesOut.removeAll(keepingCapacity: true)
        audioFramesOut.removeAll(keepingCapacity: true)
        flushVideoPES()
        flushAudioPES()
        let v = videoFramesOut
        let a = audioFramesOut
        videoFramesOut.removeAll(keepingCapacity: true)
        audioFramesOut.removeAll(keepingCapacity: true)
        return (v, a)
    }

    private static func findSyncOffset(in data: Data, from start: Int) -> Int? {
        let count = data.count
        var i = start
        while i + packetSize <= count {
            if data[i] == syncByte {
                let next1 = i + packetSize
                if next1 + packetSize <= count {
                    if data[next1] == syncByte {
                        let next2 = next1 + packetSize
                        if next2 >= count || data[next2] == syncByte {
                            return i
                        }
                    }
                } else {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private func parsePacket(_ packet: Data) {
        let b1 = packet[1]
        let b2 = packet[2]
        let b3 = packet[3]
        let pusi = (b1 & 0x40) != 0
        let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
        let adaptationControl = (b3 & 0x30) >> 4

        var payloadStart = 4
        if adaptationControl == 0 || adaptationControl == 2 {
            return
        }
        if adaptationControl == 3 {
            let afLen = Int(packet[4])
            payloadStart = 5 + afLen
        }
        guard payloadStart < Self.packetSize else { return }
        let payload = packet.subdata(in: payloadStart..<Self.packetSize)

        if pid == 0x0000 {
            if pusi { parsePAT(payload) }
        } else if let pmt = pmtPID, pid == pmt {
            if pusi { parsePMT(payload) }
        } else if let vPID = videoPID, pid == vPID {
            if pusi {
                flushVideoPES()
                videoPES = payload
            } else if !videoPES.isEmpty {
                videoPES.append(payload)
            }
        } else if let aPID = audioPID, pid == aPID {
            if pusi {
                flushAudioPES()
                audioPES = payload
            } else if !audioPES.isEmpty {
                audioPES.append(payload)
            }
        }
    }

    private func parsePAT(_ payload: Data) {
        guard payload.count >= 12 else { return }
        let pointer = Int(payload[0])
        let base = 1 + pointer
        guard base + 8 <= payload.count else { return }
        guard payload[base] == 0x00 else { return }
        let sectionLen = ((Int(payload[base + 1] & 0x0F)) << 8) | Int(payload[base + 2])
        let end = min(payload.count, base + 3 + sectionLen - 4)
        var pos = base + 8
        while pos + 4 <= end {
            let progNum = (UInt16(payload[pos]) << 8) | UInt16(payload[pos + 1])
            let pid = (UInt16(payload[pos + 2] & 0x1F) << 8) | UInt16(payload[pos + 3])
            if progNum != 0 {
                pmtPID = pid
                return
            }
            pos += 4
        }
    }

    private func parsePMT(_ payload: Data) {
        guard payload.count >= 16 else { return }
        let pointer = Int(payload[0])
        let base = 1 + pointer
        guard base + 12 <= payload.count else { return }
        guard payload[base] == 0x02 else { return }
        let sectionLen = ((Int(payload[base + 1] & 0x0F)) << 8) | Int(payload[base + 2])
        let end = min(payload.count, base + 3 + sectionLen - 4)
        let progInfoLen = ((Int(payload[base + 10] & 0x0F)) << 8) | Int(payload[base + 11])
        var pos = base + 12 + progInfoLen

        while pos + 5 <= end {
            let streamType = payload[pos]
            let esPID = (UInt16(payload[pos + 1] & 0x1F) << 8) | UInt16(payload[pos + 2])
            let esInfoLen = ((Int(payload[pos + 3] & 0x0F)) << 8) | Int(payload[pos + 4])
            if streamType == 0x1B && videoPID == nil {
                videoPID = esPID
                videoCodec = .h264
            } else if streamType == 0x24 && videoPID == nil {
                videoPID = esPID
                videoCodec = .hevc
            } else if streamType == 0x0F && audioPID == nil {
                audioPID = esPID
            }
            pos += 5 + esInfoLen
        }
    }

    private func parsePESHeader(_ pes: Data) -> (payload: Data, pts: Int64?, dts: Int64?)? {
        guard pes.count >= 9,
              pes[0] == 0x00, pes[1] == 0x00, pes[2] == 0x01 else {
            return nil
        }
        let pesPacketLength = (Int(pes[4]) << 8) | Int(pes[5])
        let flags2 = pes[7]
        let headerLen = Int(pes[8])
        let payloadStart = 9 + headerLen
        let payloadEnd = pesPacketLength > 0 ? min(pes.count, 6 + pesPacketLength) : pes.count
        guard payloadStart <= payloadEnd else { return nil }

        let ptsDtsFlags = (flags2 & 0xC0) >> 6
        var pts: Int64?
        var dts: Int64?

        if (ptsDtsFlags & 0x02) != 0 && pes.count >= 14 {
            pts = Self.readTimestamp33(pes, at: 9)
        }
        if ptsDtsFlags == 0x03 && pes.count >= 19 {
            dts = Self.readTimestamp33(pes, at: 14)
        }
        let payload = pes.subdata(in: payloadStart..<payloadEnd)
        return (payload, pts, dts ?? pts)
    }

    private static func readTimestamp33(_ data: Data, at offset: Int) -> Int64 {
        let b0 = Int64(data[offset])
        let b1 = Int64(data[offset + 1])
        let b2 = Int64(data[offset + 2])
        let b3 = Int64(data[offset + 3])
        let b4 = Int64(data[offset + 4])
        return ((b0 & 0x0E) << 29) | (b1 << 22) | ((b2 & 0xFE) << 14) | (b3 << 7) | (b4 >> 1)
    }

    private static func unwrapTimestamp(_ raw: Int64, previous: Int64?) -> Int64 {
        guard let prev = previous else { return raw }
        var candidate = raw
        let halfWrap = ptsWrap / 2
        while candidate - prev < -halfWrap {
            candidate += ptsWrap
        }
        while candidate - prev > halfWrap {
            candidate -= ptsWrap
        }
        return candidate
    }

    private func flushVideoPES() {
        guard !videoPES.isEmpty, let codec = videoCodec else {
            videoPES.removeAll(keepingCapacity: true)
            return
        }
        let current = videoPES
        videoPES.removeAll(keepingCapacity: true)
        guard let parsed = parsePESHeader(current),
              let rawPTS = parsed.pts,
              let rawDTS = parsed.dts,
              !parsed.payload.isEmpty else {
            return
        }

        let pts = Self.unwrapTimestamp(rawPTS, previous: lastVideoPTS)
        let dts = Self.unwrapTimestamp(rawDTS, previous: lastVideoPTS)
        lastVideoPTS = pts

        let nalus = Self.splitAnnexBNALUs(parsed.payload)
        guard !nalus.isEmpty else { return }

        var sampleData = Data()
        var isKeyframe = false

        for nalu in nalus {
            guard !nalu.isEmpty else { continue }
            switch codec {
            case .h264:
                let nalType = nalu[0] & 0x1F
                if nalType == 7 {
                    if h264SPS == nil { h264SPS = nalu }
                    continue
                } else if nalType == 8 {
                    if h264PPS == nil { h264PPS = nalu }
                    continue
                } else if nalType == 9 || nalType == 6 {
                    continue
                }
                if nalType == 5 {
                    isKeyframe = true
                }
                if (1...5).contains(nalType) {
                    var lengthBE = UInt32(nalu.count).bigEndian
                    withUnsafeBytes(of: &lengthBE) { sampleData.append(contentsOf: $0) }
                    sampleData.append(nalu)
                }

            case .hevc:
                let nalType = (nalu[0] >> 1) & 0x3F
                if nalType == 32 {
                    if hevcVPS == nil { hevcVPS = nalu }
                    continue
                } else if nalType == 33 {
                    if hevcSPS == nil { hevcSPS = nalu }
                    continue
                } else if nalType == 34 {
                    if hevcPPS == nil { hevcPPS = nalu }
                    continue
                } else if nalType == 35 || nalType == 39 || nalType == 40 {
                    continue
                }
                if nalType == 19 || nalType == 20 || nalType == 21 {
                    isKeyframe = true
                }
                if (0...9).contains(nalType) || (16...21).contains(nalType) {
                    var lengthBE = UInt32(nalu.count).bigEndian
                    withUnsafeBytes(of: &lengthBE) { sampleData.append(contentsOf: $0) }
                    sampleData.append(nalu)
                }
            }
        }

        guard !sampleData.isEmpty else { return }
        videoFramesOut.append(HLSParsedVideoFrame(
            payload: sampleData,
            pts90k: pts,
            dts90k: dts,
            isKeyframe: isKeyframe
        ))
    }

    private func flushAudioPES() {
        guard !audioPES.isEmpty else {
            audioPES.removeAll(keepingCapacity: true)
            return
        }
        let current = audioPES
        audioPES.removeAll(keepingCapacity: true)
        guard let parsed = parsePESHeader(current),
              let rawPTS = parsed.pts,
              !parsed.payload.isEmpty else {
            return
        }

        let basePTS = Self.unwrapTimestamp(rawPTS, previous: lastAudioPTS)
        lastAudioPTS = basePTS

        let adtsFrames = Self.parseADTSFrames(parsed.payload)
        var currentPTS = basePTS
        for frame in adtsFrames {
            if audioSampleRate == 0 {
                audioSampleRate = frame.sampleRate
                audioChannels = frame.channelCount
                audioObjectType = frame.audioObjectType
                audioSampleRateIndex = frame.sampleRateIndex
            }
            audioFramesOut.append(HLSParsedAudioFrame(
                payload: frame.payload,
                pts90k: currentPTS,
                sampleRate: frame.sampleRate,
                channelCount: frame.channelCount,
                audioObjectType: frame.audioObjectType,
                sampleRateIndex: frame.sampleRateIndex
            ))
            let frameDuration90k = Int64((1024.0 * 90000.0 / Double(frame.sampleRate)).rounded())
            currentPTS += frameDuration90k
        }
    }

    static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        var result: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var i = 0
        var naluStart: Int?

        while i < count {
            var startCodeLen = 0
            if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                startCodeLen = 4
            } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                startCodeLen = 3
            }

            if startCodeLen > 0 {
                if let start = naluStart, start < i {
                    result.append(Data(bytes[start..<i]))
                }
                i += startCodeLen
                naluStart = i
            } else {
                i += 1
            }
        }

        if let start = naluStart, start < count {
            result.append(Data(bytes[start..<count]))
        }
        return result
    }

    static func parseADTSFrames(_ data: Data) -> [HLSParsedAudioFrame] {
        var frames: [HLSParsedAudioFrame] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var offset = 0

        while offset + 7 <= count {
            guard bytes[offset] == 0xFF && (bytes[offset + 1] & 0xF0) == 0xF0 else {
                offset += 1
                continue
            }
            let protectionAbsent = (bytes[offset + 1] & 0x01) != 0
            let headerLen = protectionAbsent ? 7 : 9
            let profile = Int((bytes[offset + 2] & 0xC0) >> 6)
            let srIndex = Int((bytes[offset + 2] & 0x3C) >> 2)
            let channelConfig = Int(((bytes[offset + 2] & 0x01) << 2) | ((bytes[offset + 3] & 0xC0) >> 6))
            let frameLen = (Int(bytes[offset + 3] & 0x03) << 11)
                | (Int(bytes[offset + 4]) << 3)
                | (Int(bytes[offset + 5] & 0xE0) >> 5)

            guard srIndex < aacSampleRates.count,
                  channelConfig > 0,
                  frameLen >= headerLen,
                  offset + frameLen <= count else {
                offset += 1
                continue
            }

            let rawStart = offset + headerLen
            let rawEnd = offset + frameLen
            frames.append(HLSParsedAudioFrame(
                payload: Data(bytes[rawStart..<rawEnd]),
                pts90k: 0,
                sampleRate: aacSampleRates[srIndex],
                channelCount: channelConfig,
                audioObjectType: profile + 1,
                sampleRateIndex: srIndex
            ))
            offset += frameLen
        }
        return frames
    }

    static func buildAudioSpecificConfig(audioObjectType: Int, sampleRateIndex: Int, channelConfig: Int) -> Data {
        let aot = UInt16(max(1, min(31, audioObjectType)))
        let sr = UInt16(max(0, min(12, sampleRateIndex)))
        let ch = UInt16(max(1, min(15, channelConfig)))
        let b0 = UInt8(((aot << 3) | (sr >> 1)) & 0xFF)
        let b1 = UInt8((((sr & 0x01) << 7) | (ch << 3)) & 0xFF)
        return Data([b0, b1])
    }

    static func buildESDSMagicCookie(audioObjectType: Int, sampleRateIndex: Int, channelConfig: Int) -> Data {
        let asc = buildAudioSpecificConfig(
            audioObjectType: audioObjectType,
            sampleRateIndex: sampleRateIndex,
            channelConfig: channelConfig
        )
        var data = Data([
            0x03, 0x19,             // ES_Descriptor tag=0x03, len=25
            0x00, 0x00, 0x00,       // ES_ID=0, flags=0
            0x04, 0x11,             // DecoderConfigDescriptor tag=0x04, len=17
            0x40,                   // objectTypeIndication = MPEG-4 Audio
            0x15,                   // streamType = Audio (0x05 << 2 | 1)
            0x00, 0x00, 0x00,       // bufferSizeDB
            0x00, 0x00, 0x00, 0x00, // maxBitrate
            0x00, 0x00, 0x00, 0x00, // avgBitrate
            0x05, 0x02              // DecoderSpecificInfo tag=0x05, len=2
        ])
        data.append(asc)
        data.append(contentsOf: [0x06, 0x01, 0x02]) // SLConfigDescriptor tag=0x06, len=1, predefined=2
        return data
    }

    func makeVideoFormatDescription() -> CMVideoFormatDescription? {
        guard let codec = videoCodec else { return nil }
        switch codec {
        case .h264:
            guard let sps = h264SPS, let pps = h264PPS else { return nil }
            var formatDesc: CMVideoFormatDescription?
            let status = sps.withUnsafeBytes { spsRaw -> OSStatus in
                pps.withUnsafeBytes { ppsRaw -> OSStatus in
                    guard let spsPtr = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let ppsPtr = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                    let sizes: [Int] = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
            return status == noErr ? formatDesc : nil

        case .hevc:
            guard let vps = hevcVPS, let sps = hevcSPS, let pps = hevcPPS else { return nil }
            var formatDesc: CMVideoFormatDescription?
            let status = vps.withUnsafeBytes { vpsRaw -> OSStatus in
                sps.withUnsafeBytes { spsRaw -> OSStatus in
                    pps.withUnsafeBytes { ppsRaw -> OSStatus in
                        guard let vpsPtr = vpsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let spsPtr = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let ppsPtr = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return -1
                        }
                        let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
            return status == noErr ? formatDesc : nil
        }
    }

    func makeAudioFormatDescription() -> CMAudioFormatDescription? {
        guard hasAudioConfig else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(audioSampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(audioObjectType),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(audioChannels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let cookie = Self.buildESDSMagicCookie(
            audioObjectType: audioObjectType,
            sampleRateIndex: audioSampleRateIndex,
            channelConfig: audioChannels
        )
        var formatDesc: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { rawPtr -> OSStatus in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: cookie.count,
                magicCookie: rawPtr.baseAddress,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        }
        return status == noErr ? formatDesc : nil
    }
}

enum HLSMediaExporter {
    struct ExportResult {
        let fileURL: URL
        let formatExtension: String
        let note: String?
    }

    private static let exportQueue = DispatchQueue(label: "com.example.SimpleBrowser.hls-export", qos: .userInitiated)

    static func exportOfflineHLS(
        record: OfflineHLSAssetRecord,
        directory: URL,
        destinationDirectory: URL = DownloadCoordinator.getDownloadsDirectory(),
        onProgress: @escaping (Float) -> Void,
        completion: @escaping (Result<ExportResult, Error>) -> Void
    ) {
        exportQueue.async {
            do {
                let result = try performExport(
                    record: record,
                    directory: directory,
                    destinationDirectory: destinationDirectory,
                    onProgress: { p in
                        DispatchQueue.main.async { onProgress(p) }
                    }
                )
                DispatchQueue.main.async {
                    completion(.success(result))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private static func sortedFiles(in directory: URL, prefix: String, ext: String) -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return []
        }
        return items
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension.lowercased() == ext.lowercased() }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func performExport(
        record: OfflineHLSAssetRecord,
        directory: URL,
        destinationDirectory: URL,
        onProgress: @escaping (Float) -> Void
    ) throws -> ExportResult {
        let baseName = sanitizedBaseName(record.title, fallback: record.isAudioOnly ? "audio" : "video")
        let fm = FileManager.default

        let vidInits = sortedFiles(in: directory, prefix: "vid_init_", ext: "mp4")
        let vidM4S = sortedFiles(in: directory, prefix: "vid_seg_", ext: "m4s")
        let audInits = sortedFiles(in: directory, prefix: "aud_init_", ext: "mp4")
        let audM4S = sortedFiles(in: directory, prefix: "aud_seg_", ext: "m4s")

        if !vidInits.isEmpty && !vidM4S.isEmpty {
            let ext = record.isAudioOnly ? "m4a" : "mp4"
            let finalURL = DownloadCoordinator.uniqueDestinationURL(for: "\(baseName).\(ext)", in: destinationDirectory)

            if !audInits.isEmpty && !audM4S.isEmpty {
                let tmpVid = destinationDirectory.appendingPathComponent(".tmp_exp_v_\(UUID().uuidString).mp4")
                let tmpAud = destinationDirectory.appendingPathComponent(".tmp_exp_a_\(UUID().uuidString).m4a")
                defer {
                    try? fm.removeItem(at: tmpVid)
                    try? fm.removeItem(at: tmpAud)
                }
                try concatenateFiles([vidInits[0]] + vidM4S, to: tmpVid) { p in onProgress(p * 0.4) }
                try concatenateFiles([audInits[0]] + audM4S, to: tmpAud) { p in onProgress(0.4 + p * 0.3) }
                try muxMP4TracksPassthrough(videoURL: tmpVid, audioURL: tmpAud, outputURL: finalURL)
                onProgress(1.0)
                return ExportResult(fileURL: finalURL, formatExtension: ext, note: nil)
            } else {
                try concatenateFiles([vidInits[0]] + vidM4S, to: finalURL, onProgress: onProgress)
                return ExportResult(fileURL: finalURL, formatExtension: ext, note: nil)
            }
        }

        let vidTS = sortedFiles(in: directory, prefix: "vid_seg_", ext: "ts")
        let audTS = sortedFiles(in: directory, prefix: "aud_seg_", ext: "ts")
        guard !vidTS.isEmpty else {
            throw NSError(domain: "HLSExportError", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可导出的离线分片文件"])
        }

        let targetExt = record.isAudioOnly ? "m4a" : "mp4"
        let tempOut = destinationDirectory.appendingPathComponent(".tmp_export_\(UUID().uuidString).\(targetExt)")
        defer { try? fm.removeItem(at: tempOut) }

        do {
            let finalExt = try remuxTSToMP4(
                videoSegments: vidTS,
                audioSegments: audTS,
                preferAudioOnly: record.isAudioOnly,
                tempOutputURL: tempOut,
                onProgress: onProgress
            )
            let finalURL = DownloadCoordinator.uniqueDestinationURL(for: "\(baseName).\(finalExt)", in: destinationDirectory)
            try fm.moveItem(at: tempOut, to: finalURL)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
            onProgress(1.0)
            return ExportResult(fileURL: finalURL, formatExtension: finalExt, note: nil)
        } catch {
            // Fallback to concatenated .ts so the user still gets a lossless playable file
            let fallbackURL = DownloadCoordinator.uniqueDestinationURL(for: "\(baseName).ts", in: destinationDirectory)
            try concatenateFiles(vidTS, to: fallbackURL, onProgress: onProgress)
            return ExportResult(
                fileURL: fallbackURL,
                formatExtension: "ts",
                note: "无损转封装 MP4 未成功（\(error.localizedDescription)），已回退导出为 .ts 文件，可用 Infuse / VLC 播放"
            )
        }
    }

    private static func concatenateFiles(_ sources: [URL], to outputURL: URL, onProgress: @escaping (Float) -> Void) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        fm.createFile(atPath: outputURL.path, contents: nil)
        guard let writer = try? FileHandle(forWritingTo: outputURL) else {
            throw NSError(domain: "HLSExportError", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法创建导出文件"])
        }
        defer {
            try? writer.synchronize()
            try? writer.close()
        }

        let total = max(1, sources.count)
        for (idx, src) in sources.enumerated() {
            autoreleasepool {
                if let reader = try? FileHandle(forReadingFrom: src) {
                    defer { try? reader.close() }
                    while let chunk = try? reader.read(upToCount: 262_144), !chunk.isEmpty {
                        try? writer.write(contentsOf: chunk)
                    }
                }
            }
            onProgress(Float(idx + 1) / Float(total))
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: outputURL.path)
    }

    private static func muxMP4TracksPassthrough(videoURL: URL, audioURL: URL, outputURL: URL) throws {
        let composition = AVMutableComposition()
        let vAsset = AVURLAsset(url: videoURL)
        let aAsset = AVURLAsset(url: audioURL)

        if let vTrack = vAsset.tracks(withMediaType: .video).first,
           let compV = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compV.insertTimeRange(CMTimeRange(start: .zero, duration: vAsset.duration), of: vTrack, at: .zero)
        }
        if let aTrack = aAsset.tracks(withMediaType: .audio).first,
           let compA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compA.insertTimeRange(CMTimeRange(start: .zero, duration: aAsset.duration), of: aTrack, at: .zero)
        }

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "HLSExportError", code: -3, userInfo: [NSLocalizedDescriptionKey: "无法创建音视频合并任务"])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        let sem = DispatchSemaphore(value: 0)
        exporter.exportAsynchronously {
            sem.signal()
        }
        sem.wait()

        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "HLSExportError", code: -4, userInfo: [NSLocalizedDescriptionKey: "音视频合并失败"])
        }
    }

    private static func remuxTSToMP4(
        videoSegments: [URL],
        audioSegments: [URL],
        preferAudioOnly: Bool,
        tempOutputURL: URL,
        onProgress: @escaping (Float) -> Void
    ) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: tempOutputURL.path) {
            try fm.removeItem(at: tempOutputURL)
        }

        // Pass 1: probe parameter sets & earliest timestamp from first few segments
        let probeDemux = HLSTSDemuxer()
        let probeAudioDemux = HLSTSDemuxer()
        var videoFormat: CMVideoFormatDescription?
        var audioFormat: CMAudioFormatDescription?
        var basePTS: Int64?

        let maxProbe = min(4, videoSegments.count)
        for i in 0..<maxProbe {
            let data = try Data(contentsOf: videoSegments[i])
            let res = probeDemux.feedSegment(data)
            if videoFormat == nil && probeDemux.hasVideoParameterSets {
                videoFormat = probeDemux.makeVideoFormatDescription()
            }
            if audioFormat == nil && audioSegments.isEmpty && probeDemux.hasAudioConfig {
                audioFormat = probeDemux.makeAudioFormatDescription()
            }
            for f in res.video {
                basePTS = min(basePTS ?? f.dts90k, f.dts90k)
            }
            for f in res.audio {
                basePTS = min(basePTS ?? f.pts90k, f.pts90k)
            }
            if (preferAudioOnly || videoFormat != nil) && (audioFormat != nil || (!audioSegments.isEmpty)) {
                break
            }
        }

        if audioFormat == nil && !audioSegments.isEmpty {
            let maxAudioProbe = min(4, audioSegments.count)
            for i in 0..<maxAudioProbe {
                let data = try Data(contentsOf: audioSegments[i])
                let res = probeAudioDemux.feedSegment(data)
                if audioFormat == nil && probeAudioDemux.hasAudioConfig {
                    audioFormat = probeAudioDemux.makeAudioFormatDescription()
                }
                for f in res.audio {
                    basePTS = min(basePTS ?? f.pts90k, f.pts90k)
                }
                if audioFormat != nil { break }
            }
        }

        if preferAudioOnly { videoFormat = nil }
        guard videoFormat != nil || audioFormat != nil else {
            throw NSError(domain: "HLSExportError", code: -5, userInfo: [NSLocalizedDescriptionKey: "未识别到兼容的 H.264/HEVC 或 AAC 轨道"])
        }

        let isAudioOnlyOutput = (videoFormat == nil)
        let fileType: AVFileType = isAudioOnlyOutput ? .m4a : .mp4
        let outExt = isAudioOnlyOutput ? "m4a" : "mp4"

        let writer = try AVAssetWriter(outputURL: tempOutputURL, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = true

        var videoInput: AVAssetWriterInput?
        if let vFmt = videoFormat {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vFmt)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw NSError(domain: "HLSExportError", code: -6, userInfo: [NSLocalizedDescriptionKey: "无法添加视频输出轨道"])
            }
            writer.add(input)
            videoInput = input
        }

        var audioInput: AVAssetWriterInput?
        if let aFmt = audioFormat {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFmt)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw NSError(domain: "HLSExportError", code: -7, userInfo: [NSLocalizedDescriptionKey: "无法添加音频输出轨道"])
            }
            writer.add(input)
            audioInput = input
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "HLSExportError", code: -8, userInfo: [NSLocalizedDescriptionKey: "写入器启动失败"])
        }
        writer.startSession(atSourceTime: .zero)

        let originPTS = basePTS ?? 0
        var startedVideo = false
        var lastVideoDTS: Int64 = -1
        var lastAudioPTS: Int64 = -1
        var defaultVideoDur90k: Int64 = 3000 // ~30 fps

        func waitReady(_ input: AVAssetWriterInput) -> Bool {
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing { return false }
                Thread.sleep(forTimeInterval: 0.002)
            }
            return writer.status == .writing
        }

        func appendVideoFrames(_ frames: [HLSParsedVideoFrame], format: CMVideoFormatDescription, input: AVAssetWriterInput) throws {
            for (idx, frame) in frames.enumerated() {
                if !startedVideo {
                    if frame.isKeyframe {
                        startedVideo = true
                    } else {
                        continue
                    }
                }
                let rawRelDTS = frame.dts90k - originPTS
                let relPTS = max(0, frame.pts90k - originPTS)
                var relDTS = max(0, rawRelDTS)
                if relDTS <= lastVideoDTS {
                    relDTS = lastVideoDTS + 1
                }
                let finalPTS = max(relPTS, relDTS)
                if idx + 1 < frames.count {
                    let delta = frames[idx + 1].dts90k - frame.dts90k
                    if delta > 0 && delta < 90000 {
                        defaultVideoDur90k = delta
                    }
                }
                lastVideoDTS = relDTS

                let timing = CMSampleTimingInfo(
                    duration: CMTime(value: defaultVideoDur90k, timescale: 90000),
                    presentationTimeStamp: CMTime(value: finalPTS, timescale: 90000),
                    decodeTimeStamp: CMTime(value: relDTS, timescale: 90000)
                )
                guard let sb = makeSampleBuffer(data: frame.payload, format: format, timing: timing, isVideo: true, isKeyframe: frame.isKeyframe) else {
                    continue
                }
                if !waitReady(input) {
                    throw writer.error ?? NSError(domain: "HLSExportError", code: -9, userInfo: [NSLocalizedDescriptionKey: "写入视频帧失败"])
                }
                input.append(sb)
            }
        }

        func appendAudioFrames(_ frames: [HLSParsedAudioFrame], format: CMAudioFormatDescription, input: AVAssetWriterInput) throws {
            for frame in frames {
                var relPTS = max(0, frame.pts90k - originPTS)
                if relPTS <= lastAudioPTS {
                    relPTS = lastAudioPTS + Int64((1024.0 * 90000.0 / Double(frame.sampleRate)).rounded())
                }
                lastAudioPTS = relPTS
                let dur = CMTime(value: 1024, timescale: Int32(frame.sampleRate))
                let timing = CMSampleTimingInfo(
                    duration: dur,
                    presentationTimeStamp: CMTime(value: relPTS, timescale: 90000),
                    decodeTimeStamp: .invalid
                )
                guard let sb = makeSampleBuffer(data: frame.payload, format: format, timing: timing, isVideo: false, isKeyframe: true) else {
                    continue
                }
                if !waitReady(input) {
                    throw writer.error ?? NSError(domain: "HLSExportError", code: -10, userInfo: [NSLocalizedDescriptionKey: "写入音频帧失败"])
                }
                input.append(sb)
            }
        }

        // Pass 2: stream segments one by one to keep memory tiny
        let mainDemux = HLSTSDemuxer()
        let totalSteps = max(1, videoSegments.count + (audioSegments.isEmpty ? 0 : audioSegments.count))
        var doneSteps = 0

        for segURL in videoSegments {
            try autoreleasepool {
                let data = try Data(contentsOf: segURL)
                let res = mainDemux.feedSegment(data)
                if let vFmt = videoFormat, let vIn = videoInput, !res.video.isEmpty {
                    try appendVideoFrames(res.video, format: vFmt, input: vIn)
                }
                if audioSegments.isEmpty, let aFmt = audioFormat, let aIn = audioInput, !res.audio.isEmpty {
                    try appendAudioFrames(res.audio, format: aFmt, input: aIn)
                }
            }
            doneSteps += 1
            onProgress(min(0.95, Float(doneSteps) / Float(totalSteps)))
        }

        let flushed = mainDemux.flush()
        if let vFmt = videoFormat, let vIn = videoInput, !flushed.video.isEmpty {
            try appendVideoFrames(flushed.video, format: vFmt, input: vIn)
        }
        if audioSegments.isEmpty, let aFmt = audioFormat, let aIn = audioInput, !flushed.audio.isEmpty {
            try appendAudioFrames(flushed.audio, format: aFmt, input: aIn)
        }

        if !audioSegments.isEmpty, let aFmt = audioFormat, let aIn = audioInput {
            let separateAudioDemux = HLSTSDemuxer()
            for segURL in audioSegments {
                try autoreleasepool {
                    let data = try Data(contentsOf: segURL)
                    let res = separateAudioDemux.feedSegment(data)
                    if !res.audio.isEmpty {
                        try appendAudioFrames(res.audio, format: aFmt, input: aIn)
                    }
                }
                doneSteps += 1
                onProgress(min(0.95, Float(doneSteps) / Float(totalSteps)))
            }
            let aFlush = separateAudioDemux.flush()
            if !aFlush.audio.isEmpty {
                try appendAudioFrames(aFlush.audio, format: aFmt, input: aIn)
            }
        }

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            sem.signal()
        }
        sem.wait()

        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "HLSExportError", code: -11, userInfo: [NSLocalizedDescriptionKey: "导出 MP4 封装失败"])
        }
        return outExt
    }

    private static func makeSampleBuffer(
        data: Data,
        format: CMFormatDescription,
        timing: CMSampleTimingInfo,
        isVideo: Bool,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        guard !data.isEmpty else { return nil }
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: UInt32(kCMBlockBufferAssureMemoryNowFlag),
            blockBufferOut: &blockBuffer
        )
        guard createStatus == noErr, let block = blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var timingCopy = timing
        var sampleSize = data.count
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingCopy,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        if isVideo, let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_NotSync] = !isKeyframe
        }
        return sb
    }

    private static func sanitizedBaseName(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}
