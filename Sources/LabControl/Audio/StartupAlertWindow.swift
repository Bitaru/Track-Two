import CoreAudio

extension SilentRoutes {
    struct BridgeWindow {
        let now: () -> Double
        let event: (String) throws -> Void
        let recovery: Bool
        let builtInEligible: Bool
        let alertFallbackEligible: Bool
        let startedAt: Double
        var alertFallbackPending = false
        var departed = false
        var unsafeIntermediate = false
        var candidate: AudioDefaults?
        var since = 0.0
        var observedAt: Double?
        var lastTime: Double?
    }

    struct Format: Codable, Equatable, Sendable {
        let rate: Double
        let channels: Int
    }

    struct Snapshot: Codable, Equatable, Sendable {
        let aInput: Format
        let bInput: Format
        let aOutput: Format
        let bOutput: Format
    }

    struct Observation {
        let uid: String
        let alive: Bool
        let transport: UInt32
        let rate: Double
        let channels: Int
        let busy: Bool
    }

    enum Blocked: Error, Equatable {
        case selection, defaultsChanged, deviceChanged, busy, formatChanged, quiescing
    }

    static func validateSelection(_ endpoints: [String: Endpoint]) throws -> [Endpoint] {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        guard endpoints.count == roles.count else { throw Blocked.selection }
        let selected = roles.compactMap { endpoints[$0] }
        guard selected.count == roles.count,
            Set(selected.map(\.uid)).count == roles.count,
            Set(selected.map(\.deviceID)).count == roles.count,
            selected.allSatisfy({
                !$0.uid.isEmpty && $0.deviceID != kAudioObjectUnknown && $0.deviceID != kAudioObjectSystemObject
                    && $0.isBluetooth
            }),
            selected[0].inputChannels == 1, selected[1].inputChannels == 1,
            selected[2].outputChannels > 0, selected[3].outputChannels > 0
        else {
            throw Blocked.selection
        }
        return selected
    }
}
