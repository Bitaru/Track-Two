import Foundation

struct VoiceSoakDirection: Encodable, Sendable {
    let stats: VoiceStats
    let primingFrames: Int
    let longestGapFrames: Int
    let gapOver100ms: Bool
    let wrongFrames: Int
    let maxCorrectionPPM: Double
    let finishedWithSignal: Bool
    let validSignalAndBounds: Bool
    let stable: Bool
}

struct VoiceSoakMeter {
    private let expected: Float
    private var lastStats: VoiceStats?
    private var primingFrames = 0
    private var longestGapFrames = 0
    private var gapFrames = 0
    private var wrongFrames = 0
    private var maxCorrectionPPM = 0.0
    private var hasSignal = false
    private var finishedWithSignal = false
    private var validStats = true
    private var cleanEvents = true

    init(expected: Float) {
        self.expected = expected
    }

    mutating func observe(_ interleavedStereo: UnsafeBufferPointer<Float>, frames: Int, stats: VoiceStats) {
        lastStats = stats
        if stats.correctionPPM.isFinite {
            maxCorrectionPPM = max(maxCorrectionPPM, abs(stats.correctionPPM))
        } else {
            validStats = false
        }
        cleanEvents =
            cleanEvents && stats.underflows == 0 && stats.overflows == 0
            && stats.droppedFrames == 0 && stats.discontinuities == 0
        validStats =
            validStats && stats.inputRate == 24_000 && stats.outputRate == 24_000
            && abs(stats.correctionPPM) <= 2_000 && stats.peak.isFinite
            && stats.peak >= 0 && stats.peak <= 0.08000001
            && stats.capacityFrames == 2_882
            && stats.queuedFrames >= 0 && stats.queuedFrames <= stats.highWaterFrames
            && stats.highWaterFrames <= stats.capacityFrames && !stats.invalidated
            && stats.nonzeroFrames <= stats.renderedFrames

        guard frames >= 0, frames <= interleavedStereo.count / 2 else {
            wrongFrames += 1
            finishedWithSignal = false
            return
        }
        for frame in 0..<frames {
            let left = interleavedStereo[frame * 2]
            let right = interleavedStereo[frame * 2 + 1]
            if left == 0 && right == 0 {
                finishedWithSignal = false
                if hasSignal {
                    gapFrames += 1
                    longestGapFrames = max(longestGapFrames, gapFrames)
                } else {
                    primingFrames += 1
                }
            } else {
                gapFrames = 0
                let matches = left == expected && right == expected && expected != 0
                finishedWithSignal = matches
                if matches {
                    hasSignal = true
                } else {
                    wrongFrames += 1
                }
            }
        }
    }

    func finish() -> VoiceSoakDirection {
        guard let stats = lastStats else {
            preconditionFailure("VoiceSoakMeter.finish() requires an observation")
        }
        let validSignalAndBounds =
            validStats && hasSignal && finishedWithSignal
            && primingFrames <= 2_400 && wrongFrames == 0
            && stats.acceptedFrames > 0 && stats.renderedFrames > 0 && stats.nonzeroFrames > 0
            && stats.peak > 0
        return VoiceSoakDirection(
            stats: stats, primingFrames: primingFrames, longestGapFrames: longestGapFrames,
            gapOver100ms: longestGapFrames > 2_400, wrongFrames: wrongFrames,
            maxCorrectionPPM: maxCorrectionPPM, finishedWithSignal: finishedWithSignal,
            validSignalAndBounds: validSignalAndBounds,
            stable: validSignalAndBounds && cleanEvents && longestGapFrames == 0)
    }
}
