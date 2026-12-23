import Foundation
import Testing

@testable import LabControl

private func t50AcousticDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    return url
}

private func t50AcousticAppendLE(_ value: UInt32, bytes: Int, to data: inout Data) {
    for index in 0..<bytes {
        data.append(UInt8(truncatingIfNeeded: value >> (index * 8)))
    }
}

private func t50AcousticWriteWave(_ url: URL, rate: Double, channels: UInt32, frames: Int) throws {
    let dataSize = UInt32(frames) * channels * 2
    var data = Data()
    data.reserveCapacity(Int(dataSize) + 44)
    data.append(contentsOf: "RIFF".utf8)
    t50AcousticAppendLE(dataSize + 36, bytes: 4, to: &data)
    data.append(contentsOf: "WAVEfmt ".utf8)
    t50AcousticAppendLE(16, bytes: 4, to: &data)
    t50AcousticAppendLE(1, bytes: 2, to: &data)
    t50AcousticAppendLE(channels, bytes: 2, to: &data)
    t50AcousticAppendLE(UInt32(rate), bytes: 4, to: &data)
    t50AcousticAppendLE(UInt32(rate) * channels * 2, bytes: 4, to: &data)
    t50AcousticAppendLE(channels * 2, bytes: 2, to: &data)
    t50AcousticAppendLE(16, bytes: 2, to: &data)
    data.append(contentsOf: "data".utf8)
    t50AcousticAppendLE(dataSize, bytes: 4, to: &data)
    for _ in 0..<frames {
        for channel in 0..<channels {
            t50AcousticAppendLE(channel == 0 ? 8_192 : 49_152, bytes: 2, to: &data)
        }
    }
    try data.write(to: url)
}

@Test func t50AcousticReadsMonoAndStereoWave() throws {
    let directory = try t50AcousticDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for channels: UInt32 in [1, 2] {
        let url = directory.appendingPathComponent("\(channels).WAV")
        try t50AcousticWriteWave(url, rate: 8_000, channels: channels, frames: 800)
        let left = try AcousticRecording.read(url, channel: 0)
        #expect(left.sampleRateHz == 8_000)
        #expect(left.samples.count == 800)
        #expect(left.samples.allSatisfy { abs($0 - 0.25) < 0.001 })
        if channels == 2 {
            let right = try AcousticRecording.read(url, channel: 1)
            #expect(right.samples.count == 800)
            #expect(right.samples.allSatisfy { abs($0 + 0.5) < 0.001 })
        } else {
            #expect(throws: AcousticRecording.Problem.self) { try AcousticRecording.read(url, channel: 1) }
        }
        for channel in [-1, 2, Int.max] {
            #expect(throws: AcousticRecording.Problem.self) { try AcousticRecording.read(url, channel: channel) }
        }
    }
}

@Test func t50AcousticRejectsInvalidFiles() throws {
    let directory = try t50AcousticDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let wave = directory.appendingPathComponent("valid.wav")
    try t50AcousticWriteWave(wave, rate: 8_000, channels: 1, frames: 800)
    let data = try Data(contentsOf: wave)
    let truncated = directory.appendingPathComponent("truncated.wav")
    try data.dropLast(100).write(to: truncated)
    let malformed = directory.appendingPathComponent("malformed.m4a")
    try Data("not audio".utf8).write(to: malformed)
    let empty = directory.appendingPathComponent("empty.wav")
    try Data().write(to: empty)
    let unsupported = directory.appendingPathComponent("valid.mp3")
    try data.write(to: unsupported)
    let mislabeled = directory.appendingPathComponent("wave.m4a")
    try data.write(to: mislabeled)
    let oversized = directory.appendingPathComponent("oversized.wav")
    try data.write(to: oversized)
    let handle = try FileHandle(forWritingTo: oversized)
    try handle.truncate(atOffset: 192 * 1_024 * 1_024 + 1)
    try handle.close()
    for url in [
        truncated, malformed, empty, unsupported, mislabeled, oversized, directory,
        directory.appendingPathComponent("missing.wav"), URL(string: "https://example.com/audio.wav")!
    ] {
        #expect(throws: AcousticRecording.Problem.self) { try AcousticRecording.read(url, channel: 0) }
    }
}

@Test func t50AcousticRejectsUnsupportedAudioLimits() throws {
    let directory = try t50AcousticDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for (name, rate, channels, frames) in [
        ("low", 7_999.0, UInt32(1), 32), ("high", 96_001.0, UInt32(1), 32),
        ("channels", 8_000.0, UInt32(3), 32), ("long", 8_000.0, UInt32(1), 8_000 * 240 + 1),
        ("empty", 8_000.0, UInt32(1), 0)
    ] {
        let url = directory.appendingPathComponent("\(name).wav")
        try t50AcousticWriteWave(url, rate: rate, channels: channels, frames: frames)
        #expect(throws: AcousticRecording.Problem.self) { try AcousticRecording.read(url, channel: 0) }
    }
}
