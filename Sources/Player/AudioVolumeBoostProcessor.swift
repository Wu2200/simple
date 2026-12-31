import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox

// MARK: - CoreAudio MTAudioProcessingTap C Callbacks

private func boostTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    tapStorageOut.pointee = clientInfo
}

private func boostTapFinalize(tap: MTAudioProcessingTap) {}

private func boostTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {}

private func boostTapUnprepare(tap: MTAudioProcessingTap) {}

private func boostTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }

    let clientInfo = MTAudioProcessingTapGetStorage(tap)
    let processor = Unmanaged<AudioVolumeBoostProcessor>.fromOpaque(clientInfo).takeUnretainedValue()
    processor.processBufferList(bufferListInOut, frames: Int(numberFramesOut.pointee))
}

// MARK: - Volume Breakthrough Boost Processor (ported from AudioBooster)

final class AudioVolumeBoostProcessor {
    static let shared = AudioVolumeBoostProcessor()
    static let minMultiplier: Float = 1.0
    static let maxMultiplier: Float = 8.0
    static let presetMultipliers: [Float] = [1.0, 2.0, 3.0, 4.0, 6.0, 8.0]
    static let limiterThreshold: Float = 0.72

    // Read lock-free from the real-time audio render thread
    var boostMultiplier: Float = 1.0
    var isLimiterEnabled: Bool = true

    private init() {}

    static func clampedMultiplier(_ value: Float) -> Float {
        guard value.isFinite else { return minMultiplier }
        return min(max(value, minMultiplier), maxMultiplier)
    }

    static func formatMultiplier(_ value: Float) -> String {
        let clamped = clampedMultiplier(value)
        if abs(clamped - round(clamped)) < 0.01 {
            return "\(Int(round(clamped)))×"
        }
        return String(format: "%.1f×", clamped)
    }

    static func decibelString(for value: Float) -> String {
        let clamped = clampedMultiplier(value)
        guard clamped > 1.0 else { return "0 dB" }
        let db = 20.0 * log10(Double(clamped))
        return String(format: "+%.1f dB", db)
    }

    /// Amplifies a PCM sample and applies AudioBooster's hyperbolic-tangent soft limiter above 0.72.
    @inline(__always)
    static func applyGainAndSoftLimit(_ sample: Float, boost: Float, limiterEnabled: Bool = true) -> Float {
        let amplified = sample * boost
        guard limiterEnabled else {
            return max(-1.0, min(1.0, amplified))
        }
        let threshold = limiterThreshold
        if amplified > threshold {
            return threshold + (1.0 - threshold) * tanhf((amplified - threshold) / (1.0 - threshold))
        } else if amplified < -threshold {
            return -threshold + (1.0 - threshold) * tanhf((amplified + threshold) / (1.0 - threshold))
        }
        return amplified
    }

    func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            init: boostTapInit,
            finalize: boostTapFinalize,
            prepare: boostTapPrepare,
            unprepare: boostTapUnprepare,
            process: boostTapProcess
        )

        #if compiler(>=6.2)
        var tap: MTAudioProcessingTap?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects,
            &tap
        )
        guard err == noErr, let tap = tap else { return nil }
        return tap
        #else
        var unmanagedTap: Unmanaged<MTAudioProcessingTap>?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects,
            &unmanagedTap
        )
        guard err == noErr, let tap = unmanagedTap?.takeRetainedValue() else { return nil }
        return tap
        #endif
    }

    func attach(to item: AVPlayerItem) {
        if item.audioMix != nil { return }
        guard let tap = makeTap() else { return }
        item.asset.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak item] in
            guard let currentItem = item else { return }
            let audioTracks = currentItem.asset.tracks(withMediaType: .audio)
            guard !audioTracks.isEmpty else { return }

            let audioMix = AVMutableAudioMix()
            var params: [AVMutableAudioMixInputParameters] = []
            for track in audioTracks {
                let inputParams = AVMutableAudioMixInputParameters(track: track)
                inputParams.audioTapProcessor = tap
                inputParams.setVolume(1.0, at: .zero)
                params.append(inputParams)
            }
            audioMix.inputParameters = params

            DispatchQueue.main.async {
                guard currentItem.audioMix == nil else { return }
                currentItem.audioMix = audioMix
            }
        }
    }

    func processBufferList(_ bufferListInOut: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let boost = Self.clampedMultiplier(boostMultiplier)
        guard frames > 0, abs(boost - 1.0) > 0.001 else { return }

        let useLimiter = isLimiterEnabled
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)

        if buffers.count >= 2,
           let ptrL = buffers[0].mData?.assumingMemoryBound(to: Float.self),
           let ptrR = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<frames {
                ptrL[i] = Self.applyGainAndSoftLimit(ptrL[i], boost: boost, limiterEnabled: useLimiter)
                ptrR[i] = Self.applyGainAndSoftLimit(ptrR[i], boost: boost, limiterEnabled: useLimiter)
            }
        } else if buffers.count == 1,
                  let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
            let channels = Int(buffers[0].mNumberChannels)
            let totalSamples = frames * max(1, channels)
            for i in 0..<totalSamples {
                ptr[i] = Self.applyGainAndSoftLimit(ptr[i], boost: boost, limiterEnabled: useLimiter)
            }
        }
    }
}
