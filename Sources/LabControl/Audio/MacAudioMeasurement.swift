import ConversationCore
import Foundation

struct MacAudioMeasurement: Codable, Sendable {
    struct Capture: Codable, Sendable {
        let callbacks, frames, signalFrames, invalidBlocks: UInt64
    }
    struct Ducking: Codable, Sendable {
        let observedFrames, enabledFrames, partnerThresholdFrames, triggerFrames: UInt64
    }
    struct Lane: Codable, Sendable {
        let format: SilentRoutes.Format
        let renderedFrames, nonzeroFrames, consumedFrames, signalFrames: UInt64
        let underflows, overflows, droppedFrames, duckedFrames: UInt64
        let voiceUnderflows, voiceOverflows, voiceDroppedFrames, discontinuities: UInt64
        let invalidated: Bool
        let ducking: Ducking?
    }
    let source: String
    let sourceRate: Double
    let seconds: Double
    let capture: Capture
    let outputA, outputB: Lane
    let progressSkewSeconds: Double
    let preflight: ListeningMeasurement.Preflight
    let requestedSeconds: Double

    var silent: Bool { capture.signalFrames == 0 }

    var transportComplete: Bool {
        source == "macAudio" && sourceRate.isFinite && (8_000...192_000).contains(sourceRate)
            && ListeningDuration(rawValue: requestedSeconds) != nil
            && seconds.isFinite && (requestedSeconds - 0.08...requestedSeconds + 0.08).contains(seconds)
            && progressSkewSeconds.isFinite && (0...0.08).contains(progressSkewSeconds)
            && preflight.issue == nil && preflight.recovered
            && capture.callbacks > 0 && Double(capture.frames) >= sourceRate * minimumMediaSeconds
            && capture.invalidBlocks == 0
            && clean(outputA) && clean(outputB)
    }

    var completed: Bool {
        transportComplete && !preflight.synthetic && !silent
            && outputA.signalFrames > 0 && outputB.signalFrames > 0
            && (preflight.inputStages == nil || (outputA.nonzeroFrames > 0 && outputB.nonzeroFrames > 0))
    }

    private var minimumMediaSeconds: Double {
        max(0, requestedSeconds - requestedSeconds * 0.0005 - 0.08)
    }

    private func clean(_ lane: Lane) -> Bool {
        return lane.format.rate.isFinite && lane.format.rate > 0
            && Double(lane.renderedFrames) >= lane.format.rate * minimumMediaSeconds
            && Double(lane.consumedFrames) >= sourceRate * minimumMediaSeconds
            && lane.consumedFrames <= capture.frames && !lane.invalidated
            && lane.underflows == 0 && lane.overflows == 0 && lane.droppedFrames == 0
            && lane.voiceUnderflows == 0 && lane.voiceOverflows == 0
            && lane.voiceDroppedFrames == 0 && lane.discontinuities == 0
    }
}
