import Foundation

enum CaptureFormatIssue: String, Codable, Sendable, Equatable {
    case changed, unsupportedLayout, malformedBuffer, nonFiniteSample, missingDescription
    case bufferSizing, bufferRead, capture, noFormat, unstable
}

struct InputFailure: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable { case inputB, outputB, inputA, outputA }
    enum Role: String, Codable, Sendable { case aInput, bInput, both }
    enum Reason: String, Codable, Sendable {
        case prepare, start, read, invalidCounters, formatChanged, noProgress, noSignal
    }
    struct Counts: Codable, Equatable, Sendable {
        var sampleBuffers: UInt64 = 0
        var frames: UInt64 = 0
        var nonzeroSamples: UInt64 = 0

        var valid: Bool {
            nonzeroSamples <= frames && (sampleBuffers == 0) == (frames == 0)
        }
    }

    var stage: Stage
    var role: Role
    var reason: Reason
    var aInput: Counts?
    var bInput: Counts
    var formatIssue: CaptureFormatIssue?

    var diagnostic: String {
        let microphone: String
        switch role {
        case .aInput: microphone = "Microphone A"
        case .bInput: microphone = "Microphone B"
        case .both: microphone = "Both microphones"
        }
        var result = "Stage \(stage.rawValue): \(microphone) \(reasonDescription)."
        if let aInput { result += " \(countsDescription("A", aInput))." }
        result += " \(countsDescription("B", bInput))."
        return result
    }

    private var reasonDescription: String {
        switch reason {
        case .prepare: return "could not be prepared"
        case .start: return "could not start"
        case .read: return "could not be read"
        case .invalidCounters: return "reported invalid sample counts"
        case .formatChanged: return formatDescription
        case .noProgress: return "produced no new frames during a required poll"
        case .noSignal: return "produced zero samples only for the full window"
        }
    }

    private var formatDescription: String {
        switch formatIssue {
        case nil: return "had an unsupported or changed input format"
        case .changed: return "changed its input format"
        case .unsupportedLayout: return "used an unsupported audio layout"
        case .malformedBuffer: return "provided malformed audio data"
        case .nonFiniteSample: return "provided a non-finite audio sample"
        case .missingDescription: return "provided no audio format description"
        case .bufferSizing: return "could not determine the audio buffer size"
        case .bufferRead: return "could not read the audio buffer"
        case .capture: return "could not capture audio"
        case .noFormat: return "provided no audio format"
        case .unstable: return "did not reach a stable input format during startup"
        }
    }

    private func countsDescription(_ label: String, _ counts: Counts) -> String {
        "\(label): \(counts.sampleBuffers) buffers, \(counts.frames) frames, \(counts.nonzeroSamples) nonzero samples"
    }

    static func silentRole(aInput: Counts?, bInput: Counts) -> Role? {
        guard bInput.frames > 0, aInput.map({ $0.frames > 0 }) != false else { return nil }
        if let aInput, aInput.nonzeroSamples == 0 {
            return bInput.nonzeroSamples == 0 ? .both : .aInput
        }
        return bInput.nonzeroSamples == 0 ? .bInput : nil
    }

    func validate(mode: OutputMode, issue: SilentIssue?, stages: [OutputInputStage]?, starts: [OutputStart]) throws {
        guard let stages, mode.requiredInputStages > 0, bInput.valid, aInput?.valid != false,
            issue == (reason == .formatChanged ? .format : .input)
        else { throw RunContractError.invalidIdentity }
        switch stage {
        case .inputB, .outputB:
            guard stages.isEmpty, starts.isEmpty, aInput == nil, role == .bInput else {
                throw RunContractError.invalidIdentity
            }
        case .inputA:
            guard mode.requiredInputStages >= 2, stages.count == 1, starts.count == 1, aInput != nil else {
                throw RunContractError.invalidIdentity
            }
        case .outputA:
            guard mode.requiredInputStages == 3, stages.count == 2, starts.count == 1, aInput != nil else {
                throw RunContractError.invalidIdentity
            }
        }
        try validateFormatIssue(issue)
        try validateReason()
    }

    private func validateFormatIssue(_ issue: SilentIssue?) throws {
        guard let formatIssue else { return }
        guard reason == .formatChanged, issue == .format else { throw RunContractError.invalidIdentity }
        if formatIssue == .unstable {
            guard (stage == .inputB && role == .bInput) || (stage == .inputA && role == .aInput) else {
                throw RunContractError.invalidIdentity
            }
        }
    }

    private func validateReason() throws {
        switch reason {
        case .prepare:
            guard bInput == Counts(), aInput == nil || aInput == Counts(),
                (stage == .inputB && role == .bInput) || (stage == .inputA && role == .aInput)
            else { throw RunContractError.invalidIdentity }
        case .start:
            guard
                (stage == .inputB && role == .bInput && bInput == Counts())
                    || (stage == .inputA && role == .aInput && aInput == Counts())
            else { throw RunContractError.invalidIdentity }
        case .noSignal:
            guard Self.silentRole(aInput: aInput, bInput: bInput) == role else {
                throw RunContractError.invalidIdentity
            }
        case .read, .invalidCounters, .formatChanged, .noProgress:
            guard role != .both else { throw RunContractError.invalidIdentity }
        }
    }
}
