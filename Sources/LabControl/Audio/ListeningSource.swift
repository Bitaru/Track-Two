import Foundation

enum ListeningSource: Equatable, Sendable {
    case macAudio
    case sample
    case file(URL)

    func load() async throws -> ListeningClip {
        switch self {
        case .macAudio: throw MacAudioCaptureError.unavailable("load Mac audio as clip", 0)
        case .sample: return try Self.melody()
        case .file(let url): return try await ListeningClip.load(url)
        }
    }

    // Prepare the full clip off the audio thread, only after Start. Each note
    // fades at both ends and is audible on both channels, even with one earbud.
    private static func melody() throws -> ListeningClip {
        let rate = 48_000
        let framesPerNote = rate / 2
        let roots = [261.63, 220.00, 174.61, 196.00, 261.63]
        let steps = [1.0, 1.5, 2.0, 1.5, 2.25, 2.0, 1.5, 1.0, 1.5, 2.0, 1.5, 1.0]
        var stereo = [Float]()
        stereo.reserveCapacity(roots.count * steps.count * framesPerNote * 2)
        for root in roots {
            for (note, ratio) in steps.enumerated() {
                try Task.checkCancellation()
                let frequency = 2 * Double.pi * root * ratio / Double(rate)
                let pan = note.isMultiple(of: 2) ? 0.22 : -0.22
                for frame in 0..<framesPerNote {
                    let position = Double(frame) / Double(framesPerNote)
                    let envelope = min(1, position * 32) * (1 - position) * (1 - position)
                    let phase = Double(frame) * frequency
                    let tone = envelope * (0.46 * sin(phase) + 0.09 * sin(2 * phase))
                    stereo.append(Float(tone * (1 + pan)))
                    stereo.append(Float(tone * (1 - pan)))
                }
            }
        }
        return ListeningClip(stereo: stereo, rate: Double(rate))
    }
}
