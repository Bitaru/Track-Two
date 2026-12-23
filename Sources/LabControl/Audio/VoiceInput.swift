import AudioToolbox
import Foundation
import RealtimeCore

protocol VoiceInput: AnyObject {
    func attachVoice(_ lane: VoiceLane) throws
}

// Access is serialized with the capture delegate. Samples never outlive ingest.
struct VoiceInputTap {
    private(set) var accumulator = IndependentAccumulator()
    private var lane: VoiceLane?
    private(set) var closed = false
    private var attached = false
    var hasVoice: Bool { lane != nil }

    mutating func beginStartup() { accumulator.beginIdentityStartup() }

    mutating func pollStartup(due: Bool) -> Bool { accumulator.pollStartup(due: due) }

    mutating func freezeStartup() throws -> IndependentAccumulator {
        try accumulator.freezeIdentityStartup()
        return accumulator
    }

    mutating func attach(_ newLane: VoiceLane) throws {
        guard !closed, !attached, accumulator.frozenVoiceRate == newLane.inputRate else {
            throw IndependentCapture.Problem.unavailable(
                "Voice input requires a healthy session with a matching frozen mono PCM format")
        }
        attached = true
        lane = newLane
    }

    mutating func invalidate() {
        closed = true
        lane?.invalidate()
        lane = nil
    }

    mutating func validateBinding(_ matches: Bool) -> Bool {
        guard matches, !closed else {
            invalidate()
            return false
        }
        return true
    }

    mutating func ingest(
        _ list: UnsafeMutableAudioBufferListPointer, frames: Int,
        description: AudioStreamBasicDescription, capture: UInt64 = 0, delivery: UInt64 = 0
    ) throws {
        guard !closed else { return }
        do {
            try accumulator.ingest(list, frames: frames, description: description)
            if let lane, frames > 0, let count = UInt32(exactly: frames), let data = list[0].mData {
                _ = lab_voice_push_timed(
                    lane.handle, UnsafeRawPointer(data), count,
                    description.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? 1 : 0,
                    capture, delivery, 0)
            }
        } catch {
            invalidate()
            throw error
        }
    }
}
