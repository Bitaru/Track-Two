import ConversationCore
import Foundation

/// Stateless, time-indexed synthetic sources. The caller selects the destination.
enum VirtualSpeaker {
    static func fill(
        _ samples: UnsafeMutableBufferPointer<Float>, startFrame: Int, rate: Double,
        sourceA: Bool, cue: Bool, tone: VoiceTone? = nil
    ) {
        guard rate.isFinite, rate > 0 else {
            for index in samples.indices { samples[index] = 0 }
            return
        }
        if cue, let tone {
            let frequency = Double(tone.rawValue)
            for index in samples.indices {
                let time = (Double(startFrame) + Double(index)) / rate
                samples[index] =
                    time >= 0.1 && time < 0.42
                    ? cuePulse(time: time, start: 0.1, duration: 0.32, frequency: frequency)
                    : 0
            }
            return
        }
        for index in samples.indices {
            let time = (Double(startFrame) + Double(index)) / rate
            guard time.isFinite, time >= 0 else {
                samples[index] = 0
                continue
            }
            samples[index] =
                cue
                ? cueSample(time: time, sourceA: sourceA)
                : speechSample(time: time, sourceA: sourceA)
        }
    }

    private static func cueSample(time: Double, sourceA: Bool) -> Float {
        guard time >= 0.1, time < 0.8 else { return 0 }
        let duration = sourceA ? 0.32 : 0.16
        let start = sourceA || time < 0.4 ? 0.1 : 0.4
        let frequency = sourceA ? 520.0 : 660.0
        return cuePulse(time: time, start: start, duration: duration, frequency: frequency)
    }

    private static func cuePulse(time: Double, start: Double, duration: Double, frequency: Double) -> Float {
        let position = time - start
        guard position >= 0, position < duration else { return 0 }
        let envelope = sin(Double.pi * position / duration)
        return Float(0.16 * envelope * envelope * sin(2 * Double.pi * frequency * position))
    }

    private static func speechSample(time: Double, sourceA: Bool) -> Float {
        let syllableLength = sourceA ? 0.38 : 0.31
        let position = time.truncatingRemainder(dividingBy: syllableLength)
        let voicedLength = syllableLength * 0.78
        guard position < voicedLength else { return 0 }
        let phase = position / voicedLength
        let envelope = sin(Double.pi * phase)
        let pitch = sourceA ? 145.0 : 213.0
        let fundamental = 2 * Double.pi * pitch * time
        // The changing harmonic weights suggest different vowels without stored speech.
        let vowel = 0.5 + 0.5 * sin(2 * Double.pi * (sourceA ? 1.3 : 1.7) * time)
        let signal =
            0.55 * sin(fundamental)
            + (0.12 + 0.18 * vowel) * sin(2 * fundamental)
            + (0.24 - 0.15 * vowel) * sin(3 * fundamental)
        return Float(0.12 * envelope * envelope * signal)
    }
}
