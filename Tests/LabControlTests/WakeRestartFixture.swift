import ConversationCore
import Testing

@testable import LabControl

final class WakeRestartFixture {
    enum Fault {
        case none, replacementSilent, noProgress, stop, busy, identity, format, defaults, read
        case gap, deadline, cancel, power, voiceOnly, virtualOnly, unknown, staleVoice, healthy
        case replacementVirtual, replacementUnknown, replacementMedia, replacementRollback
        case replacementPreparedVirtual, replacementPreparedUnknown
        case replacementStartedVirtual, replacementStartedUnknown
        case replacementIdleFormat, replacementPreparedFormat
        case replacementFinalCancel, replacementFinalDelay
        case transientIdentity, transientDefaults, idleFailure, formatFailure, counterReset, pendingAlertDrift
    }

    let base = RecoveryRehearsalFixture(scenario: .sleepWake)
    let fault: Fault
    var events: [String] = []
    var owners: [RecoveryRehearsalReference] = []
    var counts: [[Int]] = []
    var startsWithLiveOwner = false
    var rechecking = false
    var recheckSamples = 0
    var bStartedAt: Double?
    var bSignalAtOutput = false
    var voiceAttachments = 0
    var audibleSamples = 0
    var secondVoiceAt: Double?
    var secondSilentWindowAt: Double?
    var replacementProfiles: [RouteSnapshot.Profile] = []
    var preparedBReads = 0
    var releasedBReads = 0

    init(_ fault: Fault = .none) {
        self.fault = fault
        base.stagedWake = true
        base.splitWake = true
        base.alertAlignment = true
    }

    func run() throws -> RecoveryMeasurement {
        base.inventoryRoutes = try base.wakeRoutes()
        base.configureAlertRead()
        defer { base.inventoryRoutes = nil }
        let deps = RecoveryTrial.Dependencies(
            now: { self.base.clock }, pause: { self.base.advance($0) }, sample: sample,
            panel: { RestartPanel(self.base, verification: $0) }, power: { self.base.power },
            transport: transport, synthetic: true,
            defaultRoles: { self.base.inventoryRoutes?.observedDefaults },
            verifiedBinding: { self.base.inventoryRoutes?.verifiedBinding($0) ?? $0 },
            pinWake: { self.base.inventoryRoutes?.pinWake($0) })
        return try RecoveryTrial.run(scenario: .sleepWake, event: event,
                                     cancelled: { self.base.cancelled }, dependencies: deps)
    }

    private func event(_ kind: String, _ detail: String) throws {
        let value = "\(kind):\(detail)"
        events.append(value)
        base.events.append(value)
        if kind == "recoveryStage" {
            if detail == "willSleep" { base.witnessedSleepAt = base.clock }
            if detail == "didWake" { base.witnessedWakeAt = base.clock }
            if detail == "verificationReady" { base.readyEventAt = base.clock }
        }
        if kind == "startupDefaults" && detail == "builtInAligned" { base.alertCommittedAt = base.clock }
        if value == "recoveryRestartB:rechecking" {
            rechecking = true
            if fault == .cancel { base.cancelled = true }
            if fault == .power { base.power = .invalid }
        }
    }

    private func sample(_ purpose: RecoverySamplePurpose) throws -> RecoveryPresence {
        guard rechecking else { return try base.sample(purpose) }
        recheckSamples += 1
        if fault == .gap && recheckSamples == 4 { base.clock += 0.3 }
        if fault == .deadline { base.clock += 0.3 }
        if fault == .read { throw RecoveryReadFailure(status: -7, selector: 42) }
        if fault == .busy { return .busy }
        let result = try base.sample(purpose)
        guard case .idle(let binding) = result else { return result }
        if fault == .identity || (fault == .transientIdentity && recheckSamples == 4) {
            return .idle(base.binding)
        }
        if fault == .format {
            let formats = binding.formats
            return .idle(RecoveryBinding(endpoints: binding.endpoints,
                formats: .init(aInput: .init(rate: 32_000, channels: 1), bInput: formats.bInput,
                               aOutput: formats.aOutput, bOutput: formats.bOutput), defaults: binding.defaults))
        }
        if fault == .defaults || (fault == .transientDefaults && recheckSamples == 4) {
            return .idle(base.freshBinding)
        }
        return result
    }

}

extension WakeRestartFixture {
    private func transport(_ binding: RecoveryBinding, _ event: RecoveryTrial.Event,
                           _ cancelled: () -> Bool, _ body: RecoveryTrial.Body) throws -> OutputPreflight {
        let owner = try makeOwner(binding)
        let generation = base.generations
        if generation == 3 { bStartedAt = nil }
        defer { record(owner) }
        let transport = try makeTransport(owner, binding: binding, generation: generation)
        let result = try transport.runRecovery(event: { name, detail in
            if generation == 2 && name == "routeProfileB" && detail == "voice" {
                self.secondVoiceAt = self.base.clock
            }
            if generation == 2 && name == "recoveryBWindow" {
                self.secondSilentWindowAt = self.base.clock
                if self.fault == .pendingAlertDrift {
                    try event("startupDefaults", "changing")
                }
            }
            self.observeOutput(name, detail, owner: owner, binding: binding, generation: generation)
            try event(name, detail)
        }, cancelled: cancelled, body: body)
        if base.power != .awake { base.waiting = true }
        return generation == 2 ? injectFailure(result) : result
    }

    private func injectFailure(_ result: OutputPreflight) -> OutputPreflight {
        var injected = result
        switch fault {
        case .stop:
            injected.localStopSucceeded = false
        case .idleFailure:
            injected = OutputPreflight(synthetic: result.synthetic, starts: result.starts, issue: result.issue,
                recovered: false, inputStages: result.inputStages, localStopSucceeded: result.localStopSucceeded,
                inputFailure: result.inputFailure)
        case .formatFailure:
            injected = OutputPreflight(synthetic: result.synthetic, starts: result.starts, issue: .format,
                recovered: result.recovered, inputStages: result.inputStages,
                localStopSucceeded: result.localStopSucceeded, inputFailure: result.inputFailure)
            injected.inputFailure?.reason = .formatChanged
            injected.inputFailure?.formatIssue = .changed
        case .counterReset:
            injected.inputFailure?.reason = .invalidCounters
        default:
            break
        }
        return injected
    }

    private func makeOwner(_ binding: RecoveryBinding) throws -> RecoveryAdapter {
        startsWithLiveOwner = startsWithLiveOwner || owners.contains { $0.value != nil }
        base.generations += 1
        base.launchedIDs.append(binding.deviceIDs)
        let owner = RecoveryAdapter(endpoints: binding.endpoints, rate: 48_000)
        try base.configureWakeOwner(owner, binding: binding)
        if base.generations == 2 { base.activeAdapter = owner }
        if base.generations > 1 {
            let generation = base.generations
            owner.onInputStart = { uid in
                if uid == binding.endpoints["bInput"]?.uid {
                    self.bStartedAt = self.base.clock
                    if generation == 2 { self.base.alertBStartedAt = self.base.clock }
                    if generation == 3 && self.fault == .replacementRollback {
                        self.base.fault = "alertPostCommit"
                    }
                }
            }
        }
        if (base.generations == 2 && fault != .healthy)
            || (base.generations == 3 && fault == .replacementSilent) {
            owner.base.silentInput = { uid in
                guard uid == binding.endpoints["bInput"]?.uid else { return .signal }
                return self.fault == .noProgress ? .missing : .silence
            }
        }
        return owner
    }

    private func replacementProfile(prepared: Bool) -> RouteSnapshot.Profile {
        switch fault {
        case .replacementVirtual: return .virtual
        case .replacementUnknown: return .unknown
        case .replacementPreparedVirtual where prepared: return .virtual
        case .replacementPreparedUnknown where prepared: return .unknown
        case .replacementStartedVirtual where bStartedAt != nil: return .virtual
        case .replacementStartedUnknown where bStartedAt != nil: return .unknown
        case .replacementMedia:
            guard let started = bStartedAt, base.clock - started >= 0.1 else { return .media }
            return .voice
        default: return .voice
        }
    }

    private func profile(generation: Int, prepared: Bool) -> RouteSnapshot.Profile {
        if generation == 3 {
            let value = replacementProfile(prepared: prepared)
            replacementProfiles.append(value)
            return value
        }
        switch fault {
        case .voiceOnly: return .voice
        case .virtualOnly: return .virtual
        case .unknown: return .unknown
        default:
            let delay = fault == .staleVoice ? 2.7 : 0.1
            guard let started = bStartedAt, base.clock - started >= delay else { return .virtual }
            return .voice
        }
    }

    private func makeTransport(
        _ owner: RecoveryAdapter, binding: RecoveryBinding, generation: Int
    ) throws -> OutputTransport {
        let original = try owner.transport()
        var routes = original.routes
        if generation > 1, let inventory = base.inventoryRoutes {
            let probe = StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in
                self.profile(generation: generation, prepared: !owner.inputs.isEmpty)
            })
            routes = try inventory.returningTransportRoutes(for: binding, wake: true,
                restarting: generation > 2, probe: probe, observe: { endpoint, input in
                    let observed = try owner.observation(endpoint, input: input)
                    guard generation == 3, self.bStartedAt == nil else { return observed }
                    self.interruptFinalRead(owner, endpoint: endpoint, binding: binding)
                    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
                    let formats = [binding.formats.aInput, binding.formats.bInput,
                                   binding.formats.aOutput, binding.formats.bOutput]
                    guard let index = roles.firstIndex(where: { binding.endpoints[$0]?.uid == endpoint.uid }) else {
                        return observed
                    }
                    let drift = self.fault == .replacementIdleFormat
                        || (self.fault == .replacementPreparedFormat && !owner.inputs.isEmpty)
                    let format = formats[index]
                    return SilentRoutes.Observation(uid: observed.uid, alive: observed.alive,
                        transport: observed.transport, rate: drift && index == 0 ? 32_000 : format.rate,
                        channels: format.channels, busy: observed.busy)
                })
        }
        return OutputTransport(endpoints: original.endpoints, isolation: original.isolation, routes: routes,
            makeSink: original.makeSink, now: original.now, sleep: { seconds in
                self.base.advance(seconds)
                owner.sleep(seconds)
            }, synthetic: true, inputAdapter: owner)
    }

    private func interruptFinalRead(_ owner: RecoveryAdapter, endpoint: Endpoint, binding: RecoveryBinding) {
        guard !owner.inputs.isEmpty, owner.inputStarts == 0,
            endpoint.uid == binding.endpoints["bInput"]?.uid else { return }
        if owner.inputStops > 0 {
            releasedBReads += 1
            return
        }
        preparedBReads += 1
        guard preparedBReads == 2 else { return }
        if fault == .replacementFinalCancel { base.cancelled = true }
        if fault == .replacementFinalDelay {
            base.clock += 2.1
            owner.sleep(2.1)
        }
    }

    private func record(_ owner: RecoveryAdapter) {
        owners.append(RecoveryRehearsalReference(owner))
        owners.append(contentsOf: owner.inputs.map { RecoveryRehearsalReference($0) })
        owners.append(contentsOf: owner.sinks.map { RecoveryRehearsalReference($0) })
        counts.append([owner.inputStarts, owner.inputStops, owner.sinkStarts, owner.sinkStops])
        voiceAttachments += owner.voiceAttachments
        audibleSamples += owner.audibleA + owner.audibleB
    }

    private func observeOutput(
        _ name: String, _ detail: String, owner: RecoveryAdapter, binding: RecoveryBinding, generation: Int
    ) {
        guard generation == 3 && name == "voiceStage" && detail == "outputB" else { return }
        let report = owner.inputs.first { $0.uid == binding.endpoints["bInput"]?.uid }
            .map { $0.report(uid: $0.uid, elapsed: owner.now()) }
        bSignalAtOutput = (report?.nonzeroSamples ?? 0) > 0
    }
}

private final class RestartPanel: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    let verification: Bool
    init(_ fixture: RecoveryRehearsalFixture, verification: Bool) {
        self.fixture = fixture
        self.verification = verification
    }
    func ready() -> Bool {
        if verification { fixture.rechecked = true; fixture.verificationAt = fixture.clock }
        return true
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { fixture.markActionStart() }
    func waiting() throws { fixture.waiting = true }
}
