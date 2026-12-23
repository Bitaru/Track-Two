import AudioToolbox
import Foundation

struct IndependentAccumulator {
    var buffers: UInt64 = 0
    var frames: UInt64 = 0
    var zeros: UInt64 = 0
    var nonzeros: UInt64 = 0
    var sumSquares = 0.0
    var peak = 0.0
    var format: String?
    private(set) var formatGeneration: UInt64 = 0
    private(set) var formatIssue: CaptureFormatIssue?
    private var formatKey: FormatKey?
    private var settlingIdentityFormat = false
    private var identityFormatBoundary = false
    private var previousProgress: UInt64 = 0
    private var progressPolls = 0

    var frozenVoiceRate: Double? {
        guard identityFormatBoundary, !settlingIdentityFormat else { return nil }
        return formatKey?.rate
    }

    private struct FormatKey: Equatable {
        let rate: Double
        let flags: UInt32
        let bytesPerPacket: UInt32
        let bytesPerFrame: UInt32
        let channels: UInt32
        let bits: UInt32

        init(_ description: AudioStreamBasicDescription) {
            rate = description.mSampleRate
            flags = description.mFormatFlags
            bytesPerPacket = description.mBytesPerPacket
            bytesPerFrame = description.mBytesPerFrame
            channels = description.mChannelsPerFrame
            bits = description.mBitsPerChannel
        }

        var text: String {
            let isFloat = flags & kAudioFormatFlagIsFloat != 0
            let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
            return "\(rate) Hz, \(channels) channel(s), "
                + "\(isFloat ? "Float32" : "Int16"), \(planar ? "planar" : "interleaved")"
        }
    }

    mutating func beginIdentityStartup() {
        identityFormatBoundary = true
        settlingIdentityFormat = true
    }

    mutating func freezeIdentityStartup() throws {
        guard formatKey != nil else {
            throw issue(.noFormat, "No PCM format observed during identity startup")
        }
        settlingIdentityFormat = false
    }

    mutating func pollStartup(due: Bool) -> Bool {
        guard settlingIdentityFormat else { return identityFormatBoundary && formatKey != nil }
        guard due else { return false }
        if frames > previousProgress {
            progressPolls += 1
        } else {
            progressPolls = 0
        }
        previousProgress = frames
        if progressPolls >= 2 && nonzeros > 0 {
            settlingIdentityFormat = false
            return true
        }
        return false
    }

    private mutating func issue(_ value: CaptureFormatIssue, _ text: String) -> IndependentCapture.Problem {
        if formatIssue == nil { formatIssue = value }
        return .unsupportedFormat(text)
    }

    private mutating func updateFormat(_ key: FormatKey) throws {
        guard key != formatKey else { return }
        let newText = key.text
        if let old = formatKey, identityFormatBoundary ? old != key : format != newText {
            guard settlingIdentityFormat else {
                throw issue(.changed, "PCM format changed during capture: \(format ?? old.text) (flags \(old.flags))"
                    + " -> \(newText) (flags \(key.flags))")
            }
            buffers = 0
            frames = 0
            zeros = 0
            nonzeros = 0
            sumSquares = 0
            peak = 0
            previousProgress = 0
            progressPolls = 0
        }
        formatGeneration &+= 1
        formatKey = key
        format = newText
    }

    mutating func ingest(
        _ list: UnsafeMutableAudioBufferListPointer, frames count: Int,
        description: AudioStreamBasicDescription
    ) throws {
        let planar = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let signed = description.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let channels = Int(description.mChannelsPerFrame)
        let bytes = Int(description.mBitsPerChannel / 8)
        guard description.mFormatID == kAudioFormatLinearPCM, channels > 0, count >= 0,
            !identityFormatBoundary
                || (description.mSampleRate.isFinite && description.mSampleRate > 0 && channels == 1),
            description.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
            description.mFormatFlags & kAudioFormatFlagIsPacked != 0,
            (isFloat && description.mBitsPerChannel == 32)
                || (!isFloat && signed && description.mBitsPerChannel == 16),
            list.count == (planar ? channels : 1), description.mFramesPerPacket == 1,
            !identityFormatBoundary || description.mBytesPerPacket == description.mBytesPerFrame,
            Int(description.mBytesPerFrame) == bytes * (planar ? 1 : channels)
        else {
            throw issue(.unsupportedLayout, "Unsupported PCM format or layout")
        }
        let (perBuffer, overflow) = count.multipliedReportingOverflow(by: planar ? 1 : channels)
        let (requiredBytes, byteOverflow) = perBuffer.multipliedReportingOverflow(by: bytes)
        guard !overflow, !byteOverflow else { throw issue(.malformedBuffer, "Malformed PCM buffer") }
        for buffer in list {
            guard Int(buffer.mNumberChannels) == (planar ? 1 : channels),
                Int(buffer.mDataByteSize) >= requiredBytes, perBuffer == 0 || buffer.mData != nil
            else {
                throw issue(.malformedBuffer, "Malformed PCM buffer")
            }
        }
        try updateFormat(FormatKey(description))
        try countSamples(list, perBuffer: perBuffer, bytes: bytes, isFloat: isFloat)
        buffers += 1
        frames += UInt64(count)
    }

    private mutating func countSamples(
        _ list: UnsafeMutableAudioBufferListPointer, perBuffer: Int, bytes: Int, isFloat: Bool
    ) throws {
        for buffer in list {
            guard let data = buffer.mData else { continue }
            let raw = UnsafeRawPointer(data)
            for index in 0..<perBuffer {
                let value: Double
                if isFloat {
                    value = Double(raw.loadUnaligned(fromByteOffset: index * bytes, as: Float.self))
                } else {
                    value = Double(raw.loadUnaligned(fromByteOffset: index * bytes, as: Int16.self)) / 32768.0
                }
                guard value.isFinite else { throw issue(.nonFiniteSample, "Non-finite PCM sample") }
                if value == 0 { zeros += 1 } else { nonzeros += 1 }
                sumSquares += value * value
                peak = max(peak, abs(value))
            }
        }
    }

    var rms: Double {
        let count = zeros + nonzeros
        return count == 0 ? 0 : sqrt(sumSquares / Double(count))
    }
}
