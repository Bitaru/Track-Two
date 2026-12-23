import ConversationCore
import CoreAudio
import Testing

@testable import LabControl

private func startupDevices() -> [Endpoint] {
    let selection = ArbiterFixture.selection
    return [
        (selection.participantA.inputUID, UInt32(11), true),
        (selection.participantA.outputUID, UInt32(12), false),
        (selection.participantB.inputUID, UInt32(21), true),
        (selection.participantB.outputUID, UInt32(22), false)
    ].map { uid, id, input in
        Endpoint(uid: uid, deviceID: id, name: "headset", transport: kAudioDeviceTransportTypeBluetooth,
                 inputChannels: input ? 1 : 0, outputChannels: input ? 0 : 2)
    }
}

private func startup(_ fixture: ArbiterFixture, inventory: @escaping () throws -> [Endpoint] = startupDevices,
                     permission: @escaping () throws -> Void = {}) throws -> ListeningStartup {
    let environment = fixture.environment(mode: .silentOutput)
    return ListeningStartup(selection: ArbiterFixture.selection,
        binding: ListeningBinding(endpoints: try ArbiterFixture.selection.resolve(in: startupDevices()),
                                  readiness: ListeningReadiness()),
        inventory: inventory, sample: environment.sample, environment: { environment }, permission: permission)
}

@Test func t60ListeningStartupPhysicalSkipsArbitration() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.ready
    fixture.isAuthorized = false
    let helper = try startup(fixture)
    let result = try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, stop in
        #expect(!stop())
        return 42
    })
    #expect(result == 42 && fixture.submitted == 0 && fixture.left == 0 && fixture.sinkStarts == 0)
}

@Test func t60ListeningStartupPhysicalRejectsRouteChangeDuringFinalPermission() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.ready
    var checks = 0
    let helper = try startup(fixture, permission: {
        checks += 1
        if checks == 2 { fixture.initial = ArbiterFixture.virtualA }
    })
    #expect(throws: ListeningArbitration.Problem.unsafe) {
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
            Issue.record("Unexpected body after route change")
        })
    }
    #expect(checks == 2 && fixture.submitted == 0 && fixture.captures == 0)
}

@Test func t60ListeningStartupRejectsUnsafeInitialRoutes() throws {
    let bothVirtual = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .virtual, bProfile: .virtual, bIsDefaultOutput: true)
    let unknown = RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true)
    let busy = RouteSnapshot(aInput: ArbiterFixture.visible(11, idle: false), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .virtual, bProfile: .voice, bIsDefaultOutput: true)
    for route in [ArbiterFixture.hiddenA, bothVirtual, unknown, busy] {
        let fixture = try ArbiterFixture()
        fixture.initial = route
        let helper = try startup(fixture)
        #expect(throws: (any Error).self) {
            try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
                Issue.record("Unexpected body")
            })
        }
        #expect(fixture.submitted == 0 && fixture.sinkStarts == 0)
    }
}

@Test func t60ListeningStartupRecoversEitherRoleAndLeavesAfterBody() throws {
    for targetB in [false, true] {
        for rapid in [false, true] {
            let fixture = try ArbiterFixture()
            fixture.initial = targetB ? ArbiterFixture.virtualB : ArbiterFixture.virtualA
            fixture.returnAt = .infinity
            fixture.defaultsBefore = .init(input: 11, output: 12, systemOutput: 99)
            fixture.defaultsAfter = .init(input: 11, output: 12, systemOutput: 12)
            fixture.defaultsAt = .infinity
            fixture.onSinkStart = { fixture in
                if rapid { fixture.initial = ArbiterFixture.ready; fixture.defaultsAt = fixture.time }
            }
            fixture.onPump = { fixture in
                if fixture.sinkRunning && !rapid {
                    fixture.sinkCallbacks += 1
                    fixture.sinkFrames += 960
                    fixture.initial = ArbiterFixture.ready
                    fixture.defaultsAt = fixture.time
                }
            }
            let helper = try startup(fixture)
            try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, stop in
                #expect(!stop() && fixture.left == 0 && fixture.captures == 0)
                #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && !fixture.sinkRunning)
                #expect(fixture.time - (fixture.sinkStopTime ?? fixture.time) >= 0.5)
            })
            #expect(fixture.submitted == 1 && fixture.left == 1)
            #expect(fixture.sinkIDs == [targetB ? 22 : 12])
        }
    }
}

private func startupFault(_ fault: String, fixture: ArbiterFixture) {
    switch fault {
    case "permission": fixture.isAuthorized = false
    case "link": fixture.isConnected = false
    case "callback": fixture.callbackFailed = true
    case "timeout": fixture.callbackAt = nil
    case "cancel": fixture.onPump = { $0.isCancelled = true }
    case "cleanup": fixture.sinkFault = "stop"; fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    case "identity", "defaults": fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    default: break
    }
}

@Test func t60ListeningStartupFailuresNeverRetryOrOpenBody() throws {
    for fault in ["permission", "link", "callback", "timeout", "cancel", "cleanup", "identity", "defaults"] {
        let fixture = try ArbiterFixture()
        fixture.initial = ArbiterFixture.virtualA
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        startupFault(fault, fixture: fixture)
        let helper = try startup(fixture, inventory: {
            var devices = startupDevices()
            if fault == "identity" { devices.removeFirst() }
            if fault == "defaults" { fixture.defaultsBefore = .init(input: 90, output: 91, systemOutput: 92) }
            return devices
        })
        #expect(throws: (any Error).self) {
            try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, _ in
                Issue.record("Unexpected body")
            })
        }
        #expect(fixture.submitted <= 1 && fixture.left == fixture.submitted)
        #expect(fixture.captures == 0 && !fixture.sinkRunning)
    }
}

@Test func t60ListeningStartupRechecksPermissionBeforeBody() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    var checks = 0
    let helper = try startup(fixture, permission: {
        checks += 1
        if checks == 2 { throw ListeningOperation.Problem.denied }
    })
    #expect(throws: ListeningOperation.Problem.denied) {
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
            Issue.record("Unexpected body")
        })
    }
    #expect(checks == 2 && fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
}

@Test func t60ListeningStartupRejectsChangesDuringFinalPermission() throws {
    for change in ["authorization", "link", "routes", "defaults"] {
        let fixture = try ArbiterFixture()
        fixture.initial = ArbiterFixture.virtualA
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        var checks = 0
        let helper = try startup(fixture, permission: {
            checks += 1
            guard checks == 2 else { return }
            switch change {
            case "authorization": fixture.isAuthorized = false
            case "link": fixture.isConnected = false
            case "routes": fixture.initial = ArbiterFixture.virtualA
            default: fixture.defaultsBefore = .init(input: 90, output: 91, systemOutput: 92)
            }
        })
        #expect(throws: ListeningArbitration.Problem.unsafe) {
            try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
                Issue.record("Unexpected body after \(change)")
            })
        }
        #expect(checks == 2 && fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
    }
}

@Test func t60ListeningStartupChecksRealPermissionForBothChoices() throws {
    for conversation in [false, true] {
        let fixture = try ArbiterFixture()
        fixture.initial = ArbiterFixture.virtualA
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        let choice = ListeningChoice(source: .sample, conversation: conversation)
        var checks = 0
        let helper = try startup(fixture, permission: {
            try ListeningOperation.checkPermission(choice, status: {
                checks += 1
                return PermissionSnapshot.map(checks == 1 ? .authorized : .denied)
            })
        })
        if conversation {
            #expect(throws: ListeningOperation.Problem.denied) {
                try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
                    Issue.record("Unexpected conversation")
                })
            }
            #expect(checks == 2)
        } else {
            try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, stop in
                fixture.time += 20
                #expect(!stop() && fixture.left == 0)
            })
            #expect(checks == 0)
        }
        #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
    }
}

@Test func t60ListeningStartupRunsAuthorizedConversation() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    let choice = ListeningChoice(source: .sample, conversation: true)
    var checks = 0
    let helper = try startup(fixture, permission: {
        try ListeningOperation.checkPermission(choice, status: {
            checks += 1
            return PermissionSnapshot.map(.authorized)
        })
    })
    try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, stop in
        fixture.time += 20
        #expect(!stop() && fixture.left == 0)
    })
    #expect(checks == 2 && fixture.submitted == 1 && fixture.left == 1)
}

@Test func t60ListeningStartupRejectsDelayedPreparation() throws {
    for delay in ["completion", "inventory", "permission"] {
        let fixture = try ArbiterFixture()
        fixture.initial = ArbiterFixture.virtualA
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        var checks = 0
        let helper = try startup(fixture, inventory: {
            if delay == "inventory" { fixture.time += 10 }
            return startupDevices()
        }, permission: {
            checks += 1
            if delay == "permission" && checks == 2 { fixture.time += 10 }
        })
        #expect(throws: (any Error).self) {
            try helper.run(cancelled: { false }, event: { kind, _ in
                if delay == "completion" && kind == "completion" { fixture.time += 10 }
            }, body: { _, _ in Issue.record("Unexpected late startup") })
        }
        #expect(fixture.submitted == 1 && fixture.left == 1 && !fixture.sinkRunning)
    }
}

@Test func t60ListeningStartupPreservesFailureWhenCancelled() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.callbackFailed = true
    let helper = try startup(fixture)
    do {
        _ = try helper.run(cancelled: { fixture.isCancelled }, event: { kind, _ in
            if kind == "completion" { fixture.isCancelled = true }
        }, body: { _, _ in Issue.record("Unexpected body") })
        Issue.record("Expected arbitration failure")
    } catch ListeningArbitration.Problem.unsafe {
        #expect(fixture.left == 1 && fixture.submitted == 1)
    } catch {
        Issue.record("Failure was replaced by \(error)")
    }
}

@Test func t60ListeningStartupPreservesSinkCleanupFailureWhenCancelled() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.sinkFault = "stop"
    fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    fixture.onSinkStop = { $0.isCancelled = true }
    let helper = try startup(fixture)
    #expect(throws: ListeningArbitration.Problem.unsafe) {
        try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, _ in
            Issue.record("Unexpected body")
        })
    }
    #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
}

@Test func t60ListeningStartupLateCompletionAfterCancellationCannotStart() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.callbackAt = nil
    fixture.onPump = { $0.isCancelled = true }
    let helper = try startup(fixture)
    #expect(throws: IndependentCapture.Problem.self) {
        try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, _ in
            Issue.record("Unexpected body")
        })
    }
    fixture.callback?(true, false)
    #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.sinkStarts == 0 && fixture.captures == 0)
}

@Test func t60ListeningStartupDuplicateFailureWinsOverStop() throws {
    for failed in [false, true] {
        let fixture = try ArbiterFixture()
        fixture.initial = ArbiterFixture.virtualA
        fixture.returnAt = .infinity
        fixture.defaultsAt = .infinity
        fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
        let helper = try startup(fixture)
        #expect(throws: ListeningArbitration.Problem.unsafe) {
            try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, stop in
                fixture.callback?(true, failed)
                fixture.isCancelled = true
                #expect(stop())
                throw IndependentCapture.Problem.cancelled
            })
        }
        #expect(fixture.submitted == 1 && fixture.left == 1)
    }
}

@Test func t60ListeningStartupCleanStopRemainsCancelled() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    let helper = try startup(fixture)
    #expect(throws: IndependentCapture.Problem.self) {
        try helper.run(cancelled: { fixture.isCancelled }, event: { _, _ in }, body: { _, _ in
            fixture.isCancelled = true
            throw IndependentCapture.Problem.cancelled
        })
    }
    #expect(fixture.submitted == 1 && fixture.left == 1)
}

@Test func t60ListeningStartupThrowDuringSinkReleasesLease() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    let helper = try startup(fixture)
    #expect(throws: ArbiterFixture.Fault.self) {
        try helper.run(cancelled: { false }, event: { kind, _ in
            if kind == "outputStart" { throw ArbiterFixture.Fault.injected }
        }, body: { _, _ in Issue.record("Unexpected body") })
    }
    #expect(fixture.submitted == 1 && fixture.left == 1)
    #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1 && !fixture.sinkRunning)
}

@Test func t60ListeningStartupPreservesBodyErrorsAndReleasesLease() throws {
    let fixture = try ArbiterFixture()
    fixture.initial = ArbiterFixture.virtualA
    fixture.returnAt = .infinity
    fixture.defaultsAt = .infinity
    fixture.onSinkStart = { $0.initial = ArbiterFixture.ready }
    let helper = try startup(fixture)
    #expect(throws: ArbiterFixture.Fault.self) {
        try helper.run(cancelled: { false }, event: { _, _ in }, body: { _, _ in
            #expect(fixture.left == 0)
            throw ArbiterFixture.Fault.injected
        })
    }
    #expect(fixture.left == 1 && fixture.submitted == 1 && fixture.captures == 0)
}
