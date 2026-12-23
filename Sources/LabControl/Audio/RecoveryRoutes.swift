import Foundation

struct RecoveryBinding: Equatable {
    let endpoints: [String: Endpoint]
    let formats: SilentRoutes.Snapshot
    let defaults: AudioDefaults?
    var switchedToB = false
    var splitAlertUID: String?
    var wakeAlertFallbackUID: String?

    init(endpoints: [String: Endpoint], formats: SilentRoutes.Snapshot, defaults: AudioDefaults? = nil) {
        self.endpoints = endpoints
        self.formats = formats
        self.defaults = defaults
    }

    var deviceIDs: [UInt32] {
        ["aInput", "bInput", "aOutput", "bOutput"].map { endpoints[$0]!.deviceID }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        return lhs.formats == rhs.formats && lhs.defaults == rhs.defaults && lhs.switchedToB == rhs.switchedToB
            && lhs.splitAlertUID == rhs.splitAlertUID && lhs.wakeAlertFallbackUID == rhs.wakeAlertFallbackUID
            && roles.allSatisfy {
                lhs.endpoints[$0]?.uid == rhs.endpoints[$0]?.uid
                    && lhs.endpoints[$0]?.deviceID == rhs.endpoints[$0]?.deviceID
            }
    }
}

enum RecoverySamplePurpose {
    case strict, loss, reconnected, woken
}

enum RecoveryDefaultsError: Error {
    case unavailable
}

struct RecoveryWakeMissingOther: Error {}

struct RecoveryDefaultsMismatch: Error {
    let presence: RecoveryPresence
    let unavailable: Bool
}

enum RecoveryPresence: Equatable {
    case missingA, missingOther, partial, busy
    case idle(RecoveryBinding)

    var detail: String {
        switch self {
        case .missingA: return "missingA"
        case .missingOther: return "missingOther"
        case .partial: return "partial"
        case .busy: return "busy"
        case .idle: return "idle"
        }
    }
}

final class RecoveryRoutes {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let selected: [Endpoint]
    let initialDefaults: AudioDefaults
    var recoveryDefaults: AudioDefaults
    private let readInventory: () throws -> [Endpoint]
    let defaults: () throws -> AudioDefaults
    let builtInUID: (UInt32, Bool) -> String?
    let observe: (Endpoint, Bool) throws -> SilentRoutes.Observation
    var verifyAlert: ((UInt32, String) throws -> Void)?
    var alignedWake: (original: RecoveryBinding, expected: RecoveryBinding)?
    var acceptedWakeBinding: RecoveryBinding?
    var pinnedWakeBinding: RecoveryBinding?
    var observedDefaults: RecoveryDefaultRoles?
    var originalSplitPair: Int?
    var initialAlertFallback: (id: UInt32, uid: String)?
    var initialAlertFallbackViolated = false
    var wakeAlertFallbackViolated = false
    private var resolvedRoles: [UInt32: String] = [:]
    var initialSwitchEligible = false

    init(
        endpoints: [String: Endpoint],
        inventory: (() throws -> [Endpoint])? = nil,
        defaults: @escaping () throws -> AudioDefaults = audioDefaults,
        builtInUID: @escaping (UInt32, Bool) -> String? = { _, _ in nil },
        observe: @escaping (Endpoint, Bool) throws -> SilentRoutes.Observation = {
            try $0.silentObservation(input: $1)
        }
    ) throws {
        selected = try SilentRoutes.validateSelection(endpoints)
        let initial = try defaults()
        initialDefaults = initial
        recoveryDefaults = initial
        guard Self.available(initial) else { throw RecoveryDefaultsError.unavailable }
        let selection = selected
        self.readInventory = inventory ?? { try recoveryInventory(selected: selection) }
        self.defaults = defaults
        self.builtInUID = builtInUID
        self.observe = observe
    }

    func resolve(uniqueOwners: Bool = false) throws -> [String: Endpoint] {
        let devices = try readInventory()
        var resolved: [String: Endpoint] = [:]
        for index in roles.indices {
            let matches = devices.filter { $0.uid == selected[index].uid }
            guard matches.count <= 1 else { throw SilentRoutes.Blocked.selection }
            if let endpoint = matches.first {
                if uniqueOwners && devices.filter({ $0.deviceID == endpoint.deviceID }).count != 1 {
                    throw SilentRoutes.Blocked.selection
                }
                resolvedRoles[endpoint.deviceID] = roles[index]
                guard endpoint.transport == selected[index].transport, endpoint.isBluetooth,
                    endpoint.deviceID > 1,
                    index < 2 ? endpoint.inputChannels == 1 : endpoint.outputChannels > 0
                else { throw SilentRoutes.Blocked.deviceChanged }
                resolved[roles[index]] = endpoint
            }
        }
        guard Set(resolved.values.map(\.deviceID)).count == resolved.count else {
            throw SilentRoutes.Blocked.selection
        }
        return resolved
    }

    func sample(_ purpose: RecoverySamplePurpose = .strict) throws -> RecoveryPresence {
        observedDefaults = nil
        if initialAlertFallbackViolated { throw SilentRoutes.Blocked.defaultsChanged }
        do {
            return try recoveryRead {
                if purpose == .loss { return try self.sampleLoss() }
                if purpose == .reconnected { return try self.sampleReconnected() }
                if purpose == .woken { return try self.sampleWake() }
                return try self.sampleStrict()
            }
        } catch var failure as RecoveryReadFailure {
            if let id = failure.deviceID {
                failure.role =
                    failure.role ?? resolvedRoles[id]
                    ?? roles.indices.first(where: { selected[$0].deviceID == id }).map { roles[$0] }
                    ?? (id == 1 ? "other" : "unknown")
            }
            throw failure
        }
    }

}

extension RecoveryRoutes {
    private func sampleStrict() throws -> RecoveryPresence {
        let before = try defaults()
        let resolved = try resolve()
        observedDefaults = projectDefaults(before, resolved: resolved).roles
        if let fallback = initialAlertFallback {
            try validateInitialAlertFallback(before, fallback: fallback, resolved: resolved, remapping: false)
        }
        var unavailable = !Self.available(before)
        var changed = before != recoveryDefaults
        func captureDefaults() throws -> AudioDefaults {
            let current = try readObservedDefaults(resolved)
            if let fallback = initialAlertFallback {
                try validateInitialAlertFallback(
                    current, fallback: fallback, resolved: resolve(), remapping: false)
            }
            unavailable = unavailable || !Self.available(current)
            changed = changed || current != recoveryDefaults
            return recoveryDefaults
        }
        let result = try sampleChecked(resolved, defaults: captureDefaults)
        if result == .missingOther { return result }
        _ = try captureDefaults()
        if unavailable { throw RecoveryDefaultsError.unavailable }
        if changed { throw SilentRoutes.Blocked.defaultsChanged }
        if case .idle(let binding) = result {
            recordInitialBinding(binding, resolved: resolved)
        }
        return result
    }

    private func recordInitialBinding(_ binding: RecoveryBinding, resolved: [String: Endpoint]) {
        if recoveryDefaults == initialDefaults && initialAlertFallback == nil {
            originalSplitPair = originalPair(resolved: resolved)
        }
        initialSwitchEligible =
            initialDefaults.input == selected[0].deviceID
            && initialDefaults.output == selected[2].deviceID
            && initialDefaults.systemOutput == selected[2].deviceID
            && binding.endpoints["aInput"]?.deviceID == initialDefaults.input
            && binding.endpoints["aOutput"]?.deviceID == initialDefaults.output
    }

    func checkedDefaults() throws -> AudioDefaults {
        let current = try defaults()
        guard current == initialDefaults else { throw SilentRoutes.Blocked.defaultsChanged }
        return current
    }

    private func readObservedDefaults(_ resolved: [String: Endpoint]) throws -> AudioDefaults {
        do {
            let current = try defaults()
            observedDefaults = projectDefaults(current, resolved: resolved).roles
            return current
        } catch {
            observedDefaults = nil
            throw error
        }
    }

    func sampleReconnected(wake: Bool = false) throws -> RecoveryPresence {
        var first: AudioDefaults?
        var unavailable = false
        var changed = false
        var resolved: [String: Endpoint] = [:]
        var splitUID: String?
        var splitInvalid = false
        func recordObservation(_ current: AudioDefaults) {
            let observation = projectDefaults(current, resolved: resolved)
            observedDefaults = observation.roles
            if wake && initialAlertFallback == nil {
                let uid = splitAlertUID(current, resolved: resolved, observation: observation)
                if let splitUID, uid != splitUID { splitInvalid = true }
                if splitUID == nil { splitUID = uid }
                if uid == nil { splitInvalid = true }
            }
        }
        func captureDefaults() throws -> AudioDefaults {
            do {
                let current = try defaults()
                if !resolved.isEmpty {
                    recordObservation(current)
                    if wake, let fallback = initialAlertFallback {
                        try validateWakeFallbackSample(current, fallback: fallback, resolved: resolved)
                    }
                }
                unavailable = unavailable || !Self.available(current)
                if let first { changed = changed || current != first } else { first = current }
            } catch {
                observedDefaults = nil
                if wake { throw error }
                unavailable = true
            }
            return recoveryDefaults
        }
        _ = try captureDefaults()
        resolved = try resolve()
        if wake, let first, let uid = wakeAlertFallbackUID(first, resolved: resolved) {
            return try sampleWakeAlertFallback(first, resolved: resolved, uid: uid)
        }
        if let first {
            recordObservation(first)
            if wake, let fallback = initialAlertFallback {
                try validateInitialAlertFallback(first, fallback: fallback, resolved: resolved, remapping: true)
            }
        }
        let result = try sampleReconnectedChecked(resolved, defaults: captureDefaults)
        if result == .missingOther { return result }
        return try finishReconnectedSample(
            result, first: first, resolved: resolved, status: (unavailable, changed),
            wake: (wake, wake && !splitInvalid ? splitUID : nil))
    }

    private func sampleReconnectedChecked(
        _ resolved: [String: Endpoint], defaults: @escaping () throws -> AudioDefaults
    ) throws -> RecoveryPresence {
        do {
            let result = try sampleChecked(resolved, defaults: defaults)
            if result != .missingOther { _ = try defaults() }
            return result
        } catch is RecoveryWakeMissingOther {
            return .missingOther
        }
    }

    private func finishReconnectedSample(
        _ result: RecoveryPresence, first: AudioDefaults?, resolved: [String: Endpoint],
        status: (unavailable: Bool, changed: Bool), wake: (enabled: Bool, split: String?)
    ) throws -> RecoveryPresence {
        let switched = first.flatMap { classifyDefaults($0, resolved: resolved, exactRole: wake.enabled) }
        if status.unavailable || status.changed || (switched == nil && wake.split == nil) {
            throw RecoveryDefaultsMismatch(presence: result, unavailable: status.unavailable)
        }
        if case .idle(let binding) = result, let first {
            var returned = RecoveryBinding(endpoints: binding.endpoints, formats: binding.formats, defaults: first)
            returned.switchedToB = switched ?? false
            returned.splitAlertUID = wake.split
            if wake.enabled { acceptedWakeBinding = returned }
            return .idle(returned)
        }
        return result
    }

    func classifyDefaults(
        _ current: AudioDefaults, resolved: [String: Endpoint], exactRole: Bool
    ) -> Bool? {
        guard Self.available(current) else { return nil }
        if exactRole && initialAlertFallback == nil && isWakeSwitch(current, resolved: resolved) { return true }
        let resolvedIDs = Set(resolved.values.map(\.deviceID))
        func valid(_ initial: UInt32, _ value: UInt32, _ indices: [Int], pinned: Bool = false) -> Bool {
            if let original = indices.first(where: { selected[$0].deviceID == initial }) {
                if exactRole || pinned { return resolved[roles[original]]?.deviceID == value }
                return indices.contains { resolved[roles[$0]]?.deviceID == value }
            }
            return value == initial && !resolvedIDs.contains(value)
        }
        let aligned = recoveryDefaults != initialDefaults
        guard
            valid(recoveryDefaults.input, current.input, [0, 1], pinned: aligned)
                && valid(recoveryDefaults.output, current.output, [2, 3], pinned: aligned)
                && valid(recoveryDefaults.systemOutput, current.systemOutput, [2, 3], pinned: aligned)
        else { return nil }
        return false
    }

    private func isWakeSwitch(_ current: AudioDefaults, resolved: [String: Endpoint]) -> Bool {
        guard initialSwitchEligible, roles.allSatisfy({ resolved[$0] != nil }),
            current != initialDefaults,
            let input = resolved["bInput"], let output = resolved["bOutput"]
        else { return false }
        return current.input == input.deviceID && current.output == output.deviceID
            && current.systemOutput == output.deviceID
    }

    static func available(_ defaults: AudioDefaults) -> Bool {
        defaults.input != 0 && defaults.output != 0 && defaults.systemOutput != 0
    }

    private func checkRemainingB(_ resolved: [String: Endpoint]) throws {
        for index in [1, 3] {
            let endpoint = resolved[roles[index]]!
            let observation = try observe(endpoint, index == 1)
            guard observation.uid == endpoint.uid, observation.alive,
                observation.transport == endpoint.transport, observation.rate.isFinite, observation.rate > 0,
                index == 1 ? observation.channels == 1 : observation.channels > 0
            else { throw SilentRoutes.Blocked.deviceChanged }
        }
    }

    private func sampleLoss() throws -> RecoveryPresence {
        let resolved = try resolve()
        if resolved[roles[1]] == nil || resolved[roles[3]] == nil { return .missingOther }
        try checkRemainingB(resolved)
        let missingInput = resolved[roles[0]] == nil
        let missingOutput = resolved[roles[2]] == nil
        if missingInput || missingOutput { return missingInput && missingOutput ? .missingA : .partial }
        var busy = false
        func format(_ index: Int) throws -> SilentRoutes.Format {
            let endpoint = resolved[roles[index]]!
            let value = try observe(endpoint, index < 2)
            guard value.uid == endpoint.uid, value.alive, value.transport == endpoint.transport,
                value.rate.isFinite, value.rate > 0,
                index < 2 ? value.channels == 1 : value.channels > 0
            else { throw SilentRoutes.Blocked.deviceChanged }
            busy = busy || value.busy
            return .init(rate: value.rate, channels: value.channels)
        }
        func snapshot() throws -> SilentRoutes.Snapshot {
            try .init(aInput: format(0), bInput: format(1), aOutput: format(2), bOutput: format(3))
        }
        let first = try snapshot()
        let second = try snapshot()
        guard first == second else { throw SilentRoutes.Blocked.formatChanged }
        if busy { return .busy }
        return .idle(RecoveryBinding(endpoints: resolved, formats: first))
    }

    func sampleChecked(
        _ resolved: [String: Endpoint], defaults: @escaping () throws -> AudioDefaults
    ) throws -> RecoveryPresence {
        let missingB = resolved[roles[1]] == nil || resolved[roles[3]] == nil
        let missingInputs = [resolved[roles[0]] == nil, resolved[roles[2]] == nil]
        if missingB { return .missingOther }
        if missingInputs.contains(true) {
            try checkRemainingB(resolved)
            return missingInputs.allSatisfy({ $0 }) ? .missingA : .partial
        }
        _ = try SilentRoutes.validateSelection(resolved)
        let guardRoutes = try SilentRoutes(endpoints: resolved, defaults: defaults, observe: observe)
        do {
            let first = try guardRoutes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
            let formats = try guardRoutes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
            guard first == formats else { throw SilentRoutes.Blocked.formatChanged }
            return .idle(RecoveryBinding(endpoints: resolved, formats: formats))
        } catch SilentRoutes.Blocked.busy {
            return .busy
        }
    }
}
