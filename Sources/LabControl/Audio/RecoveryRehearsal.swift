import ConversationCore
import CoreAudio
import Foundation

public struct RecoveryRehearsal: Encodable, Sendable {
    public let matchedExpectation: Bool
    let synthetic = true
    let scenario: String
    let measurement: RecoveryMeasurement
    let events: [String]
    let voiceAttachments: Int
    let audibleSamples: Int
    let busyBObservations: Int
    var lateCompletionSeconds: Double?

    public static func runShutdownStall() throws -> Self {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake, stallInputA: true)
        let gate = RecoveryStallGate()
        fixture.shutdownStall = gate
        defer { gate.proceed.signal() }
        let measurement = try fixture.run()
        let completion = try fixture.finishStall()
        return Self(
            matchedExpectation: fixture.shutdownStallMatched(measurement, completion: completion),
            scenario: "recovery-shutdown-stall", measurement: measurement,
            events: fixture.events.filter { $0.hasPrefix("recovery") },
            voiceAttachments: fixture.voiceAttachments, audibleSamples: fixture.audibleSamples,
            busyBObservations: fixture.busyBObservations, lateCompletionSeconds: completion)
    }

    public static func runSleepWakeSplitAlerts() throws -> Self {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.stagedWake = true
        fixture.splitWake = true
        let measurement = try fixture.run()
        return Self(
            matchedExpectation: fixture.splitMatched(measurement),
            scenario: "recovery-sleep-wake-split-alerts", measurement: measurement,
            events: fixture.events.filter { $0.hasPrefix("recovery") },
            voiceAttachments: fixture.voiceAttachments, audibleSamples: fixture.audibleSamples,
            busyBObservations: fixture.busyBObservations)
    }

    public static func runSleepWakeDefaultSwitch() throws -> Self {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.stagedWake = true
        fixture.wakeDefaultSwitch = true
        return try report(fixture, scenario: "recovery-sleep-wake-default-switch", requireWake: true)
    }

    public static func runStartupAlignment() throws -> Self {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.stagedWake = true
        fixture.startupAlignment = true
        return try report(fixture, scenario: "recovery-startup-alignment", requireWake: true)
    }

    public static func run(scenario: RecoveryScenario) throws -> Self {
        let fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.stagedReconnect = scenario == .reconnect
        fixture.stagedWake = scenario == .sleepWake
        return try report(fixture, scenario: scenario.command, requireWake: false)
    }

    private static func report(
        _ fixture: RecoveryRehearsalFixture, scenario: String, requireWake: Bool
    ) throws -> Self {
        let measurement = try fixture.run()
        return Self(
            matchedExpectation: measurement.finding == .restored && fixture.matched
                && (!fixture.startupAlignment || fixture.startupEventsMatched)
                && (!requireWake || (measurement.willSleep && measurement.didWake && measurement.verifiedReady)),
            scenario: scenario, measurement: measurement,
            events: fixture.events.filter {
                $0.hasPrefix("recovery") || (fixture.startupAlignment
                    && ($0.hasPrefix("routeProfileB:") || $0.hasPrefix("startupDefaults:")
                        || $0.hasPrefix("voiceStage:")))
            },
            voiceAttachments: fixture.voiceAttachments, audibleSamples: fixture.audibleSamples,
            busyBObservations: fixture.busyBObservations)
    }
}

final class RecoveryRehearsalFixture {
    let scenario: RecoveryScenario
    let binding: RecoveryBinding
    var clock = 0.0
    var actionAt: Double?
    var waiting = false
    var power: RecoveryPowerState = .awake
    var generations = 0
    var checks: [Bool] = []
    var voiceAttachments = 0
    var audibleSamples = 0
    var busyBObservations = 0
    var busyBRoles: Set<String> = []
    var busyBAbsentRoles: Set<String> = []
    var interruptionAt: Double?
    var fault = ""
    var approveFirst = true
    var approveSecond = true
    var cancelled = false
    var events: [String] = []
    var rechecked = false
    var sameIDs = false
    var stagedReconnect = false
    var stagedWake = false
    var wakeDefaultSwitch = false
    var splitWake = false
    var alertAlignment = false
    var alertBStartedAt: Double?
    var alertMovedAt: Double?
    var alertCommittedAt: Double?
    var alertFinalCheck = false
    var splitReads = 0
    var splitUIDReads = 0
    var splitCleanup = false
    var startupAlignment = false
    var startupAt: Double?
    weak var activeAdapter: RecoveryAdapter?
    var switchedBeforeFull = false
    var pinnedDefaultReads = 0
    var startStopCounts: [[Int]] = []
    var wakeMissingB = false
    var wakePartialB = false
    var wakeStages: [String] = []
    var wakeReturnAt: Double?
    var firstFullWakeAt: Double?
    var wakeSwitchAt: Double?
    var wakeWarmupDriftAt: Double?
    var witnessedSleepAt: Double?
    var witnessedWakeAt: Double?
    var readyEventAt: Double?
    var stagedFailure = ""
    var inventoryRoutes: RecoveryRoutes?
    var gapInjected = false
    var lossReadTimes: [Double] = []
    var staleLossReadCount = 7
    var samplePurpose: RecoverySamplePurpose = .strict
    var lossDefaultReads = 0
    var lastRejectedReturn: Double?
    var verificationAt: Double?
    var launchedIDs: [[UInt32]] = []
    var references: [RecoveryRehearsalReference] = []
    var shutdownStall: RecoveryStallGate?
    var stallOwner: RecoveryAdapter?
    var sleepReceipt: Double?
    var stallWakeReceipt: Double?
    var stallWakeObservedAt: Double?
    var stallCutoffElapsed: Double?

    init(scenario: RecoveryScenario, stallInputA: Bool = false) {
        self.scenario = scenario
        let inputs = stallInputA
            ? [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID]
            : [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]
        let uids = inputs + ["recovery-output-A", "recovery-output-B"]
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let endpoints = Dictionary(
            uniqueKeysWithValues: roles.indices.map { index in
                (
                    roles[index],
                    Endpoint(
                        uid: uids[index], deviceID: UInt32(10 + index), name: roles[index],
                        transport: kAudioDeviceTransportTypeBluetooth,
                        inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
                )
            })
        let input = SilentRoutes.Format(rate: 44_100, channels: 1)
        let output = SilentRoutes.Format(rate: 44_100, channels: 2)
        binding = RecoveryBinding(
            endpoints: endpoints, formats: .init(aInput: input, bInput: input, aOutput: output, bOutput: output))
    }

    var freshBinding: RecoveryBinding {
        guard !sameIDs else { return binding }
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let endpoints = binding.endpoints.mapValues { endpoint in
            let index = roles.firstIndex { binding.endpoints[$0]?.uid == endpoint.uid }!
            let id = stagedReconnect ? UInt32(23 - index) : endpoint.deviceID + 10
            return Endpoint(
                uid: endpoint.uid, deviceID: id, name: endpoint.name,
                transport: endpoint.transport, inputChannels: endpoint.inputChannels,
                outputChannels: endpoint.outputChannels)
        }
        return RecoveryBinding(endpoints: endpoints, formats: binding.formats)
    }

    var matched: Bool {
        generations == 2 && checks.count == 2 && checks.allSatisfy { $0 }
            && launchedIDs == [binding.deviceIDs, freshBinding.deviceIDs]
            && references.count == 10 && references.allSatisfy { $0.value == nil }
            && (!stagedWake || (wakeStages == ["missing", "partial", "full"] && wakeEventsMatched))
            && (!wakeDefaultSwitch
                || (wakeSwitchAt != nil && pinnedDefaultReads > 0 && switchedWakeEventsMatched))
            && (!stagedReconnect
                || (busyBRoles == ["bInput", "bOutput"]
                    && busyBAbsentRoles == ["bInput", "bOutput"] && lossReadTimes.count == staleLossReadCount
                    && lossDefaultReads == 0 && stagedEventsMatched))
    }

    private var stagedEventsMatched: Bool {
        let expected = [
            "recoveryRead:phase=monitor role=aInput",
            "recoveryStop:succeeded", "recoveryIdle:unavailable",
            "recoveryStage:confirmingLoss", "recoveryRead:phase=loss role=aInput",
            "recoveryPresence:partial", "recoveryPresence:missingA", "recoveryStage:lostA",
            "recoveryStage:waitingForIdle",
            "recoveryRead:phase=return role=aOutput", "recoveryPresence:idle",
            "recoveryDefaults:accepted",
            "recoveryDefaults:changed", "recoveryDefaults:accepted",
            "recoveryStage:verificationReady", "recoveryStage:verificationWarmup",
            "recoveryStop:succeeded", "recoveryIdle:confirmed", "recoveryStage:restored"
        ]
        var next = 0
        for event in events where next < expected.count {
            if event.hasPrefix(expected[next]) { next += 1 }
        }
        return next == expected.count
    }

    func run() throws -> RecoveryMeasurement {
        if stagedReconnect {
            let inventory = RecoveryInventoryRehearsal(fixture: self)
            inventoryRoutes = try inventory.routes()
        } else if stagedWake {
            inventoryRoutes = try wakeRoutes()
        }
        configureAlertRead()
        defer { inventoryRoutes = nil }
        let dependencies = RecoveryTrial.Dependencies(
            now: { self.clock }, pause: { self.advance($0) }, sample: self.sample,
            panel: { RecoveryRehearsalPanel(fixture: self, verification: $0) },
            power: { self.power }, transport: transport, synthetic: true,
            powerSnapshot: shutdownStall == nil ? nil : { self.stallPowerSnapshot() },
            defaultRoles: splitWake ? { self.inventoryRoutes?.observedDefaults } : nil,
            verifiedBinding: { self.inventoryRoutes?.verifiedBinding($0) ?? $0 },
            pinWake: { self.inventoryRoutes?.pinWake($0) })
        return try RecoveryTrial.run(
            scenario: scenario,
            event: { kind, detail in
                if kind == "recoveryRead" && detail.hasPrefix("phase=monitor ") && self.interruptionAt == nil {
                    self.interruptionAt = self.clock
                }
                if kind == "recoveryStage" {
                    if detail == "willSleep" { self.witnessedSleepAt = self.clock }
                    if detail == "didWake" { self.witnessedWakeAt = self.clock }
                    if detail == "verificationReady" { self.readyEventAt = self.clock }
                }
                self.events.append("\(kind):\(detail)")
                if kind == "startupDefaults" && detail == "builtInAligned" {
                    self.alertCommittedAt = self.clock
                }
                if self.generations == 2 && kind == "recoveryIdle" && detail == "confirmed" {
                    self.alertFinalCheck = true
                }
                self.cancelStartupIfNeeded(kind: kind, detail: detail)
            }, cancelled: { self.cancelled }, dependencies: dependencies)
    }

    func advance(_ seconds: Double) {
        clock += fault == "clockError" ? -seconds : seconds
        if scenario == .sleepWake && generations == 1 && fault == "earlySleep" { power = .sleeping }
        if scenario == .sleepWake && generations == 2 && fault == "sleepDuringRecheck" { power = .invalid }
        guard let actionAt, clock - actionAt >= 1 else { return }
        if scenario == .sleepWake && power == .awake && fault != "noAction" {
            power = fault == "earlyWake" ? .invalid : (fault == "raceWake" ? .woke : .sleeping)
            if shutdownStall != nil && power == .sleeping { sleepReceipt = clock }
        }
        if scenario == .sleepWake && power == .sleeping && waiting && fault != "noWake" {
            if fault != "lateWakeNoReturn" || clock - (witnessedSleepAt ?? clock) >= 44 {
                power = .woke
            }
        }
    }

    func markActionStart() {
        if actionAt == nil { actionAt = clock }
    }

    func sample(_ purpose: RecoverySamplePurpose = .strict) throws -> RecoveryPresence {
        samplePurpose = purpose
        defer { samplePurpose = .strict }
        if let inventoryRoutes { return try inventoryRoutes.sample(purpose) }
        if rechecked && fault == "defaultChange" { throw SilentRoutes.Blocked.defaultsChanged }
        if waiting && fault == "noReturn" { return .missingA }
        if waiting && fault == "returnWrongLoss" { return .missingOther }
        if waiting && fault == "sampleGap", !gapInjected, let actionAt, clock - actionAt >= 3.9 {
            gapInjected = true
            clock += 1
        }
        if fault == "unwitnessedLoss" || fault == "earlyReturn" { return .idle(binding) }
        let current = waiting ? freshBinding : binding
        if rechecked && fault == "staleBinding" {
            let changed = SilentRoutes.Format(rate: 32_000, channels: 1)
            let formats = current.formats
            return .idle(
                RecoveryBinding(
                    endpoints: current.endpoints,
                    formats: .init(
                        aInput: changed, bInput: formats.bInput,
                        aOutput: formats.aOutput, bOutput: formats.bOutput)))
        }
        if scenario == .reconnect, let actionAt, clock - actionAt >= 1, !waiting, fault != "noAction" {
            return fault == "wrongLoss" ? .missingOther : .missingA
        }
        return .idle(current)
    }

}

final class RecoveryFailingStop: SilentSink {
    let sink: any SilentSink
    init(_ sink: any SilentSink) { self.sink = sink }
    func start() throws { try sink.start() }
    func snapshot() throws -> SilentTotals { try sink.snapshot() }
    func stop() throws {
        try sink.stop()
        throw RunContractError.incompleteResult
    }
}

final class RecoveryRehearsalReference {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
}

private final class RecoveryRehearsalPanel: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    let verification: Bool
    init(fixture: RecoveryRehearsalFixture, verification: Bool) {
        self.fixture = fixture
        self.verification = verification
    }
    func ready() -> Bool {
        if !verification && fixture.fault == "readyAtDeadline" {
            fixture.clock += 15
            return true
        }
        if verification && fixture.fault == "cancelRecheck" {
            fixture.cancelled = true
            return false
        }
        if verification && fixture.approveSecond {
            fixture.rechecked = true
            fixture.verificationAt = fixture.clock
        }
        return verification ? fixture.approveSecond : fixture.approveFirst
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { fixture.markActionStart() }
    func waiting() throws { fixture.waiting = true }
}
