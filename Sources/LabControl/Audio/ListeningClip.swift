import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

struct ListeningClip: Sendable {
    let stereo: [Float]
    let rate: Double

    enum Problem: Error { case invalidMedia }

    static func load(_ url: URL) async throws -> ListeningClip {
        guard url.isFileURL, ["wav", "mov", "mp4"].contains(url.pathExtension.lowercased()),
            try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw Problem.invalidMedia }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard !(try await asset.load(.hasProtectedContent)),
            let track = try await asset.loadTracks(withMediaType: .audio).first,
            let description = try await track.load(.formatDescriptions).first,
            let source = description.audioStreamBasicDescription,
            url.pathExtension.lowercased() != "wav" || source.mFormatID == kAudioFormatLinearPCM,
            source.mChannelsPerFrame == 2, source.mSampleRate.isFinite,
            (8_000...192_000).contains(source.mSampleRate)
        else { throw Problem.invalidMedia }
        return try read(asset: asset, track: track, rate: source.mSampleRate)
    }

    private static func read(asset: AVAsset, track: AVAssetTrack, rate: Double) throws -> ListeningClip {
        let limit = Int(rate * 30)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 30, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Problem.invalidMedia }
        reader.add(output)
        guard reader.startReading() else { throw Problem.invalidMedia }
        defer { reader.cancelReading() }
        var samples: [Float] = []
        while samples.count < limit * 2 {
            try Task.checkCancellation()
            guard let buffer = output.copyNextSampleBuffer() else { break }
            let block = try decodedBlock(buffer, rate: rate)
            let bytes = CMBlockBufferGetDataLength(block)
            let count = min(bytes / MemoryLayout<Float>.size, limit * 2 - samples.count)
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            let status = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                           destination: raw.baseAddress!.advanced(by: start * MemoryLayout<Float>.size))
            }
            guard status == kCMBlockBufferNoErr else { throw Problem.invalidMedia }
        }
        try Task.checkCancellation()
        guard reader.status == .completed || (reader.status == .reading && samples.count == limit * 2),
            !samples.isEmpty, samples.allSatisfy(\.isFinite) else {
            throw Problem.invalidMedia
        }
        return ListeningClip(stereo: samples, rate: rate)
    }

    private static func decodedBlock(_ buffer: CMSampleBuffer, rate: Double) throws -> CMBlockBuffer {
        guard CMSampleBufferDataIsReady(buffer),
            let format = CMSampleBufferGetFormatDescription(buffer),
            let decoded = format.audioStreamBasicDescription,
            decoded.mFormatID == kAudioFormatLinearPCM,
            decoded.mSampleRate == rate,
            decoded.mChannelsPerFrame == 2,
            decoded.mBitsPerChannel == 32,
            decoded.mBytesPerFrame == UInt32(2 * MemoryLayout<Float>.size),
            decoded.mFramesPerPacket == 1,
            decoded.mBytesPerPacket == decoded.mBytesPerFrame,
            decoded.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            decoded.mFormatFlags & kAudioFormatFlagIsPacked != 0,
            decoded.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0,
            let block = CMSampleBufferGetDataBuffer(buffer)
        else { throw Problem.invalidMedia }
        let bytes = CMBlockBufferGetDataLength(block)
        let frameBytes = 2 * MemoryLayout<Float>.size
        guard bytes > 0, bytes % frameBytes == 0, bytes / frameBytes == CMSampleBufferGetNumSamples(buffer)
        else { throw Problem.invalidMedia }
        return block
    }
}
