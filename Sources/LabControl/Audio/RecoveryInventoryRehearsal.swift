import CoreAudio

// Inventory reads are sequenced, not timed, so each transition is observed deterministically.
final class RecoveryInventoryRehearsal {
    unowned let fixture: RecoveryRehearsalFixture
    private var lossReads = 0
    private var returnReads = 0
    private var lossPartialAt: Double?
    private var returnCompleteAt: Double?
    private let roles = ["aInput", "bInput", "aOutput", "bOutput"]

    init(fixture: RecoveryRehearsalFixture) {
        self.fixture = fixture
    }

    func routes() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: fixture.binding.endpoints,
            inventory: { try self.inventory() },
            defaults: { self.defaults() },
            observe: { endpoint, input in
                let role = input ? "bInput" : "bOutput"
                let busy =
                    !self.fixture.waiting && self.lossReads >= 3
                    && endpoint.deviceID == self.fixture.binding.endpoints[role]!.deviceID
                if busy {
                    self.fixture.busyBObservations += 1
                    self.fixture.busyBRoles.insert(role)
                    if self.lossReads > self.fixture.staleLossReadCount + 1 {
                        self.fixture.busyBAbsentRoles.insert(role)
                    }
                }
                return SilentRoutes.Observation(
                    uid: endpoint.uid, alive: true, transport: endpoint.transport, rate: 44_100,
                    channels: input ? 1 : 2, busy: busy)
            })
    }

    private func defaults() -> AudioDefaults {
        if fixture.samplePurpose == .loss { fixture.lossDefaultReads += 1 }
        let original = fixture.binding.endpoints
        let baseline = AudioDefaults(
            input: original["bInput"]!.deviceID, output: original["bOutput"]!.deviceID,
            systemOutput: original["aOutput"]!.deviceID)
        guard let start = lossPartialAt else { return baseline }
        let unavailable = AudioDefaults(input: 0, output: 0, systemOutput: 0)
        let fallbackEndpoints = fixture.waiting ? fixture.freshBinding.endpoints : original
        let fallback = AudioDefaults(
            input: fallbackEndpoints["bInput"]!.deviceID,
            output: fallbackEndpoints["bOutput"]!.deviceID, systemOutput: 92)
        if let failure = stagedDefaultFailure(unavailable: unavailable, fallback: fallback) {
            return failure
        }
        if fixture.clock - start < 0.15 { return unavailable }
        guard fixture.waiting, let complete = returnCompleteAt else { return fallback }
        return returnDefaults(baseline: baseline, fallback: fallback, complete: complete)
    }

    private func stagedDefaultFailure(unavailable: AudioDefaults, fallback: AudioDefaults) -> AudioDefaults? {
        if fixture.stagedFailure == "lossUnknown" { return unavailable }
        if fixture.stagedFailure == "lossChanged" { return fallback }
        if returnReads > 0 {
            if fixture.stagedFailure == "returnUnknown" { return unavailable }
            if fixture.stagedFailure == "returnChanged" { return fallback }
        }
        if fixture.rechecked && fixture.stagedFailure == "afterApproval" { return fallback }
        if fixture.rechecked && fixture.stagedFailure == "selectedAfterApproval" {
            let fresh = fixture.freshBinding.endpoints
            return AudioDefaults(
                input: fresh["bInput"]!.deviceID, output: fresh["bOutput"]!.deviceID,
                systemOutput: fresh["aOutput"]!.deviceID)
        }
        return nil
    }

    private func returnDefaults(baseline: AudioDefaults, fallback: AudioDefaults, complete: Double) -> AudioDefaults {
        let elapsed = fixture.clock - complete
        if elapsed < 0.2 { return fallback }
        if fixture.stagedFailure == "staleDefaults" { return baseline }
        if fixture.stagedFailure == "crossedDefaults" {
            let fresh = fixture.freshBinding.endpoints
            return AudioDefaults(
                input: fresh["aOutput"]!.deviceID, output: fresh["aInput"]!.deviceID,
                systemOutput: fresh["aOutput"]!.deviceID)
        }
        let fresh = fixture.freshBinding.endpoints
        let alternating = fixture.stagedFailure == "alternatingDefaults"
        let wobbling = fixture.stagedFailure == "shortWobble"
        let selectedB = alternating && Int(elapsed * 10).isMultiple(of: 2)
        if selectedB || (wobbling && elapsed >= 2.0 && elapsed < 2.1) {
            fixture.lastRejectedReturn = fixture.clock
            return AudioDefaults(
                input: fresh["bInput"]!.deviceID, output: fresh["bOutput"]!.deviceID,
                systemOutput: fresh["aOutput"]!.deviceID)
        }
        if !alternating && !wobbling && elapsed >= 2.0 && elapsed < 2.2 {
            fixture.lastRejectedReturn = fixture.clock
            return fallback
        }
        return AudioDefaults(
            input: fresh["aInput"]!.deviceID, output: fresh["aOutput"]!.deviceID,
            systemOutput: fresh["aOutput"]!.deviceID)
    }

    private func inventory() throws -> [Endpoint] {
        guard fixture.actionAt != nil else { return endpoints(fixture.binding, roles: roles) }
        return try fixture.waiting ? stagedReturn() : stagedLoss()
    }

    private func stagedLoss() throws -> [Endpoint] {
        lossReads += 1
        if fixture.stagedFailure == "lossB" && lossReads == 2 {
            return endpoints(fixture.binding, roles: ["aOutput", "bOutput"])
        }
        if lossReads <= fixture.staleLossReadCount {
            fixture.lossReadTimes.append(fixture.clock)
            throw failure(role: "aInput", nontransient: fixture.stagedFailure == "lossError")
        }
        if lossPartialAt == nil { lossPartialAt = fixture.clock }
        if fixture.stagedFailure == "noLoss" { return endpoints(fixture.binding, roles: roles) }
        if lossReads == fixture.staleLossReadCount + 1 || fixture.stagedFailure == "partialLoss" {
            return endpoints(fixture.binding, roles: ["bInput", "aOutput", "bOutput"])
        }
        return endpoints(fixture.binding, roles: ["bInput", "bOutput"])
    }

    private func stagedReturn() throws -> [Endpoint] {
        returnReads += 1
        if fixture.stagedFailure == "returnB" && returnReads == 2 {
            return endpoints(fixture.freshBinding, roles: ["aInput", "aOutput", "bOutput"])
        }
        if returnReads == 1 { return endpoints(fixture.freshBinding, roles: ["bInput", "aOutput", "bOutput"]) }
        if returnReads == 2 {
            throw failure(role: "aOutput", nontransient: fixture.stagedFailure == "returnError")
        }
        if returnReads == 3 { return endpoints(fixture.freshBinding, roles: ["bInput", "bOutput"]) }
        if returnReads == 4 { return endpoints(fixture.freshBinding, roles: ["aInput", "bInput", "bOutput"]) }
        if returnCompleteAt == nil { returnCompleteAt = fixture.clock }
        return endpoints(fixture.freshBinding, roles: roles.reversed())
    }

    private func endpoints(_ binding: RecoveryBinding, roles: some Sequence<String>) -> [Endpoint] {
        roles.map { binding.endpoints[$0]! }
    }

    private func failure(role: String, nontransient: Bool) -> RecoveryReadFailure {
        var failure = RecoveryReadFailure(
            status: nontransient ? -1 : kAudioHardwareBadObjectError,
            selector: role == "aInput" ? kAudioDevicePropertyTransportType : kAudioDevicePropertyDeviceUID)
        failure.deviceID = fixture.binding.endpoints[role]!.deviceID
        failure.role = role
        return failure
    }
}
