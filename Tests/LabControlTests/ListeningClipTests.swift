import Foundation
import Testing

@testable import LabControl

private func t60Wave(channels: UInt16, rate: UInt32 = 48_000, frames: UInt32 = 64) -> Data {
    var data = Data()
    func text(_ value: String) { data.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    func u32(_ value: UInt32) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    let byteCount = UInt32(channels) * 2 * frames
    text("RIFF"); u32(36 + byteCount); text("WAVEfmt "); u32(16)
    u16(1); u16(channels); u32(rate); u32(rate * UInt32(channels) * 2)
    u16(channels * 2); u16(16); text("data"); u32(byteCount)
    for _ in 0..<frames { for channel in 0..<channels { u16(channel == 0 ? 8_192 : 57_344) } }
    return data
}

@Test func t60LoadsLocalStereoWavAndRejectsUnsupportedInput() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stereo = directory.appendingPathComponent("stereo.wav")
    let mono = directory.appendingPathComponent("mono.wav")
    let malformed = directory.appendingPathComponent("broken.wav")
    try t60Wave(channels: 2).write(to: stereo)
    try t60Wave(channels: 1).write(to: mono)
    try Data("RIFF".utf8).write(to: malformed)
    let clip = try await ListeningSource.file(stereo).load()
    #expect(clip.rate == 48_000 && clip.stereo.count == 128)
    #expect(clip.stereo[0] > 0 && clip.stereo[1] < 0)
    await #expect(throws: (any Error).self) { try await ListeningClip.load(mono) }
    await #expect(throws: (any Error).self) { try await ListeningSource.file(malformed).load() }
    await #expect(throws: (any Error).self) {
        try await ListeningClip.load(URL(string: "https://example.com/audio.wav")!)
    }
}

@Test func t60LimitsClipToFirstThirtySeconds() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    for frames in [UInt32(239_999), 240_000, 240_001] {
        let url = directory.appendingPathComponent("\(frames).wav")
        try t60Wave(channels: 2, rate: 8_000, frames: frames).write(to: url)
        let clip = try await ListeningClip.load(url)
        #expect(clip.rate == 8_000)
        #expect(clip.stereo.count == Int(min(frames, 240_000)) * 2)
        #expect(clip.stereo.last == -0.25)
    }
}
