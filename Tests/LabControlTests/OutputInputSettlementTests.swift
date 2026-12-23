import Testing

@testable import LabControl

private final class SettlementSession: IndependentSession, SettlingInputSession {
    var generation: UInt64 = 1
    var frames: UInt64 = 0
    var nonzero: UInt64 = 0
    var frozen = false
    var advanceOnPoll = false
    var formatIssue: CaptureFormatIssue?
    var dueValues: [Bool] = []

    func start() throws {}
    func stop() {}
    func check() throws {}
    func beginIdentityStartup() {}
    func freezeIdentityStartup(uid: String, elapsed: Double) throws -> IndependentCaptureReport {
        report(uid: uid, elapsed: elapsed)
    }
    func pollStartup(uid: String, elapsed: Double, due: Bool) throws -> StartupInputSample {
        dueValues.append(due)
        if advanceOnPoll && due {
            frames += 10
            nonzero += 1
        }
        return StartupInputSample(report: report(uid: uid, elapsed: elapsed), generation: generation, frozen: frozen)
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        IndependentCaptureReport(
            requestedUID: uid, resolvedUniqueID: uid, resolvedName: uid, backend: "test",
            sampleBuffers: frames == 0 ? 0 : max(1, frames / 10), frames: frames, zeroSamples: frames - nonzero,
            nonzeroSamples: nonzero, rms: 0, peak: 0, observedFormat: frames == 0 ? nil : "format",
            completedSeconds: elapsed, disposition: "captured", limitations: [])
    }
}

private struct SettlementAdapter: IndependentAdapter {
    let session: SettlementSession
    func makeSession(uid: String) throws -> any IndependentSession { session }
    func now() -> Double { 0 }
    func sleep(_ seconds: Double) {}
}

@Test func t40FormatGenerationReplacesProvisionalCounts() throws {
    let session = SettlementSession()
    let inputs = OutputInputs(settling: true)
    inputs.begin(.inputB)
    try inputs.prepare(first: false, uid: "b", adapter: SettlementAdapter(session: session))
    try inputs.start(first: false)
    session.frames = 10
    session.nonzero = 2
    try inputs.sampleB(requireProgress: true)
    session.generation = 2
    session.frames = 4
    session.nonzero = 0
    try inputs.sampleB(requireProgress: false)
    session.generation = 3
    try inputs.sampleB(requireProgress: false)
    #expect(!inputs.hasStageSignal && !inputs.hasSettledInputs)
    #expect(throws: (any Error).self) { try inputs.requireSettledInputs() }
    #expect(inputs.failure?.reason == .noSignal)
    #expect(inputs.failure?.bInput.frames == 4 && inputs.failure?.bInput.nonzeroSamples == 0)
    #expect(session.dueValues == [true, false, false])
}

@Test func t40FormatUnstableCannotPassBoundary() throws {
    let session = SettlementSession()
    let inputs = OutputInputs(settling: true)
    inputs.begin(.inputB)
    try inputs.prepare(first: false, uid: "b", adapter: SettlementAdapter(session: session))
    try inputs.start(first: false)
    session.frames = 10
    session.nonzero = 2
    try inputs.sampleB(requireProgress: true)
    #expect(throws: (any Error).self) { try inputs.requireSettledInputs() }
    #expect(inputs.failure?.reason == .formatChanged && inputs.failure?.formatIssue == .unstable)
}

@Test func t40FormatRejectsCounterRegressionWithinGeneration() throws {
    let session = SettlementSession()
    let inputs = OutputInputs(settling: true)
    inputs.begin(.inputB)
    try inputs.prepare(first: false, uid: "b", adapter: SettlementAdapter(session: session))
    try inputs.start(first: false)
    session.frames = 10
    session.nonzero = 2
    try inputs.sampleB(requireProgress: true)
    session.frames = 4
    #expect(throws: (any Error).self) { try inputs.sampleB(requireProgress: true) }
    #expect(inputs.failure?.reason == .invalidCounters && inputs.failure?.bInput.frames == 10)
}

@Test func t40FormatDeadlineStopsBeforeOutput() throws {
    let fixture = BridgeFixture()
    let session = SettlementSession()
    session.advanceOnPoll = true
    var transport = try fixture.transport()
    transport.inputAdapter = SettlementAdapter(session: session)
    let result = try transport.runRecovery(
        event: { _, _ in }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .format)
    #expect(result.inputFailure?.reason == .formatChanged)
    #expect(result.inputFailure?.formatIssue == .unstable)
    #expect((result.inputFailure?.bInput.frames ?? 0) > 0)
    #expect(fixture.silent.sinks.isEmpty && result.starts.isEmpty)
}
