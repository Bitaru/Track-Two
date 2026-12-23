public struct RouteEndpoint: Sendable, Equatable, Encodable {
    public enum State: String, Sendable, Equatable, Encodable {
        case visible, hidden, absent, unknown
    }

    public let state: State
    public let id: UInt32?
    public let idle: Bool?

    public init(state: State, id: UInt32? = nil, idle: Bool? = nil) {
        self.state = state
        self.id = id
        self.idle = idle
    }

    private enum CodingKeys: String, CodingKey { case state, idle }

    fileprivate var usable: Bool { state == .visible && id != nil && id != 0 && idle == true }
}

public struct RouteSnapshot: Sendable, Equatable, Encodable {
    public enum Profile: String, Sendable, Equatable, Encodable {
        case media, voice, virtual, unknown

        fileprivate var physical: Bool { self == .media || self == .voice }
    }

    public let aInput: RouteEndpoint
    public let aOutput: RouteEndpoint
    public let bInput: RouteEndpoint
    public let bOutput: RouteEndpoint
    public let aProfile: Profile
    public let bProfile: Profile
    public let bIsDefaultOutput: Bool?

    public init(
        aInput: RouteEndpoint, aOutput: RouteEndpoint, bInput: RouteEndpoint,
        bOutput: RouteEndpoint, aProfile: Profile, bProfile: Profile,
        bIsDefaultOutput: Bool?
    ) {
        self.aInput = aInput
        self.aOutput = aOutput
        self.bInput = bInput
        self.bOutput = bOutput
        self.aProfile = aProfile
        self.bProfile = bProfile
        self.bIsDefaultOutput = bIsDefaultOutput
    }

    public var ready: Bool {
        aInput.usable && aOutput.usable && bInput.usable && bOutput.usable
            && aProfile.physical && bProfile.physical
    }
}

/// Evaluates observations only; it never requests a connection or changes a route.
public struct RouteGuide {
    public enum Action: Equatable {
        case wait, connectA
        case finish(String)
    }

    private var lastTime: Double?
    private var stableSince: Double?
    private var stableSnapshot: RouteSnapshot?
    private var anchorInput: UInt32?
    private var anchorOutput: UInt32?
    private var seenAInput: UInt32?
    private var seenAOutput: UInt32?
    private var cued = false

    public init() {}

    public mutating func observe(_ snapshot: RouteSnapshot, at time: Double) -> Action {
        if let lastTime, time < lastTime || time - lastTime > 0.25 {
            stableSince = nil
            stableSnapshot = nil
        }
        lastTime = time

        if !cued {
            if snapshot.aInput.state == .hidden || snapshot.aOutput.state == .hidden {
                return .finish("hiddenA")
            }
            if snapshot.aInput.state == .visible || snapshot.aOutput.state == .visible {
                return .finish("earlyA")
            }
            let qualified =
                snapshot.aInput.state == .absent && snapshot.aOutput.state == .absent
                && snapshot.bInput.usable && snapshot.bOutput.usable
                && snapshot.bProfile.physical && snapshot.bIsDefaultOutput == true
            guard stable(qualified, snapshot: snapshot, time: time) else { return .wait }
            cued = true
            anchorInput = snapshot.bInput.id
            anchorOutput = snapshot.bOutput.id
            stableSince = nil
            stableSnapshot = nil
            return .connectA
        }

        guard snapshot.bInput.usable, snapshot.bOutput.usable,
            snapshot.bInput.id == anchorInput, snapshot.bOutput.id == anchorOutput,
            snapshot.bProfile.physical
        else { return .finish("lostB") }
        if snapshot.aInput.state == .visible, let id = snapshot.aInput.id, id != 0 {
            if let seenAInput, seenAInput != id { return .finish("changedA") }
            seenAInput = id
        }
        if snapshot.aOutput.state == .visible, let id = snapshot.aOutput.id, id != 0 {
            if let seenAOutput, seenAOutput != id { return .finish("changedA") }
            seenAOutput = id
        }
        return stable(snapshot.ready, snapshot: snapshot, time: time) ? .finish("ready") : .wait
    }

    private mutating func stable(_ qualified: Bool, snapshot: RouteSnapshot, time: Double) -> Bool {
        guard qualified else {
            stableSince = nil
            stableSnapshot = nil
            return false
        }
        // Default output may change after the cue; it does not affect final stability.
        let same: Bool
        if let previous = stableSnapshot {
            same =
                previous.aInput == snapshot.aInput && previous.aOutput == snapshot.aOutput
                && previous.bInput == snapshot.bInput && previous.bOutput == snapshot.bOutput
                && previous.aProfile == snapshot.aProfile && previous.bProfile == snapshot.bProfile
                && (cued || previous.bIsDefaultOutput == snapshot.bIsDefaultOutput)
        } else {
            same = false
        }
        if !same { stableSince = time }
        stableSnapshot = snapshot
        return time - (stableSince ?? time) >= 0.5
    }
}
