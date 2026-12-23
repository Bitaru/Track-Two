import ConversationCore
import Dispatch
import Foundation

extension RecoveryRehearsalFixture {
    func transport(
        _ binding: RecoveryBinding, _ event: RecoveryTrial.Event, _ cancelled: () -> Bool,
        _ body: RecoveryTrial.Body
    ) throws -> OutputPreflight {
        generations += 1
        launchedIDs.append(binding.deviceIDs)
        let owner = RecoveryAdapter(endpoints: binding.endpoints, rate: 48_000)
        try configureWakeOwner(owner, binding: binding)
        if generations == 2 && fault == "secondFailure" { owner.fault = "format" }
        if startupAlignment && generations == 1 {
            activeAdapter = owner
            owner.onInputStart = { uid in
                if uid == SimulatedAdapter.firstUID { self.startupAt = self.clock }
            }
        }
        configureAlertStart(owner, binding: binding)
        if let gate = shutdownStall {
            stallOwner = owner
            owner.onInputStop = { uid in
                if uid == SimulatedAdapter.firstUID { gate.block() }
            }
        }
        let original = try owner.transport()
        let routes: SilentRoutes
        if startupAlignment && generations == 1, let inventoryRoutes {
            routes = try inventoryRoutes.initialTransportRoutes(endpoints: binding.endpoints, probe: startupProbe)
        } else if splitWake && generations == 2, let inventoryRoutes {
            routes = try inventoryRoutes.returningTransportRoutes(
                for: binding, wake: true, probe: startupProbe,
                observe: { try owner.observation($0, input: $1) })
        } else {
            routes = original.routes
        }
        var transport = makeRehearsalTransport(original, routes: routes, owner: owner)
        if let gate = shutdownStall {
            transport.recoveryShutdown = RecoveryShutdown(
                now: { self.clock }, pause: { seconds in
                    gate.awaitEntry()
                    self.advance(seconds)
                    self.recordStallWake(gate)
                }, deadline: { self.sleepReceipt.map { $0 + 45 } }, fence: gate.fence,
                launch: { job in gate.launch(job) })
        }
        defer {
            if shutdownStall == nil { recordRehearsalOwner(owner) }
        }
        let result = try transport.runRecovery(event: event, cancelled: cancelled, body: body)
        if scenario == .sleepWake && power != .awake { waiting = true }
        return result
    }

    private func configureAlertStart(_ owner: RecoveryAdapter, binding: RecoveryBinding) {
        guard splitWake && generations == 2 else { return }
        owner.onInputStart = { [unowned self] uid in
            if uid == binding.endpoints["bInput"]?.uid { self.alertBStartedAt = self.clock }
        }
    }

    private func makeRehearsalTransport(
        _ original: OutputTransport, routes: SilentRoutes, owner: RecoveryAdapter
    ) -> OutputTransport {
        OutputTransport(
            endpoints: original.endpoints, isolation: original.isolation, routes: routes,
            makeSink: { id in
                let sink = try original.makeSink(id)
                return self.fault == "stopFailure" || (self.fault == "secondStopFailure" && self.generations == 2)
                    ? RecoveryFailingStop(sink) : sink
            }, now: original.now,
            sleep: { [gate = shutdownStall] seconds in
                if let gate, gate.hasEntered {
                    owner.sleep(seconds)
                    return
                }
                self.advance(seconds)
                let actionDue = self.actionAt.map { self.clock - $0 >= 1 } ?? false
                let interrupted =
                    actionDue && !self.waiting && self.fault != "noAction"
                    && (self.scenario == .reconnect || self.fault == "sleepLoss")
                if interrupted {
                    owner.fault =
                        self.stagedReconnect ? "readDisconnect" : (self.fault == "format" ? "format" : "disconnect")
                }
                owner.sleep(seconds)
            }, synthetic: true, inputAdapter: owner)
    }

    func recordRehearsalOwner(_ owner: RecoveryAdapter) {
        references.append(RecoveryRehearsalReference(owner))
        references.append(contentsOf: owner.inputs.map { RecoveryRehearsalReference($0) })
        references.append(contentsOf: owner.sinks.map { RecoveryRehearsalReference($0) })
        voiceAttachments += owner.voiceAttachments
        audibleSamples += owner.audibleA + owner.audibleB
        startStopCounts.append([owner.inputStarts, owner.inputStops, owner.sinkStarts, owner.sinkStops])
        checks.append(
            owner.inputStarts == 2 && owner.inputStops == 2 && owner.sinkStarts == 2 && owner.sinkStops == 2
                && owner.inputs.allSatisfy { !$0.running && $0.lane == nil }
                && owner.sinks.allSatisfy { !$0.running && $0.lane == nil }
                && owner.voiceAttachments == 0 && owner.audibleA == 0 && owner.audibleB == 0)
    }

    func cancelStartupIfNeeded(kind: String, detail: String) {
        guard startupAlignment || alertAlignment else { return }
        if fault == "cancelAfterAlignment" && kind == "startupDefaults"
            && detail == "builtInAligned" { cancelled = true }
        if fault == "cancelWake" && kind == "recoveryStage"
            && detail == "didWake" { cancelled = true }
        if fault == "cancelSecond" && kind == "voiceStage"
            && generations == 2 { cancelled = true }
    }

    func recordWakeWarmupDrift(_ owner: RecoveryAdapter?) {
        guard fault == "changeDuringWarmup", wakeWarmupDriftAt == nil, let owner else { return }
        guard owner.inputStarts > 0, owner.sinkStarts > 0 else { return }
        wakeWarmupDriftAt = clock
    }

    func wakeRoutes() throws -> RecoveryRoutes {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        return try RecoveryRoutes(
            endpoints: binding.endpoints,
            inventory: { [unowned self] in
                guard waiting else { return roles.map { self.binding.endpoints[$0]! } }
                if wakeReturnAt == nil { wakeReturnAt = clock }
                let elapsed = clock - wakeReturnAt!
                let fresh = freshBinding.endpoints
                if fault == "noReturn" || fault == "lateWakeNoReturn" || elapsed < 0.2 {
                    recordWakeStage("missing")
                    wakeMissingB = true
                    return [fresh["aInput"]!, fresh["aOutput"]!]
                }
                if fault == "partialReturn" || elapsed < (wakeDefaultSwitch || splitWake ? 0.5 : 0.4) {
                    recordWakeStage("partial")
                    wakePartialB = true
                    return [fresh["aInput"]!, fresh["aOutput"]!, fresh["bInput"]!]
                }
                recordWakeStage("full")
                if firstFullWakeAt == nil { firstFullWakeAt = clock }
                return roles.map { fresh[$0]! }
            },
            defaults: { [unowned self] in self.wakeDefaults() },
            builtInUID: { [unowned self] id, input in self.splitBuiltInUID(id, input: input) },
            observe: { [unowned self] endpoint, input in
                if startupAlignment || splitWake, let owner = activeAdapter {
                    return try owner.observation(endpoint, input: input)
                }
                return SilentRoutes.Observation(
                    uid: endpoint.uid, alive: true, transport: endpoint.transport,
                    rate: 44_100, channels: input ? 1 : 2, busy: false)
            })
    }

    private func wakeDefaults() -> AudioDefaults {
        let endpoints = waiting ? freshBinding.endpoints : binding.endpoints
        if splitWake && generations == 2 && activeAdapter != nil { pinnedDefaultReads += 1 }
        if startupAlignment { return startupDefaults(endpoints) }
        if splitWake { return splitDefaults(endpoints) }
        if waiting && (fault == "fallback" || (rechecked && fault == "defaultChange")) {
            return AudioDefaults(input: 90, output: 91, systemOutput: 92)
        }
        let elapsed = wakeReturnAt.map { clock - $0 } ?? 0
        let switchDue =
            fault == "lateSwitch"
            ? firstFullWakeAt.map { clock - $0 >= 0.1 } ?? false : elapsed >= 0.35
        let switched =
            waiting && wakeDefaultSwitch && switchDue
            && !(rechecked && fault == "revertAfterReady")
            && wakeWarmupDriftAt == nil
        if switched {
            if wakeSwitchAt == nil { wakeSwitchAt = clock }
            if elapsed < 0.5 { switchedBeforeFull = true }
        }
        let input = switched ? endpoints["bInput"]!.deviceID : endpoints["aInput"]!.deviceID
        let output = switched ? endpoints["bOutput"]!.deviceID : endpoints["aOutput"]!.deviceID
        if waiting && wakeDefaultSwitch && fault == "mixed" {
            return AudioDefaults(input: input, output: output, systemOutput: endpoints["aOutput"]!.deviceID)
        }
        if waiting && wakeDefaultSwitch && fault == "churning" {
            let alternate = Int(elapsed / 0.1) % 2 == 0
            return AudioDefaults(
                input: alternate ? endpoints["aInput"]!.deviceID : endpoints["bInput"]!.deviceID,
                output: alternate ? endpoints["aOutput"]!.deviceID : endpoints["bOutput"]!.deviceID,
                systemOutput: alternate ? endpoints["aOutput"]!.deviceID : endpoints["bOutput"]!.deviceID)
        }
        return AudioDefaults(input: input, output: output, systemOutput: output)
    }

    var switchedWakeEventsMatched: Bool {
        guard let switchTime = wakeSwitchAt, let fullTime = firstFullWakeAt, let readyTime = readyEventAt,
            readyTime - switchTime >= 0.5,
            switchTime < fullTime || switchTime - fullTime < 0.5,
            let sleep = events.firstIndex(of: "recoveryStage:willSleep"),
            let wake = events.firstIndex(of: "recoveryStage:didWake"),
            let accepted = events.firstIndex(of: "recoveryDefaults:acceptedAtoB"),
            let ready = events.firstIndex(of: "recoveryStage:verificationReady"),
            let warmup = events.firstIndex(of: "recoveryStage:verificationWarmup"),
            let restored = events.firstIndex(of: "recoveryStage:restored")
        else { return false }
        return sleep < wake && wake < accepted && accepted < ready && ready < warmup && warmup < restored
            && events.filter { $0 == "recoveryDefaults:acceptedAtoB" }.count == 1
            && !events.contains("recoveryDefaults:changed")
    }

    var wakeEventsMatched: Bool {
        guard let waiting = events.firstIndex(of: "recoveryStage:waitingForIdle"),
            let missing = events[waiting...].firstIndex(of: "recoveryPresence:missingOther"),
            let idle = events[missing...].firstIndex(of: "recoveryPresence:idle"),
            let ready = events[idle...].firstIndex(of: "recoveryStage:verificationReady")
        else { return false }
        return waiting < missing && missing < idle && idle < ready
    }

    var startupProbe: StartupRouteProbe {
        StartupRouteProbe(
            isBuiltIn: { [unowned self] id in id == 90 && fault != "unknownOrigin" },
            profile: { [unowned self] _ in
                guard let start = alertAlignment ? alertBStartedAt : startupAt,
                    clock - start >= 0.1 else { return .virtual }
                return .voice
            })
    }

    func startupDefaults(_ endpoints: [String: Endpoint]) -> AudioDefaults {
        let elapsed = startupAt.map { clock - $0 } ?? -1
        let aligned = elapsed >= 0.35
        let drift = (fault == "inputDrift" || fault == "outputDrift") && elapsed >= 0.15 && !waiting
        let lateDrift = fault == "postAlignmentDrift" && elapsed >= 3.2 && !waiting
        let wakeDrift = fault == "wakeDrift" && waiting
        let secondDrift = fault == "secondGenerationDrift" && generations == 2 && pinnedDefaultReads > 4
        return AudioDefaults(
            input: drift && fault == "inputDrift" ? endpoints["aInput"]!.deviceID : endpoints["bInput"]!.deviceID,
            output: drift && fault == "outputDrift" ? endpoints["aOutput"]!.deviceID : endpoints["bOutput"]!.deviceID,
            systemOutput: !aligned || lateDrift || wakeDrift || secondDrift ? 90 : endpoints["bOutput"]!.deviceID)
    }

    var startupEventsMatched: Bool {
        let expected = [
            "recoveryStage:initialWarmup", "routeProfileB:virtual", "routeProfileB:voice",
            "startupDefaults:changing", "startupDefaults:builtInAligned", "recoveryStage:armed",
            "recoveryStage:willSleep", "recoveryStage:didWake", "recoveryStage:verificationReady",
            "recoveryStage:verificationWarmup", "recoveryStage:restored"
        ]
        var next = 0
        for event in events where next < expected.count {
            if event == expected[next] { next += 1 }
        }
        return next == expected.count && pinnedDefaultReads > 0
            && events.filter { $0 == "startupDefaults:builtInAligned" }.count == 1
            && events.filter { $0.hasPrefix("routeProfileB:") }.count == 2
            && !events.contains("recoveryDefaults:acceptedAtoB")
            && startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]]
    }

    private func recordWakeStage(_ stage: String) {
        if wakeStages.last != stage { wakeStages.append(stage) }
    }
}

final class RecoveryStallGate: @unchecked Sendable {
    let fence = RecoveryShutdownFence()
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var enteredStop = false
    private var stopTimedOut = false
    private var entryChecked = false
    var entryConfirmed = false
    var hasEntered: Bool { lock.withLock { enteredStop } }
    var timedOut: Bool { lock.withLock { stopTimedOut } }

    func block() {
        lock.withLock { enteredStop = true }
        entered.signal()
        let result = proceed.wait(timeout: .now() + 10)
        lock.withLock { stopTimedOut = result == .timedOut }
    }

    func awaitEntry() {
        guard !entryChecked else { return }
        entryChecked = true
        entryConfirmed = entered.wait(timeout: .now() + 5) == .success
    }

    func launch(_ job: @escaping @Sendable () -> Void) {
        Thread {
            job()
            self.finished.signal()
        }.start()
    }
}

extension RecoveryRehearsalFixture {
    func recordStallWake(_ gate: RecoveryStallGate) {
        guard gate.entryConfirmed, gate.hasEntered, stallWakeReceipt == nil, let sleep = sleepReceipt,
            clock >= sleep + 9 else { return }
        stallWakeReceipt = sleep + 9
        stallWakeObservedAt = clock
    }

    func stallPowerSnapshot() -> RecoveryPowerSnapshot {
        guard let sleep = sleepReceipt else {
            return RecoveryPowerSnapshot(state: .awake, sleepAt: nil, wakeAt: nil)
        }
        return RecoveryPowerSnapshot(
            state: stallWakeReceipt == nil ? .sleeping : .woke, sleepAt: sleep, wakeAt: stallWakeReceipt)
    }

    func finishStall() throws -> Double {
        guard let gate = shutdownStall, let sleep = sleepReceipt, gate.entryConfirmed else {
            throw RunContractError.incompleteResult
        }
        let eventCount = events.count
        gate.fence.releaseWhenFinished { gate.released.signal() }
        guard gate.released.wait(timeout: .now()) == .timedOut else {
            throw RunContractError.incompleteResult
        }
        let shutdown = RecoveryShutdown(
            now: { self.clock }, pause: { _ in }, deadline: { nil }, fence: gate.fence)
        do {
            _ = try shutdown.run(cancelled: { false }, work: { _ in 1 })
            throw RunContractError.incompleteResult
        } catch RecoveryFailure.timing {
            // The unconfirmed generation cannot be reused.
        }
        stallCutoffElapsed = clock - sleep
        clock = sleep + 150
        gate.proceed.signal()
        guard gate.released.wait(timeout: .now() + 5) == .success,
            gate.finished.wait(timeout: .now() + 5) == .success, !gate.timedOut,
            gate.released.wait(timeout: .now()) == .timedOut, events.count == eventCount
        else { throw RunContractError.incompleteResult }
        do {
            _ = try shutdown.run(cancelled: { false }, work: { _ in 1 })
            throw RunContractError.incompleteResult
        } catch RecoveryFailure.timing {
            // Completion does not make an unconfirmed generation reusable.
        }
        guard let owner = stallOwner,
            owner.inputs.allSatisfy({ $0.starts == 1 && $0.stops == 1 }),
            owner.sinks.allSatisfy({ $0.starts == 1 && $0.stops == 1 })
        else { throw RunContractError.incompleteResult }
        recordRehearsalOwner(owner)
        stallOwner = nil
        return clock - sleep
    }

    func shutdownStallMatched(_ measurement: RecoveryMeasurement, completion: Double) -> Bool {
        guard let sleep = sleepReceipt, let shutdown = measurement.shutdown else { return false }
        let expected = ["recoveryStage:willSleep", "recoveryStage:didWake", "recoveryShutdown:inputA",
                        "recoveryStop:unconfirmed", "recoveryIdle:unavailable"]
        var next = 0
        for event in events where next < expected.count {
            if event == expected[next] { next += 1 }
        }
        return measurement.finding == .shutdownTimedOut && measurement.outcome == .failed
            && measurement.armed && measurement.willSleep && measurement.didWake && !measurement.verifiedReady
            && abs((measurement.wakeSeconds ?? 0) - 9) < 0.000_001 && shutdown.phase == .inputA
            && stallWakeReceipt != nil && (stallWakeObservedAt ?? 0) >= sleep + 9
            && (stallWakeObservedAt ?? clock) < sleep + 45
            && abs(clock - sleep - completion) < 0.000_001 && abs(completion - 150) < 0.000_001
            && abs((stallCutoffElapsed ?? 0) - 45) < 0.000_001
            && abs(shutdown.elapsedSeconds - 45) < 0.000_001
            && measurement.first != nil && measurement.first?.localStopSucceeded == nil && measurement.second == nil
            && generations == 1 && launchedIDs == [binding.deviceIDs]
            && startStopCounts == [[2, 2, 2, 2]] && checks == [true]
            && references.count == 5 && references.allSatisfy { $0.value == nil }
            && voiceAttachments == 0 && audibleSamples == 0 && next == expected.count
            && !events.contains("recoveryStop:succeeded")
            && !events.contains("recoveryStage:verificationReady")
    }
}
