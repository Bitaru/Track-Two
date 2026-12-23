/// Evaluates silent output progress while both input signals remain available.
/// Input A always starts first; `order` controls only the output sequence.
public struct SilentPlayback {
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case anchor, baseline, first, both, second, recovery
    }

    public struct Output: Codable, Sendable {
        public let callbacks: UInt64
        public let frames: UInt64

        public init(callbacks: UInt64, frames: UInt64) {
            self.callbacks = callbacks
            self.frames = frames
        }
    }

    public struct Window: Codable, Sendable {
        public let stage: Stage
        public let seconds: Double
        public let aInput: StagedPair.Input
        public let bInput: StagedPair.Input?
        public let aOutput: Output?
        public let bOutput: Output?

        public init(
            stage: Stage, seconds: Double, aInput: StagedPair.Input, bInput: StagedPair.Input?,
            aOutput: Output?, bOutput: Output?
        ) {
            self.stage = stage
            self.seconds = seconds
            self.aInput = aInput
            self.bInput = bInput
            self.aOutput = aOutput
            self.bOutput = bOutput
        }
    }

    public enum Finding: String, Codable, Sendable {
        case sustained
        case silentA, silentB, lostA, lostB, lostBoth
        case missingAFrames, missingBFrames, missingBothFrames
        case stalledAOutput, stalledBOutput, stalledBothOutputs
    }

    public enum Problem: Error { case invalidWindow }

    public private(set) var stage: Stage = .anchor
    public private(set) var finding: Finding?
    public private(set) var stageSeconds = 0.0
    private let order: StagedOrder
    private var pair = StagedPair()
    private var anchorSignalSeconds = 0.0

    public init(order: StagedOrder) {
        self.order = order
    }

    public var wantsAOutput: Bool {
        stage == .both || (stage == .first && order == .ab) || (stage == .second && order == .ba)
    }

    public var wantsBOutput: Bool {
        stage == .both || (stage == .first && order == .ba) || (stage == .second && order == .ab)
    }

    public mutating func observe(_ window: Window) throws {
        try validate(window)
        if stage == .anchor || stage == .baseline {
            try observeStartup(window)
        } else if let peer = window.bInput {
            observePlayback(window, peer: peer)
        }
    }

    private func validate(_ window: Window) throws {
        guard finding == nil, window.stage == stage, (0.25...0.5).contains(window.seconds),
            (window.bInput != nil) == (stage != .anchor),
            (window.aOutput != nil) == wantsAOutput, (window.bOutput != nil) == wantsBOutput,
            validInput(window.aInput), window.bInput.map(validInput) ?? true,
            window.aOutput.map(validOutput) ?? true, window.bOutput.map(validOutput) ?? true
        else {
            throw Problem.invalidWindow
        }
    }

    private func validInput(_ input: StagedPair.Input) -> Bool {
        guard input.nonzeroSamples <= input.frames, let rms = input.rms,
            rms.isFinite, rms >= 0
        else { return false }
        return (rms == 0) == (input.nonzeroSamples == 0)
    }

    private func validOutput(_ output: Output) -> Bool {
        output.frames == 0 || (output.callbacks > 0 && output.callbacks <= output.frames)
    }

    private mutating func observeStartup(_ window: Window) throws {
        if stage == .anchor && pair.readyForPeer {
            observeRemainingAnchor(window)
            return
        }
        // The unordered StagedPair accepts nil RMS after the levels are validated above.
        let anchor = StagedPair.Input(frames: window.aInput.frames, nonzeroSamples: window.aInput.nonzeroSamples)
        let peer = window.bInput.map { StagedPair.Input(frames: $0.frames, nonzeroSamples: $0.nonzeroSamples) }
        try pair.observe(.init(seconds: window.seconds, first: anchor, second: peer))
        if stage == .anchor {
            stageSeconds += window.seconds
            anchorSignalSeconds = window.aInput.nonzeroSamples > 0 ? anchorSignalSeconds + window.seconds : 0
        } else {
            stageSeconds = pair.sustainedSeconds
        }
        if let result = pair.finding {
            applyStartupFinding(result, window: window)
        } else if stage == .anchor && pair.readyForPeer && anchorSignalSeconds >= 3 {
            stage = .baseline
            stageSeconds = 0
        }
    }

    private mutating func observeRemainingAnchor(_ window: Window) {
        stageSeconds += window.seconds
        if window.aInput.frames == 0 {
            finding = .missingAFrames
            return
        }
        anchorSignalSeconds = window.aInput.nonzeroSamples > 0 ? anchorSignalSeconds + window.seconds : 0
        if anchorSignalSeconds >= 3 {
            stage = .baseline
            stageSeconds = 0
        } else if stageSeconds >= 5 {
            finding = .silentA
        }
    }

    private mutating func applyStartupFinding(_ result: StagedPair.Finding, window: Window) {
        switch result {
        case .sustained:
            stage = .first
            stageSeconds = 0
        case .silentAnchor: finding = .silentA
        case .silentPeer: finding = .silentB
        case .lostAnchor: finding = .lostA
        case .lostPeer: finding = .lostB
        case .lostBoth: finding = .lostBoth
        case .stalled: finding = missingFrames(aInput: window.aInput, bInput: window.bInput)
        }
    }

    private mutating func observePlayback(_ window: Window, peer: StagedPair.Input) {
        if window.aInput.frames == 0 || peer.frames == 0 {
            finding = missingFrames(aInput: window.aInput, bInput: peer)
        } else if window.aInput.nonzeroSamples == 0 || peer.nonzeroSamples == 0 {
            finding =
                window.aInput.nonzeroSamples == 0
                ? (peer.nonzeroSamples == 0 ? .lostBoth : .lostA) : .lostB
        } else {
            observeOutputs(window)
        }
    }

    private mutating func observeOutputs(_ window: Window) {
        let stalledA = window.aOutput.map { $0.callbacks == 0 || $0.frames == 0 } ?? false
        let stalledB = window.bOutput.map { $0.callbacks == 0 || $0.frames == 0 } ?? false
        if stalledA || stalledB {
            finding = stalledA ? (stalledB ? .stalledBothOutputs : .stalledAOutput) : .stalledBOutput
            return
        }
        stageSeconds += window.seconds
        if stageSeconds >= (stage == .both ? 10.0 : 3.0) {
            advance()
        }
    }

    private mutating func advance() {
        switch stage {
        case .first: stage = .both
        case .both: stage = .second
        case .second: stage = .recovery
        case .recovery: finding = .sustained
        case .anchor, .baseline: break
        }
        if finding == nil { stageSeconds = 0 }
    }

    private func missingFrames(aInput: StagedPair.Input, bInput: StagedPair.Input?) -> Finding {
        if aInput.frames == 0 { return bInput?.frames == 0 ? .missingBothFrames : .missingAFrames }
        return .missingBFrames
    }
}
