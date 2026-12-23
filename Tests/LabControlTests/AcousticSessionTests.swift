import ConversationCore
import Testing

@testable import LabControl

final class AcousticFixturePrompts: VoicePrompts {
    let fixture: BridgeFixture
    var approved = true
    var stopped = false
    var stopAtSlot: Int?
    var closeCount = 0
    var cues: [(VoiceCue, Double)] = []
    var audioAtPulse: [(Int, Int)] = []

    init(_ fixture: BridgeFixture) { self.fixture = fixture }
    func ready() -> Bool { approved }
    func cancelled() -> Bool { stopped }
    func response() -> VoiceAnswer? { nil }
    func close() { closeCount += 1 }
    func show(_ cue: VoiceCue) throws {
        cues.append((cue, fixture.now()))
        if case .acousticPulse(let slot) = cue {
            audioAtPulse.append((fixture.renderedA.count, fixture.renderedB.count))
            if slot == stopAtSlot { stopped = true }
        }
    }
}

func acousticFixtureRun(
    _ fixture: BridgeFixture, prompts: AcousticFixturePrompts, program: AcousticProgram
) throws -> VoiceMeasurement {
    try VoiceTrial.runBridge(
        duration: program.duration, prompts: prompts,
        callbacks: VoiceTrial.BridgeCallbacks(event: { _, _ in }, cancelled: { false }),
        dependencies: VoiceTrial.BridgeDependencies(
            now: fixture.now, sleep: fixture.sleep,
            outputs: { event, cancelled, body in
                try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
            }), command: program.command)
}

@Test func t50AcousticSessionBlocksAndCadence() throws {
    for direction in ["ab", "ba"] {
        for series in ["pilot", "measure"] {
            let program = try #require(AcousticProgram(direction: direction, series: series))
            let fixture = BridgeFixture()
            let prompts = AcousticFixturePrompts(fixture)
            let result = try acousticFixtureRun(fixture, prompts: prompts, program: program)
            #expect(result.issue == nil && result.preflight == nil && result.outputPreflight?.issue == nil)
            #expect(result.outputPreflight?.starts.map(\.destinationA) == [false, true])
            #expect(result.phases.map(\.acousticBlock) == [.muted, .normal, .shifted])
            #expect(result.phases.map(\.direction) == [.silent, program.direction, program.direction])
            #expect(result.phases.map(\.delayFrames) == [0, 0, 4_800])
            #expect(result.rounds.isEmpty && prompts.closeCount == 1)
            for (phase, block) in zip(result.phases, AcousticProgram.Block.allCases) {
                #expect(abs(phase.seconds - program.seconds(block)) < 0.25)
                let active = direction == "ab" ? phase.timingAToB : phase.timingBToA
                #expect((direction == "ab" ? phase.timingBToA : phase.timingAToB) == nil)
                if block == .muted {
                    #expect(active == nil)
                } else {
                    let timing = try #require(active)
                    #expect(timing.delayFrames == phase.delayFrames)
                    #expect(timing.matched > 0 && timing.captureToUnit.count == 0)
                }
            }
            let pulses = prompts.cues.filter {
                if case .acousticPulse = $0.0 { return true }
                return false
            }
            #expect(pulses.count == program.total)
            checkAcousticOutput(prompts, program: program)
            for (index, pulse) in pulses.enumerated() {
                #expect(pulse.0 == .acousticPulse(index + 1))
                #expect(abs(pulse.1 - (pulses[0].1 + Double(index) * 3)) < 0.25)
                let quiet = prompts.cues.first { $0.0 == .acousticQuiet && $0.1 > pulse.1 }
                #expect(quiet != nil && abs((quiet?.1 ?? 0) - pulse.1 - 0.6) < 0.1)
            }
            if let first = pulses.first, let quiet = prompts.cues.first(where: { $0.0 == .acousticQuiet }) {
                #expect(first.1 - quiet.1 >= 1.99)
            }
            #expect(fixture.sessions.allSatisfy { !$0.running && $0.lane?.snapshot().invalidated == true })
            #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

private func checkAcousticOutput(_ prompts: AcousticFixturePrompts, program: AcousticProgram) {
    guard prompts.audioAtPulse.count == program.total else { return }
    let mutedEnd = prompts.audioAtPulse[4]
    let normalEnd = prompts.audioAtPulse[4 + program.count(.normal)]
    #expect(mutedEnd.0 == 0 && mutedEnd.1 == 0)
    if program.direction == .aToB {
        #expect(normalEnd.0 == 0 && normalEnd.1 > 0)
        #expect(prompts.fixture.renderedB.count > normalEnd.1 && prompts.fixture.renderedA.isEmpty)
    } else {
        #expect(normalEnd.1 == 0 && normalEnd.0 > 0)
        #expect(prompts.fixture.renderedA.count > normalEnd.0 && prompts.fixture.renderedB.isEmpty)
    }
}

@Test func t50AcousticRejectsInvalidRequestBeforeOpening() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    let fixture = BridgeFixture()
    let prompts = AcousticFixturePrompts(fixture)
    let transport = VoiceTestTransport()
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    #expect(throws: RunContractError.self) {
        try session.run(
            transport: transport, command: program.command, duration: program.duration, targets: [.aToB])
    }
    #expect(transport.patch == nil)
    #expect(throws: RunContractError.self) {
        try VoiceTrial.runBridge(
            duration: program.duration - 1, prompts: prompts,
            callbacks: VoiceTrial.BridgeCallbacks(event: { _, _ in }, cancelled: { false }),
            dependencies: VoiceTrial.BridgeDependencies(
                now: fixture.now, sleep: fixture.sleep,
                outputs: { event, cancelled, body in
                    try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                }), command: program.command)
    }
    #expect(fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty && prompts.closeCount == 1)
}

@Test func t50AcousticCancellationCleansUp() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    let fixture = BridgeFixture()
    let prompts = AcousticFixturePrompts(fixture)
    prompts.stopAtSlot = 5
    #expect(throws: IndependentCapture.Problem.self) {
        try acousticFixtureRun(fixture, prompts: prompts, program: program)
    }
    #expect(prompts.closeCount == 1)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.lane?.snapshot().invalidated == true })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}
