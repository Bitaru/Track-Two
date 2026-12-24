import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func outputFixture(_ participantB: Bool = false) throws -> ArbiterFixture {
    let fixture = try ArbiterFixture()
    fixture.initial = participantB ? ArbiterFixture.virtualB : ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    return fixture
}

private func busyOutput(_ participantB: Bool = false) -> RouteSnapshot {
    RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12, idle: participantB),
                  bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22, idle: !participantB),
                  aProfile: participantB ? .voice : .virtual, bProfile: participantB ? .virtual : .voice,
                  bIsDefaultOutput: true)
}

@Test func t40ArbiterOutputRehearsalsMeasureLifecycle() throws {
    for scenario in ["arbitrate-output", "arbitrate-output-b", "arbitrate-output-virtual",
                     "arbitrate-output-silent", "arbitrate-output-rapid"] {
        let rehearsal = try ArbiterRehearsal.run(scenario: scenario)
        #expect(rehearsal.matchedExpectation)
        let json = try #require(String(data: JSONEncoder().encode(rehearsal), encoding: .utf8))
        #expect(!json.contains("11-22-33-44-55-66"))
        #expect(!json.contains("AA-BB-CC-DD-EE-FF"))
        #expect(!json.contains("Private synthetic payload"))
    }
}

@Test func t40ArbiterOutputBoundAndDrain() throws {
    for participantB in [false, true] {
        let fixture = try outputFixture(participantB)
        fixture.onSinkStart = { $0.initial = busyOutput(participantB) }
        fixture.onPump = { fixture in
            if fixture.sinkRunning {
                fixture.sinkCallbacks += 1
                fixture.sinkFrames += 960
                if fixture.time - (fixture.sinkStartTime ?? fixture.time) >= 0.3 {
                    fixture.initial = RouteSnapshot(aInput: ArbiterFixture.visible(11),
                        aOutput: ArbiterFixture.visible(12, idle: participantB), bInput: ArbiterFixture.visible(21),
                        bOutput: ArbiterFixture.visible(22, idle: !participantB), aProfile: .voice, bProfile: .voice,
                        bIsDefaultOutput: true)
                }
            } else if let stop = fixture.sinkStopTime, fixture.time - stop >= 0.2 {
                fixture.initial = ArbiterFixture.ready
            }
        }
        fixture.duringCapture = { fixture, _ in
            #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && !fixture.sinkRunning)
            #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
        }
        let (outcome, _) = try fixture.run(mode: .silentOutput)
        #expect(outcome == .passed)
        #expect(fixture.sinkIDs == [participantB ? 22 : 12])
        #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1)
        #expect((fixture.leaveTime ?? 0) >= (fixture.captureTime ?? 0))
    }
    let stuck = try outputFixture()
    stuck.onSinkStart = { $0.initial = busyOutput() }
    let (outcome, _) = try stuck.run(mode: .silentOutput)
    #expect(outcome == .failed && stuck.captures == 0)
    #expect(stuck.sinkStops == 1 && stuck.sinkReleases == 1 && stuck.left == 1)
}

@Test func t40ArbiterOutputRouteTransitionsDuringSampling() throws {
    for participantB in [false, true] {
        for identityChanged in [false, true] {
            let fixture = try outputFixture(participantB)
            var transitioned = false
            fixture.onSinkStart = {
                $0.initial = busyOutput(participantB)
                $0.sinkCallbacks = 1
                $0.sinkFrames = 960
            }
            fixture.onEvent = { kind, _ in
                if kind == "routes" && fixture.sinkRunning && !transitioned {
                    transitioned = true
                    fixture.initial = RouteSnapshot(
                        aInput: ArbiterFixture.visible(identityChanged && !participantB ? 31 : 11),
                        aOutput: ArbiterFixture.visible(12),
                        bInput: ArbiterFixture.visible(identityChanged && participantB ? 31 : 21),
                        bOutput: ArbiterFixture.visible(22),
                        aProfile: .voice, bProfile: .voice, bIsDefaultOutput: true)
                }
            }
            fixture.duringCapture = { fixture, _ in
                #expect(!fixture.sinkRunning && fixture.sinkStops == 1 && fixture.sinkReleases == 1)
                #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
            }
            let (outcome, _) = try fixture.run(mode: .silentOutput)
            #expect(transitioned)
            #expect(outcome == (identityChanged ? .failed : .passed))
            #expect(fixture.captures == (identityChanged ? 0 : 1))
            #expect(fixture.sinkIDs == [participantB ? 22 : 12])
            #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1)
            #expect(!fixture.sinkRunning && fixture.left == 1)
            if !identityChanged {
                #expect((fixture.leaveTime ?? 0) >= (fixture.captureTime ?? 0))
            }
        }
    }
}

@Test func t40ArbiterOutputNoProgressDoesNotProveRecovery() throws {
    for counters in [(UInt64(0), UInt64(0)), (0, 960), (1, 0)] {
        let fixture = try outputFixture()
        fixture.onPump = { fixture in
            if fixture.sinkRunning {
                fixture.sinkCallbacks += counters.0
                fixture.sinkFrames += counters.1
            }
        }
        let (outcome, _) = try fixture.run(mode: .silentOutput)
        let noProgress = counters.0 == 0 && counters.1 == 0
        #expect(outcome == (noProgress ? .pending : .failed) && fixture.captures == 0)
        #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
        #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
        let detail = noProgress ? "frames: 0" : "invalidated"
        #expect(fixture.events.contains { $0.0 == "outputProgress" && $0.1.contains(detail) })
    }
}

@Test func t40ArbiterOutputLatePhysicalWithoutProgressDoesNotCapture() throws {
    let fixture = try outputFixture()
    fixture.onSinkStop = { fixture in
        fixture.time += 0.2
        fixture.initial = ArbiterFixture.ready
    }
    let (outcome, _) = try fixture.run(mode: .silentOutput)
    #expect(outcome == .pending && fixture.captures == 0)
    #expect(fixture.time - (fixture.sinkStartTime ?? fixture.time) > 5)
    #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
    #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
    #expect(fixture.events.contains { $0.0 == "outputProgress" && $0.1.contains("frames: 0") })
}

@Test func t40ArbiterOutputStartEventCountsTowardBudget() throws {
    let fixture = try outputFixture()
    fixture.onEvent = { kind, _ in
        if kind == "outputStart" { fixture.time += 2 }
    }
    let (outcome, _) = try fixture.run(mode: .silentOutput)
    #expect(outcome == .pending && fixture.captures == 0)
    #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
    #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
    #expect(fixture.events.contains { $0.0 == "outputProgress" && $0.1.contains("frames: 0") })
}

@Test func t40ArbiterOutputRequiresPreflightAndCallback() throws {
    let bothVirtual = try outputFixture()
    bothVirtual.initial = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .virtual, bProfile: .virtual, bIsDefaultOutput: true)
    #expect(try bothVirtual.run(mode: .silentOutput).0 == .pending)
    #expect(bothVirtual.submitted == 0 && bothVirtual.sinkStarts == 0 && bothVirtual.captures == 0)
    let hidden = try outputFixture()
    hidden.initial = ArbiterFixture.hiddenA
    #expect(try hidden.run(mode: .silentOutput).0 == .pending)
    #expect(hidden.submitted == 0 && hidden.sinkStarts == 0)
    let busy = try outputFixture()
    busy.initial = busyOutput()
    #expect(try busy.run(mode: .silentOutput).0 == .pending)
    #expect(busy.submitted == 0 && busy.sinkIDs.isEmpty)
    let duplicate = try outputFixture()
    duplicate.initial = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(11),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .virtual, bProfile: .voice, bIsDefaultOutput: true)
    #expect(try duplicate.run(mode: .silentOutput).0 == .pending)
    #expect(duplicate.submitted == 0 && duplicate.sinkIDs.isEmpty)
    let absent = try outputFixture()
    absent.callbackAt = nil
    #expect(try absent.run(mode: .silentOutput).0 == .pending)
    #expect(absent.submitted == 1 && absent.sinkIDs.isEmpty && absent.left == 1)
    let failed = try outputFixture()
    failed.callbackFailed = true
    #expect(try failed.run(mode: .silentOutput).0 == .failed)
    #expect(failed.sinkIDs.isEmpty && failed.left == 1)
    let early = try outputFixture()
    early.returnAt = 0.1
    early.returned = ArbiterFixture.ready
    #expect(try early.run(mode: .silentOutput).0 == .passed)
    #expect(early.sinkIDs.isEmpty && early.captures == 1)
    let beforeStart = try outputFixture()
    beforeStart.onSinkCreate = { $0.initial = ArbiterFixture.ready }
    #expect(try beforeStart.run(mode: .silentOutput).0 == .passed)
    #expect(beforeStart.sinkStarts == 0 && beforeStart.sinkReleases == 1 && beforeStart.captures == 1)
}

@Test func t40ArbiterOutputSinkFaultsAreNotPasses() throws {
    for fault in ["create", "start", "snapshot", "stop"] {
        let fixture = try outputFixture()
        fixture.sinkFault = fault
        if fault == "stop" { fixture.onSinkStart = { $0.initial = ArbiterFixture.ready } }
        let (outcome, _) = try fixture.run(mode: .silentOutput)
        #expect(outcome == .failed && fixture.captures == 0 && fixture.left == 1)
        #expect(fixture.sinkIDs.count == 1)
        #expect(fixture.sinkReleases == (fault == "create" ? 0 : 1))
        if fault == "snapshot" {
            #expect(fixture.events.contains { $0.0 == "outputProgress" && $0.1.contains("invalidated") })
        }
    }
    let invalid = try outputFixture()
    invalid.sinkRate = 0
    #expect(try invalid.run(mode: .silentOutput).0 == .failed)
    #expect(invalid.sinkStops == 1 && invalid.captures == 0)
    let changedFormat = try outputFixture()
    changedFormat.onPump = { fixture in
        if fixture.sinkRunning { fixture.sinkRate = 44_100 }
    }
    #expect(try changedFormat.run(mode: .silentOutput).0 == .failed)
    #expect(changedFormat.sinkStops == 1 && changedFormat.captures == 0)
}

private func interruptOutput(_ fixture: ArbiterFixture, fault: String) {
    switch fault {
    case "cancel": fixture.isCancelled = true
    case "deadline": break
    case "duplicate": fixture.callback?(true, false)
    case "lateError": fixture.callback?(true, true)
    case "authorization": fixture.isAuthorized = false
    case "connection": fixture.isConnected = false
    case "peerBusy":
        fixture.initial = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
            bInput: ArbiterFixture.visible(21, idle: false), bOutput: ArbiterFixture.visible(22),
            aProfile: .virtual, bProfile: .voice, bIsDefaultOutput: true)
    case "profile":
        fixture.initial = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
            bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
            aProfile: .virtual, bProfile: .virtual, bIsDefaultOutput: true)
    case "identity":
        fixture.initial = RouteSnapshot(aInput: ArbiterFixture.visible(31), aOutput: ArbiterFixture.visible(12),
            bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
            aProfile: .virtual, bProfile: .voice, bIsDefaultOutput: true)
    default:
        fixture.defaultsAfter = AudioDefaults(input: 99, output: 98, systemOutput: 98)
        fixture.defaultsAt = 0
    }
}

@Test func t40ArbiterOutputSafetyInterruptionsReleaseSink() throws {
    let faults = ["cancel", "deadline", "duplicate", "lateError", "authorization", "connection",
                  "peerBusy", "profile", "identity", "defaults"]
    for fault in faults {
        let fixture = try outputFixture()
        fixture.onPump = { fixture in
            if fixture.sinkRunning { interruptOutput(fixture, fault: fault) }
        }
        let (outcome, _) = try fixture.run(mode: .silentOutput, deadline: fault == "deadline" ? 0.4 : 70)
        #expect(outcome != .passed && fixture.captures == 0)
        #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
    }
    let throwing = try outputFixture()
    throwing.onEvent = { kind, _ in if kind == "outputStart" { throw ArbiterFixture.Fault.injected } }
    #expect(throws: ArbiterFixture.Fault.self) { try throwing.run(mode: .silentOutput) }
    #expect(throwing.sinkStops == 1 && throwing.sinkReleases == 1 && throwing.left == 1 && throwing.captures == 0)
}

@Test func t40ArbiterOutputRapidPhysicalRecoveryWithoutProgress() throws {
    for participantB in [false, true] {
        let fixture = try outputFixture(participantB)
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        fixture.duringCapture = { fixture, _ in
            #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && !fixture.sinkRunning)
            #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
        }
        #expect(try fixture.run(mode: .silentOutput).0 == .passed)
        #expect(fixture.sinkIDs == [participantB ? 22 : 12])
        #expect(fixture.captures == 1 && fixture.left == 1)
        #expect(fixture.events.contains {
            $0.0 == "outputProgress" && $0.1.contains("callbacks: 0; frames: 0")
        })
    }

    let silent = try outputFixture()
    silent.report = try StagedSimulation.run(scenario: "staged-silent").report
    silent.onSinkStart = { $0.initial = ArbiterFixture.ready }
    #expect(try silent.run(mode: .silentOutput).0 == .failed)
    #expect(silent.captures == 1 && silent.sinkStops == 1 && silent.sinkReleases == 1 && silent.left == 1)
}

@Test func t40ArbiterOutputRapidRecoveryRequiresRevalidation() throws {
    for unsafe in [false, true] {
        let fixture = try outputFixture()
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        var changed = false
        fixture.onEvent = { kind, _ in
            if kind == "outputProgress" && !changed {
                changed = true
                if unsafe {
                    interruptOutput(fixture, fault: "identity")
                } else {
                    fixture.initial = ArbiterFixture.virtualA
                }
            }
        }
        #expect(try fixture.run(mode: .silentOutput).0 == (unsafe ? .failed : .pending))
        #expect(changed && fixture.captures == 0)
        #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
    }
}

@Test func t40ArbiterOutputRapidRecoveryMustPrecedeExpiry() throws {
    for expireAtStart in [false, true] {
        let fixture = try outputFixture()
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        fixture.onEvent = { kind, _ in
            if kind == (expireAtStart ? "outputStart" : "outputProgress") {
                fixture.time += 5
            }
        }
        #expect(try fixture.run(mode: .silentOutput).0 == .pending)
        #expect(fixture.captures == 0)
        #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
        #expect(fixture.events.contains {
            $0.0 == "outputProgress" && $0.1.contains("callbacks: 0; frames: 0")
        })
    }
}

@Test func t40ArbiterOutputSilentInputAndCleanupFailure() throws {
    let silent = try outputFixture()
    silent.report = try StagedSimulation.run(scenario: "staged-silent").report
    silent.onSinkStart = {
        $0.sinkCallbacks = 1
        $0.sinkFrames = 960
        $0.initial = ArbiterFixture.ready
    }
    #expect(try silent.run(mode: .silentOutput).0 == .failed)
    #expect(silent.captures == 1 && silent.events.contains { $0.0 == "cleanup" })
    #expect(silent.sinkReleases == 1 && silent.left == 1)

    let cleanup = try outputFixture()
    cleanup.onSinkStart = {
        $0.sinkCallbacks = 1
        $0.sinkFrames = 960
        $0.initial = ArbiterFixture.ready
    }
    cleanup.duringCapture = { fixture, _ in fixture.initial = ArbiterFixture.hiddenA }
    #expect(try cleanup.run(mode: .silentOutput).0 == .failed)
    #expect(cleanup.captures == 1 && cleanup.sinkReleases == 1 && cleanup.left == 1)
    #expect(!cleanup.events.contains { $0.0 == "cleanup" })
}
