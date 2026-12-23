import AVFAudio
import Foundation

struct AcousticRecording {
    enum Problem: Error {
        case invalidRecording
    }

    let samples: [Float]
    let sampleRateHz: Int

    static func read(_ url: URL, channel: Int) throws -> Self {
        do {
            return try decode(url, channel: channel)
        } catch {
            throw Problem.invalidRecording
        }
    }

    private static func decode(_ url: URL, channel: Int) throws -> Self {
        guard url.isFileURL, ["wav", "m4a"].contains(url.pathExtension.lowercased()),
            (0...1).contains(channel)
        else { throw Problem.invalidRecording }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize,
            size > 0, size <= 192 * 1_024 * 1_024
        else { throw Problem.invalidRecording }
        if url.pathExtension.lowercased() == "wav" {
            try validateWaveHeader(url, size: size)
        } else {
            try validateM4AHeader(url)
        }

        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate.isFinite, rate >= 8_000, rate <= 96_000, rate.rounded(.towardZero) == rate,
            (1...2).contains(format.channelCount), channel < Int(format.channelCount)
        else { throw Problem.invalidRecording }
        let sampleRate = Int(rate)
        let maximumFrames = sampleRate * 240
        guard file.length > 0, file.length <= Int64(maximumFrames),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192)
        else { throw Problem.invalidRecording }

        var samples: [Float] = []
        samples.reserveCapacity(Int(file.length))
        while samples.count < Int(file.length) {
            let remaining = Int(file.length) - samples.count
            let requested = min(remaining, Int(buffer.frameCapacity))
            try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
            let count = Int(buffer.frameLength)
            guard count > 0, count <= requested, count <= maximumFrames - samples.count,
                let channels = buffer.floatChannelData
            else {
                throw Problem.invalidRecording
            }
            let chunk = UnsafeBufferPointer(start: channels[channel], count: count)
            guard chunk.allSatisfy(\.isFinite) else { throw Problem.invalidRecording }
            samples.append(contentsOf: chunk)
        }
        guard samples.count == Int(file.length) else { throw Problem.invalidRecording }
        return Self(samples: samples, sampleRateHz: sampleRate)
    }

    private static func validateWaveHeader(_ url: URL, size: Int) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 12), data.count == 12 else {
            throw Problem.invalidRecording
        }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<4]) == [82, 73, 70, 70], Array(bytes[8..<12]) == [87, 65, 86, 69] else {
            throw Problem.invalidRecording
        }
        let declaredSize = UInt64(bytes[4]) | UInt64(bytes[5]) << 8 | UInt64(bytes[6]) << 16 | UInt64(bytes[7]) << 24
        guard declaredSize >= 4, declaredSize + 8 <= UInt64(size) else { throw Problem.invalidRecording }
    }

    private static func validateM4AHeader(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 8), data.count == 8,
            Array(data[4..<8]) == [102, 116, 121, 112]
        else { throw Problem.invalidRecording }
    }
}
