import Foundation
import Testing

@testable import LabControl

private func t60IdleSwitchDuration(from conversation: Bool, output: UInt32, carryRelease: Bool) throws -> Double {
    let fixture = ConversationSwitchFixture()
    fixture.defaults = output == 12
        ? .init(input: 10, output: 12, systemOutput: 13)
        : .init(input: 11, output: 13, systemOutput: 12)
    fixture.release = ListeningRelease(processes: { [] }, ownPID: 1)
    var started: Double?
    do {
        _ = try fixture.segment(conversation: conversation) {
            started = fixture.bridge.now()
            fixture.bridge.silent.externalOutput = nil
            throw IndependentCapture.Problem.cancelled
        }
        Issue.record("Expected a clean mode change")
    } catch IndependentCapture.Problem.cancelled {}
    if !carryRelease { fixture.release = ListeningRelease(processes: { [] }, ownPID: 1) }
    var finished: Double?
    var order: [String] = []
    fixture.bridge.onInputStart = { uid in
        order.append(uid == SimulatedAdapter.firstUID ? "micA" : "micB")
    }
    fixture.bridge.onSinkStart = { id in
        order.append(id == 12 ? "outputA" : "outputB")
    }
    let result = try fixture.segment(conversation: !conversation) {
        finished = fixture.bridge.now()
        let activeSinks = fixture.bridge.silent.sinks.filter(\.running)
        #expect(Set(activeSinks.map(\.id)) == Set([UInt32(12), 13]))
        let activeInputs = fixture.bridge.sessions.filter(\.running)
        #expect(Set(activeInputs.map(\.uid)) == (conversation
                ? Set<String>() : Set([SimulatedAdapter.firstUID, SimulatedAdapter.secondUID])))
    }
    #expect(result.issue == nil && result.recovered)
    #expect(result.starts.count == 2)
    #expect(result.starts.allSatisfy { $0.frames > 0 && $0.callbacks > 0 })
    if !conversation {
        #expect(order == ["micB", "outputB", "micA", "outputA"])
        let stages = try #require(result.inputStages)
        #expect(stages.contains { $0.withA && $0.bNonzeroSamples > 0 && ($0.aNonzeroSamples ?? 0) > 0
                && $0.outputFrames > 0 && $0.outputCallbacks > 0 })
    } else {
        #expect(order == (output == 12 ? ["outputA", "outputB"] : ["outputB", "outputA"]))
    }
    #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    return try #require(finished) - #require(started)
}

@Test func t60IdleSwitchTimingComparedWithFreshRelease() throws {
    for output in [UInt32(12), 13] {
        for conversation in [false, true] {
            let baseline = try t60IdleSwitchDuration(from: conversation, output: output, carryRelease: false)
            let optimized = try t60IdleSwitchDuration(from: conversation, output: output, carryRelease: true)
            if ProcessInfo.processInfo.environment["INTERCOM_SWITCH_TIMING"] == "1" {
                let direction = conversation ? "conversation-to-media" : "media-to-conversation"
                print("t60 output=\(output) direction=\(direction) baseline=\(baseline)s optimized=\(optimized)s")
            }
            #expect(optimized < (conversation ? 2 : 3))
            #expect(baseline - optimized >= 0.5)
        }
    }
}

@Test func t60SharedSwitchRoutesBothDirectionsWithEitherDefault() throws {
    for output in [UInt32(12), 13] {
        let fixture = ConversationSwitchFixture()
        if output == 12 { fixture.defaults = .init(input: 10, output: 12, systemOutput: 13) }
        for conversation in [true, false] {
            try fixture.switchFrom(conversation: !conversation)
            let result = try fixture.segment(conversation: conversation) {
                #expect(fixture.bridge.silent.externalOutput == output)
                #expect(Set(fixture.bridge.silent.sinks.filter(\.running).map(\.id)) == Set([UInt32(12), 13]))
                #expect(fixture.bridge.sessions.filter(\.running).count == (conversation ? 2 : 0))
            }
            #expect(result.issue == nil && result.recovered)
            #expect(result.starts.count == 2)
            #expect(result.starts.allSatisfy { $0.frames > 0 && $0.callbacks > 0 })
        }
    }
}

@Test func t60ConversationSwitchKeepsVideoAcrossVoiceProfileChange() throws {
    for output in [UInt32(13), 12] {
        let fixture = ConversationSwitchFixture()
        if output == 12 { fixture.defaults = .init(input: 10, output: 12, systemOutput: 13) }
        try fixture.switchFrom(conversation: false)
        let bridge = fixture.bridge
        var started: Double?
        bridge.onInputStart = { [unowned bridge] uid in
            guard uid == (output == 13 ? SimulatedAdapter.secondUID : SimulatedAdapter.firstUID) else { return }
            started = bridge.now()
            bridge.silent.externalOutput = nil
        }
        bridge.onSleep = { [unowned fixture, unowned bridge] in
            guard let started else { return }
            let elapsed = bridge.now() - started
            if elapsed >= 0.04 { fixture.voiceOutput = output }
            // The player can restart its output more than once during the same change.
            bridge.silent.externalOutput = elapsed < 0.08 || (0.15..<0.2).contains(elapsed) ? nil : output
        }
        var routed = false
        let result = try fixture.segment(conversation: true) {
            routed = true
            #expect(bridge.silent.externalOutput == output)
            #expect(bridge.sessions.filter(\.running).count == 2)
            #expect(Set(bridge.silent.sinks.filter(\.running).map(\.id)) == [12, 13])
        }
        #expect(routed && result.issue == nil && result.recovered)
        #expect(result.starts.count == 2 && result.starts.allSatisfy { $0.frames > 0 })
        #expect(bridge.sessions.count == 2 && bridge.sessions.allSatisfy { $0.stops == 1 })
    }
}

@Test func t60ConversationSwitchRejectsUnprovenPlayerReturn() throws {
    enum Fault: CaseIterable { case owner, worker, output, hidden, stillMedia, late, wrongMicrophone }
    for fault in Fault.allCases {
        let fixture = ConversationSwitchFixture()
        if fault == .wrongMicrophone { fixture.defaults = .init(input: 10, output: 12, systemOutput: 13) }
        try fixture.switchFrom(conversation: false)
        let bridge = fixture.bridge
        var started: Double?
        bridge.onInputStart = { [unowned bridge] _ in
            started = bridge.now()
            bridge.silent.externalOutput = nil
        }
        bridge.onSleep = { [unowned fixture, unowned bridge] in
            guard let started, bridge.now() - started >= 0.08 else { return }
            let output = fixture.defaults.output
            fixture.voiceOutput = fault == .stillMedia ? nil : output
            if fault == .owner { fixture.owner = 3 }
            if fault == .worker { fixture.unexpectedWorkerOutput = true }
            if fault == .hidden { fixture.hiddenOutput = 12 }
            let pausedAgain = fault == .late && (0.15..<0.28).contains(bridge.now() - started)
            bridge.silent.externalOutput = pausedAgain ? nil : (fault == .output ? 12 : output)
        }
        let result = try fixture.segment(conversation: true) { Issue.record("Unsafe player return: \(fault)") }
        #expect(result.issue == .route && result.starts.isEmpty)
        #expect(bridge.sessions.count == 1 && bridge.sessions.first?.stops == 1)
        #expect(bridge.silent.sinks.allSatisfy { !$0.running })
    }
}

@Test func t60SharedSwitchRejectsStalledOutputsAndRouteChanges() throws {
    enum Fault: CaseIterable { case firstStall, secondStall, routeChange, slowStart }
    for conversation in [false, true] {
        for fault in Fault.allCases {
            let fixture = ConversationSwitchFixture()
            try fixture.switchFrom(conversation: !conversation)
            var starts = 0
            fixture.bridge.onSinkStart = { _ in
                starts += 1
                switch fault {
                case .firstStall where starts == 1, .secondStall where starts == 2:
                    fixture.bridge.silent.stale = true
                case .routeChange where starts == 1:
                    fixture.defaults = .init(input: 10, output: 91, systemOutput: 12)
                default: break
                }
            }
            if fault == .slowStart { fixture.bridge.silent.slowStart = true }
            var routed = false
            let result = try fixture.segment(conversation: conversation) { routed = true }
            #expect(!routed && result.issue != nil)
            #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
            #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
        }
    }
}

@Test func t60SharedSwitchStopsDuringOutputWarmup() throws {
    let fixture = ConversationSwitchFixture()
    try fixture.switchFrom(conversation: false)
    var stopped = false
    fixture.bridge.onSinkStart = { _ in stopped = true }
    fixture.bridge.inputCheck = { _ in
        if stopped { throw IndependentCapture.Problem.cancelled }
    }
    do {
        _ = try fixture.segment(conversation: true) { Issue.record("Unexpected handoff after stop") }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
}
