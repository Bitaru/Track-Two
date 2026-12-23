import ConversationCore
import Foundation
import Testing

@testable import LabControl

final class StartupAlertFallbackSessionFixture {
    let base = RecoveryRehearsalFixture(scenario: .sleepWake)
    let identityChanges: Bool
    let wakeOnly: Bool
    var bStartedAt: Double?
    var movedAt: Double?
    var committedAt: Double?
    var events: [String] = []
    var fallbackReads = 0
    var waitingAt: Double?
    var returnStages: Set<String> = []
    var gapOnReturn = false
    var cancelAtAcceptance = false
    var driftAfterReady = false
    var restartB = false
    var driftAtRestart = false
    var restarting = false
    var startsWithLiveOwner = false
    weak var activeOwner: RecoveryAdapter?
    var bAloneAtMove = false
    var injectCleanupViolation = false
    var cleanupViolationPending = false
    var cleanupViolationObserved = false
    var recovery: RecoveryRoutes!
    var selectedB = false
    var wakeIDs: [UInt32]?

    private var endpoints: [String: Endpoint] {
        guard base.waiting, let ids = wakeIDs else {
            return base.waiting ? base.freshBinding.endpoints : base.binding.endpoints
        }
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        return Dictionary(uniqueKeysWithValues: roles.enumerated().map { index, role in
            let endpoint = base.binding.endpoints[role]!
            return (role, Endpoint(uid: endpoint.uid, deviceID: ids[index], name: endpoint.name,
                                   transport: endpoint.transport, inputChannels: endpoint.inputChannels,
                                   outputChannels: endpoint.outputChannels))
        })
    }

    init(identityChanges: Bool = false, wakeOnly: Bool = false) {
        self.identityChanges = identityChanges
        self.wakeOnly = wakeOnly
    }

    func defaults() -> AudioDefaults {
        let endpoints = self.endpoints
        let elapsed = bStartedAt.map { base.clock - $0 } ?? -1
        let moved = base.waiting || (!wakeOnly && elapsed >= 0.455)
        if moved && movedAt == nil {
            movedAt = base.clock
            if let owner = activeOwner {
                let running = owner.inputs.filter { $0.running }.map(\.uid)
                bAloneAtMove = running == [base.binding.endpoints["bInput"]!.uid]
                    && owner.sinks.allSatisfy { !$0.running }
            }
        }
        if cleanupViolationPending {
            cleanupViolationPending = false
            cleanupViolationObserved = true
            return .init(input: endpoints["aInput"]!.deviceID, output: endpoints["aOutput"]!.deviceID,
                         systemOutput: endpoints["bOutput"]!.deviceID)
        }
        let selected = selectedB ? "b" : "a"
        let opposite = selectedB ? "a" : "b"
        return .init(input: endpoints["\(selected)Input"]!.deviceID,
                     output: endpoints["\(selected)Output"]!.deviceID,
                     systemOutput: moved ? 90 : endpoints["\(opposite)Output"]!.deviceID)
    }

    private func inventory() -> [Endpoint] {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let endpoints = self.endpoints
        guard wakeOnly && base.waiting else { return roles.map { endpoints[$0]! } }
        if waitingAt == nil { waitingAt = base.clock }
        let elapsed = base.clock - waitingAt!
        if elapsed < 0.2 {
            returnStages.insert("missing")
            return [endpoints["bInput"]!, endpoints["bOutput"]!]
        }
        if elapsed < 0.4 {
            returnStages.insert("partial")
            return [endpoints["aInput"]!, endpoints["bInput"]!, endpoints["bOutput"]!]
        }
        returnStages.insert("full")
        return roles.map { endpoints[$0]! }
    }

    func run() throws -> RecoveryMeasurement {
        base.stagedWake = true
        recovery = try RecoveryRoutes(endpoints: base.binding.endpoints, inventory: {
            self.inventory()
        }, defaults: { self.defaults() }, builtInUID: { id, input in
            guard id == 90 && !input else { return nil }
            self.fallbackReads += 1
            if (self.driftAfterReady && self.base.rechecked) || (self.driftAtRestart && self.restarting) {
                return "replacement-built-in"
            }
            if self.identityChanges, let moved = self.movedAt, self.base.clock - moved >= 0.2 {
                return "replacement-built-in"
            }
            return "original-built-in"
        }, observe: { [weak self] endpoint, input in
            if let owner = self?.activeOwner {
                return try owner.observation(endpoint, input: input)
            }
            return .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                         rate: 48_000, channels: input ? 1 : 2, busy: false)
        })
        recovery.verifyAlert = { id, uid in
            guard id == 90 && uid == "original-built-in" else {
                throw RecoveryRouteFault.alertIdentity
            }
        }
        base.inventoryRoutes = recovery
        defer {
            base.inventoryRoutes = nil
            recovery = nil
        }
        let dependencies = RecoveryTrial.Dependencies(
            now: { self.base.clock }, pause: { self.base.advance($0) }, sample: { purpose in
                if self.gapOnReturn && purpose == .woken { self.base.clock += 0.3 }
                return try self.base.sample(purpose)
            },
            panel: { SessionFallbackPanel(self.base, verification: $0) }, power: { self.base.power },
            transport: transport, synthetic: true,
            defaultRoles: { self.recovery.observedDefaults },
            verifiedBinding: { self.recovery.verifiedBinding($0) },
            pinWake: { self.recovery.pinWake($0) })
        return try RecoveryTrial.run(scenario: .sleepWake, event: recordEvent,
                                     cancelled: { self.base.cancelled }, dependencies: dependencies)
    }

    private func recordEvent(_ kind: String, _ detail: String) {
        let value = "\(kind):\(detail)"
        events.append(value)
        if value == "recoveryStage:willSleep" { base.witnessedSleepAt = base.clock }
        if value == "recoveryStage:didWake" { base.witnessedWakeAt = base.clock }
        if value == "startupDefaults:builtInFallback" { committedAt = base.clock }
        if cancelAtAcceptance && value == "recoveryDefaults:acceptedAlertFallback" { base.cancelled = true }
        if value == "recoveryRestartB:rechecking" { restarting = true }
        let cleanupGeneration = wakeOnly ? 2 : 1
        if injectCleanupViolation && base.generations == cleanupGeneration && value == "recoveryStop:succeeded" {
            cleanupViolationPending = true
        }
    }

    private func transport(_ binding: RecoveryBinding, _ event: RecoveryTrial.Event,
                           _ cancelled: () -> Bool, _ body: RecoveryTrial.Body) throws -> OutputPreflight {
        startsWithLiveOwner = startsWithLiveOwner || base.references.contains { $0.value != nil }
        base.generations += 1
        base.launchedIDs.append(binding.deviceIDs)
        let owner = RecoveryAdapter(endpoints: binding.endpoints, rate: 48_000)
        activeOwner = owner
        let generation = base.generations
        if generation == 1 || (wakeOnly && restartB) {
            owner.onInputStart = { [weak self] uid in
                if uid == binding.endpoints["bInput"]?.uid { self?.bStartedAt = self?.base.clock }
            }
        }
        if restartB && generation == 2 {
            bStartedAt = nil
            owner.base.silentInput = { uid in
                uid == binding.endpoints["bInput"]?.uid ? .silence : .signal
            }
        }
        let original = try owner.transport()
        let probe = StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in
            if self.restartB && generation == 3 { return .voice }
            guard let start = self.bStartedAt, self.base.clock - start >= 0.1 else { return .virtual }
            return .voice
        })
        let routes: SilentRoutes
        if generation == 1 {
            routes = try recovery.initialTransportRoutes(endpoints: binding.endpoints, probe: probe,
                                                         allowAlertFallback: !wakeOnly)
        } else {
            routes = try recovery.returningTransportRoutes(for: binding, wake: true, restarting: generation > 2,
                probe: probe, observe: { endpoint, input in
                    try owner.observation(endpoint, input: input)
                })
        }
        let transport = OutputTransport(endpoints: original.endpoints, isolation: original.isolation,
            routes: routes, makeSink: original.makeSink, now: original.now,
            sleep: { seconds in self.base.advance(seconds); owner.sleep(seconds) },
            synthetic: true, inputAdapter: owner)
        defer { base.recordRehearsalOwner(owner) }
        let result = try transport.runRecovery(event: event, cancelled: cancelled, body: body)
        if base.power != .awake { base.waiting = true }
        return result
    }
}

private final class SessionFallbackPanel: RecoveryPrompts {
    let base: RecoveryRehearsalFixture
    let verification: Bool
    init(_ base: RecoveryRehearsalFixture, verification: Bool) {
        self.base = base
        self.verification = verification
    }
    func ready() -> Bool {
        if verification {
            base.rechecked = true
            base.verificationAt = base.clock
            return base.approveSecond
        }
        return base.approveFirst
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { base.markActionStart() }
    func waiting() throws { base.waiting = true }
}
