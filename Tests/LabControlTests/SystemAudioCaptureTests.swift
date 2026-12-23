import AudioToolbox
import CoreAudio
import Foundation
import RealtimeCore
import Testing

@testable import LabControl

@available(macOS 14.2, *)
private final class T60CaptureHAL: MacAudioCaptureHAL {
    var events: [String] = []
    var openFailure: MacAudioCaptureError?
    var checkFailure: MacAudioCaptureError?
    var closeFailure: MacAudioCaptureError?
    var safe = true

    func open(receiver: OpaquePointer) throws -> Double {
        events.append("open")
        if let openFailure { throw openFailure }
        return 48_000
    }

    func check(rate: Double) throws {
        events.append("check")
        if let checkFailure { throw checkFailure }
    }

    func close() -> (safe: Bool, failure: MacAudioCaptureError?) {
        events.append("close")
        return (safe, closeFailure)
    }
}

@available(macOS 14.2, *)
@Test func t60MacAudioDescriptorExcludesOnlyVerifiedSelf() {
    #expect(!SystemAudioHAL.validProcess(0, expectedPID: 123, actualPID: 123))
    #expect(!SystemAudioHAL.validProcess(9, expectedPID: 123, actualPID: 456))
    #expect(SystemAudioHAL.validProcess(9, expectedPID: 123, actualPID: 123))
    let description = SystemAudioHAL.makeDescription(excluding: 9)
    #expect(description.isPrivate && description.isExclusive && description.isMixdown && !description.isMono)
    #expect(description.muteBehavior == .mutedWhenTapped)
    #expect(description.deviceUID == nil)
    #expect(description.processes == [AudioObjectID(9)])
}

@available(macOS 14.2, *)
@Test func t60MacAudioAcceptsOnlySupportedStereoFloatFormats() throws {
    var format = AudioStreamBasicDescription()
    format.mSampleRate = 48_000
    format.mFormatID = kAudioFormatLinearPCM
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
    format.mBytesPerPacket = 8
    format.mFramesPerPacket = 1
    format.mBytesPerFrame = 8
    format.mChannelsPerFrame = 2
    format.mBitsPerChannel = 32
    try SystemAudioHAL.validateFormat(format)
    format.mFormatFlags |= kAudioFormatFlagIsNonInterleaved
    format.mBytesPerPacket = 4
    format.mBytesPerFrame = 4
    try SystemAudioHAL.validateFormat(format)
    format.mChannelsPerFrame = 1
    #expect(throws: MacAudioCaptureError.formatChanged) { try SystemAudioHAL.validateFormat(format) }
    format.mChannelsPerFrame = 2
    format.mFormatFlags &= ~kAudioFormatFlagIsFloat
    #expect(throws: MacAudioCaptureError.formatChanged) { try SystemAudioHAL.validateFormat(format) }
}

@available(macOS 14.2, *)
@Test func t60MacAudioDenialAndPartialFailureCloseOnce() throws {
    for failure in [MacAudioCaptureError.permission, .unavailable("create aggregate", -1)] {
        let hal = T60CaptureHAL()
        hal.openFailure = failure
        let capture = try SystemAudioCapture(hal: hal)
        #expect(throws: failure) { try capture.start() }
        #expect(hal.events == ["open", "close"])
        try capture.stop()
        #expect(hal.events == ["open", "close"])
    }
}

@available(macOS 14.2, *)
@Test func t60MacAudioFormatChangeStopsAndPreservesReceiver() throws {
    let hal = T60CaptureHAL()
    let capture = try SystemAudioCapture(hal: hal)
    try capture.start()
    #expect(capture.rate == 48_000)
    hal.checkFailure = .formatChanged
    #expect(throws: MacAudioCaptureError.formatChanged) { try capture.check() }
    #expect(hal.events == ["open", "check", "check", "close"])
    #expect(lab_mac_audio_stats(capture.receiver).frames == 0)
    try capture.stop()
    #expect(hal.events == ["open", "check", "check", "close"])
}

@available(macOS 14.2, *)
@Test func t60MacAudioCleanupErrorIsStableAndNeverRetried() throws {
    let hal = T60CaptureHAL()
    hal.closeFailure = .cleanup("destroy IOProc", -1)
    hal.safe = false
    let capture = try SystemAudioCapture(hal: hal)
    try capture.start()
    #expect(throws: MacAudioCaptureError.cleanup("destroy IOProc", -1)) { try capture.stop() }
    #expect(throws: MacAudioCaptureError.cleanup("destroy IOProc", -1)) { try capture.stop() }
    #expect(hal.events == ["open", "check", "close"])
}

@available(macOS 14.2, *)
@Test func t60MacAudioDeinitClosesAndInitialCheckFailureCloses() throws {
    let hal = T60CaptureHAL()
    do {
        let capture = try SystemAudioCapture(hal: hal)
        try capture.start()
    }
    #expect(hal.events == ["open", "check", "close"])
    let failing = T60CaptureHAL()
    failing.checkFailure = .formatChanged
    let capture = try SystemAudioCapture(hal: failing)
    #expect(throws: MacAudioCaptureError.formatChanged) { try capture.start() }
    #expect(failing.events == ["open", "check", "close"])
}
