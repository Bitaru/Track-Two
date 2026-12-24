import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func startupBothVirtual() -> RouteSnapshot {
    RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .virtual, bProfile: .virtual, bIsDefaultOutput: true)
}

@Test func t60ListeningStartupRecoversBothInDefaultOrder() throws {
    for output in [UInt32(12), 22, 99] {
        let fixture = try ArbiterFixture()
        fixture.initial = startupBothVirtual()
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.defaultsBefore = .init(input: 11, output: output, systemOutput: 12)
        let firstB = output == 22
        var starts: [TimeInterval] = []
        var stops: [TimeInterval] = []
        fixture.onSinkCreate = { fixture in
            #expect(!fixture.sinkRunning)
            if fixture.sinkIDs.count == 2 {
                #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1)
            }
        }
        fixture.onSinkStart = { fixture in
            starts.append(fixture.time)
            fixture.initial = fixture.sinkStarts == 1
                ? (firstB ? ArbiterFixture.virtualA : ArbiterFixture.virtualB)
                : ArbiterFixture.ready
        }
        fixture.onSinkStop = { stops.append($0.time) }
        let helper = try startup(fixture)
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, stop in
            #expect(!stop() && fixture.left == 0)
            #expect(fixture.sinkStops == 2 && fixture.sinkReleases == 2 && !fixture.sinkRunning)
            #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
        })
        #expect(fixture.sinkIDs == (firstB ? [22, 12] : [12, 22]))
        #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
        #expect(starts.count == 2 && stops.count == 2)
        for (start, stop) in zip(starts, stops) { #expect(stop - start <= 5.000_001) }
    }
}

@Test func t60ListeningStartupSkipsRoutesRecoveredBeforeProbe() throws {
    for recovered in ["both", "first", "secondDuringCreate"] {
        let fixture = try ArbiterFixture()
        fixture.initial = startupBothVirtual()
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.defaultsBefore = .init(input: 11, output: 12, systemOutput: 12)
        if recovered != "secondDuringCreate" {
            fixture.onPump = { fixture in
                if fixture.callbackAt == nil && fixture.sinkIDs.isEmpty {
                    fixture.initial = recovered == "both" ? ArbiterFixture.ready : ArbiterFixture.virtualB
                }
            }
            if recovered == "first" {
                fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
            }
        } else {
            fixture.onSinkStart = { $0.initial = ArbiterFixture.virtualB }
            fixture.onSinkCreate = { fixture in
                if fixture.sinkIDs.count == 2 { fixture.initial = ArbiterFixture.ready }
            }
        }
        let helper = try startup(fixture)
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
            #expect(!fixture.sinkRunning && fixture.left == 0)
        })
        let expected: [UInt32] = recovered == "both" ? [] : (recovered == "first" ? [22] : [12, 22])
        #expect(fixture.sinkIDs == expected)
        let starts = recovered == "secondDuringCreate" ? 1 : expected.count
        #expect(fixture.sinkStarts == starts && fixture.sinkStops == starts)
        #expect(fixture.sinkReleases == expected.count && fixture.submitted == 1 && fixture.left == 1)
    }
}

@Test func t60ListeningStartupDualAccessAndStalledProbes() throws {
    for fault in ["permission", "link", "first", "second"] {
        let fixture = try ArbiterFixture()
        fixture.initial = startupBothVirtual()
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        if fault == "permission" { fixture.isAuthorized = false }
        if fault == "link" { fixture.isConnected = false }
        if fault == "second" { fixture.onSinkStart = { $0.initial = ArbiterFixture.virtualB } }
        let helper = try startup(fixture)
        do {
            _ = try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
                Issue.record("Unexpected body")
            })
            Issue.record("Expected failure")
        } catch {
            let expected: ListeningArbitration.Problem = fault == "permission" ? .authorization
                : (fault == "link" ? .reconnect : .ownership)
            #expect(error as? ListeningArbitration.Problem == expected)
        }
        let count = fault == "first" ? 1 : (fault == "second" ? 2 : 0)
        #expect(fixture.sinkStarts == count && fixture.sinkStops == count && fixture.sinkReleases == count)
        #expect(fixture.submitted <= 1 && fixture.left == fixture.submitted && fixture.captures == 0)
        #expect(!fixture.sinkRunning)
        if count > 0 {
            #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
        }
    }
}

@Test func t60ListeningStartupDualRejectsSecondProbeChanges() throws {
    for fault in ["peer", "identity", "defaults", "stop", "cleanup"] {
        let fixture = try ArbiterFixture()
        fixture.initial = startupBothVirtual()
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.onSinkStart = { fixture in
            if fixture.sinkStarts == 1 {
                fixture.initial = ArbiterFixture.virtualB
            } else {
                switch fault {
                case "peer": fixture.initial = startupBothVirtual()
                case "identity":
                    fixture.initial = RouteSnapshot(aInput: ArbiterFixture.visible(31),
                        aOutput: ArbiterFixture.visible(12), bInput: ArbiterFixture.visible(21),
                        bOutput: ArbiterFixture.visible(22), aProfile: .voice, bProfile: .virtual,
                        bIsDefaultOutput: false)
                case "defaults": fixture.defaultsBefore = .init(input: 90, output: 91, systemOutput: 92)
                case "stop": fixture.isCancelled = true
                default: fixture.sinkFault = "stop"; fixture.isCancelled = true
                }
            }
        }
        let helper = try startup(fixture)
        do {
            _ = try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, _ in
                Issue.record("Unexpected body")
            })
            Issue.record("Expected failure")
        } catch {
            if fault == "stop" {
                if case IndependentCapture.Problem.cancelled = error {
                    // The clean stop retains cancellation.
                } else {
                    Issue.record("Expected cancellation, got \(error)")
                }
            } else {
                #expect(error as? ListeningArbitration.Problem == .unsafe)
            }
        }
        #expect(fixture.sinkIDs == [12, 22] && fixture.sinkStarts == 2)
        #expect(fixture.sinkStops == 2 && fixture.sinkReleases == 2 && !fixture.sinkRunning)
        #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
    }
}

@Test func t60ListeningStartupDualSharesPreparationDeadline() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = startupBothVirtual()
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.callbackAt = 6
    var starts: [TimeInterval] = []
    var stops: [TimeInterval] = []
    fixture.onSinkStart = { fixture in
        starts.append(fixture.time)
        if fixture.sinkStarts == 1 {
            fixture.time += 2
            fixture.initial = ArbiterFixture.virtualB
        } else {
            fixture.time += 1.7
            fixture.initial = ArbiterFixture.ready
        }
    }
    fixture.onSinkStop = { stops.append($0.time) }
    let helper = try startup(fixture)
    #expect(throws: ListeningArbitration.Problem.reconnect) {
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
            Issue.record("Unexpected body after deadline")
        })
    }
    #expect(fixture.sinkIDs == [12, 22] && fixture.sinkStarts == 2 && fixture.sinkStops == 2)
    #expect(fixture.sinkReleases == 2 && fixture.submitted == 1 && fixture.left == 1)
    #expect(starts.count == 2 && stops.count == 2)
    for (start, stop) in zip(starts, stops) { #expect(stop - start < 5) }
    #expect(fixture.time >= 10 && !fixture.sinkRunning && fixture.captures == 0)
}

@Test func t60ListeningStartupSingleLatePhysicalAfterProgress() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.onPump = { fixture in
        if fixture.sinkRunning {
            fixture.sinkCallbacks += 1
            fixture.sinkFrames += 960
        } else if let stop = fixture.sinkStopTime, fixture.time - stop >= 0.1 {
            fixture.initial = ArbiterFixture.ready
        }
    }
    let helper = try startup(fixture)
    try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
        #expect(fixture.left == 0 && !fixture.sinkRunning)
        #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
        #expect(fixture.time < 10)
    })
    #expect(fixture.sinkIDs == [12] && fixture.sinkStarts == 1)
    #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && fixture.left == 1)
    #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
}
