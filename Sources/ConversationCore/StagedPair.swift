import Foundation

public enum StagedOrder: String, Codable, Sendable {
    case ab = "A->B"
    case ba = "B->A"

    public static let duration: Double = 60
    public var anchor: String { self == .ab ? "A" : "B" }
    public var peer: String { self == .ab ? "B" : "A" }
}

/// One input stays open while a second joins it. The caller supplies consecutive
/// observations, resetting both counters at the start of the paired phase.
public struct StagedPair {
    public struct Input: Codable, Sendable {
        public let frames: UInt64
        public let nonzeroSamples: UInt64
        public let rms: Double?

        public init(frames: UInt64, nonzeroSamples: UInt64, rms: Double? = nil) {
            self.frames = frames
            self.nonzeroSamples = nonzeroSamples
            self.rms = rms
        }
    }

    public struct Window: Codable, Sendable {
        public let seconds: Double
        public let first: Input
        public let second: Input?

        public init(seconds: Double, first: Input, second: Input?) {
            self.seconds = seconds
            self.first = first
            self.second = second
        }
    }

    public enum Finding: String, Codable, Sendable {
        case silentAnchor, silentPeer, lostAnchor, lostPeer, lostBoth, stalled, sustained
    }

    public enum Problem: Error { case invalidWindow }

    public private(set) var readyForPeer = false
    public private(set) var finding: Finding?
    public private(set) var sustainedSeconds = 0.0
    private var elapsed = 0.0
    private var activeAnchor = 0.0
    private var sawFrames = false
    private var sawJointSignal = false
    private let identitySchedule: StagedIdentity.Schedule?
    private let ordered: Bool
    private var identityEnabled: Bool { identitySchedule != nil }
    private var segments: [StagedIdentity.Segment] = []
    private var identityPhase: Int?
    private var identityPhaseStart = 0.0
    private var firstFrames = 0.0
    private var secondFrames = 0.0
    public private(set) var firstJoint = false

    public var identity: StagedIdentity? {
        identityEnabled ? StagedIdentity.evaluate(segments, complete: finding == .sustained) : nil
    }

    public init(identity: StagedIdentity.Schedule? = nil) {
        identitySchedule = identity
        ordered = false
    }

    public init(order: StagedOrder) {
        identitySchedule = nil
        ordered = true
    }

    /// A one-off nonzero block must never qualify either the anchor or the pair.
    public mutating func observe(_ window: Window) throws {
        func valid(_ input: Input) -> Bool {
            guard input.nonzeroSamples <= input.frames else { return false }
            guard let rms = input.rms else { return !identityEnabled && !ordered }
            return (identityEnabled || ordered) && rms.isFinite && rms >= 0
                && ((rms == 0) == (input.nonzeroSamples == 0))
        }
        guard finding == nil, readyForPeer == (window.second != nil),
            (0.25...0.5).contains(window.seconds),
            valid(window.first), window.second.map(valid) ?? true
        else {
            throw Problem.invalidWindow
        }
        firstJoint = false
        elapsed += window.seconds
        if window.first.frames == 0 {
            if readyForPeer || sawFrames || elapsed >= 0.5 { finding = .stalled }
        } else if let peer = window.second {
            observePair(anchor: window.first, peer: peer, seconds: window.seconds)
        } else {
            sawFrames = true
            activeAnchor = window.first.nonzeroSamples > 0 ? activeAnchor + window.seconds : 0
            if elapsed >= 3 && activeAnchor >= 1 {
                readyForPeer = true
                sawFrames = false
                elapsed = 0
            } else if elapsed >= 5 {
                finding = .silentAnchor
            }
        }
    }

    private mutating func observePair(anchor: Input, peer: Input, seconds: Double) {
        if peer.frames == 0 {
            if sawFrames || elapsed >= 0.5 { finding = .stalled }
            if anchor.nonzeroSamples == 0 && finding == nil { finding = .lostAnchor }
            return
        }
        sawFrames = true
        if let identitySchedule, sawJointSignal, anchor.nonzeroSamples > 0, peer.nonzeroSamples > 0 {
            recordIdentity(anchor: anchor, peer: peer, seconds: seconds, schedule: identitySchedule)
            return
        }
        if anchor.nonzeroSamples == 0 {
            finding = peer.nonzeroSamples == 0 ? .lostBoth : .lostAnchor
        } else if peer.nonzeroSamples == 0 {
            if sawJointSignal {
                finding = .lostPeer
            } else if elapsed >= 2 {
                finding = .silentPeer
            }
        } else if !sawJointSignal {
            // Exclude the window containing the first signal. It can include startup silence.
            sawJointSignal = true
            firstJoint = true
        } else {
            sustainedSeconds += seconds
            if sustainedSeconds >= (ordered ? StagedOrder.duration : 10) { finding = .sustained }
        }
    }

    private mutating func recordIdentity(
        anchor: Input, peer: Input, seconds: Double, schedule: StagedIdentity.Schedule
    ) {
        let start = sustainedSeconds
        let end = start + seconds
        let phases = schedule == .paced ? StagedIdentity.phases : StagedIdentity.originalPhases
        if let phaseIndex = phases.firstIndex(where: { $0.start <= start && start < $0.end }) {
            if identityPhase != phaseIndex {
                identityPhase = phaseIndex
                identityPhaseStart = start
                firstFrames = 0
                secondFrames = 0
            }
            if start - identityPhaseStart >= 0.5 - 1e-9 {
                let phase = phases[phaseIndex]
                let firstCount = Double(anchor.frames)
                let secondCount = Double(peer.frames)
                if firstFrames > 0, let index = segments.indices.last {
                    let old = segments[index]
                    func combined(_ previous: Double, _ previousFrames: Double, _ current: Double, _ frames: Double)
                        -> Double
                    {
                        let total = previousFrames + frames
                        return hypot(previous * sqrt(previousFrames / total), current * sqrt(frames / total))
                    }
                    segments[index] = .init(
                        cue: phase.cue, start: old.start, duration: old.duration + seconds,
                        firstRMS: combined(old.firstRMS, firstFrames, anchor.rms!, firstCount),
                        secondRMS: combined(old.secondRMS, secondFrames, peer.rms!, secondCount))
                } else {
                    segments.append(
                        .init(
                            cue: phase.cue, start: start, duration: seconds,
                            firstRMS: anchor.rms!, secondRMS: peer.rms!))
                }
                firstFrames += firstCount
                secondFrames += secondCount
            }
        }
        sustainedSeconds = end
        if sustainedSeconds >= schedule.rawValue { finding = .sustained }
    }
}
