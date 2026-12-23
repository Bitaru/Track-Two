import Testing
@testable import LabControl

private func counters(_ value: UInt64, generation: UInt64 = 1, failures: UInt64 = 0) -> InputCounters {
    InputCounters(generation: generation, renders: value, frames: value * 100,
                  timestamp: value * 1000, renderFailures: failures)
}

@Test func stalledInputFailsWhileOtherAdvances() {
    var evaluation = TransportEvaluator(required: 60)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    for tick in 1...4 {
        evaluation.observe(participantA: counters(0), participantB: counters(UInt64(tick)), at: Double(tick))
    }
    #expect(evaluation.failure == .stalled)
    #expect(!evaluation.passed)
}

@Test func sequentialActivityDoesNotProveOverlap() {
    var evaluation = TransportEvaluator(required: 60)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    for tick in 1...4 {
        evaluation.observe(participantA: counters(UInt64(tick)), participantB: counters(0), at: Double(tick))
    }
    evaluation.observe(participantA: counters(4), participantB: counters(1), at: 5)
    #expect(evaluation.failure == .stalled)
    #expect(!evaluation.passed)
}

@Test func quietInputAndInsufficientOverlap() {
    var evaluation = TransportEvaluator(required: 60)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    for tick in 1...60 {
        evaluation.observe(participantA: counters(UInt64(tick)), participantB: counters(UInt64(tick)), at: Double(tick))
    }
    #expect(!evaluation.passed)
    evaluation.observe(participantA: counters(61), participantB: counters(61), at: 61)
    #expect(evaluation.passed)
}

@Test func freshnessIsIndependentOfStartOrder() {
    for reverse in [false, true] {
        var evaluation = TransportEvaluator(required: 1)
        evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
        evaluation.observe(participantA: counters(reverse ? 0 : 1), participantB: counters(reverse ? 1 : 0), at: 1)
        #expect(evaluation.overlapStart == nil)
        evaluation.observe(participantA: counters(reverse ? 1 : 2), participantB: counters(reverse ? 2 : 1), at: 2)
        #expect(evaluation.overlapStart == 2)
        evaluation.observe(participantA: counters(3), participantB: counters(3), at: 3)
        #expect(evaluation.passed)
    }
}

@Test func resumingAfterLivenessDeadlineFails() {
    var evaluation = TransportEvaluator(required: 60)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    evaluation.observe(participantA: counters(1), participantB: counters(1), at: 1)
    for tick in 2...4 {
        evaluation.observe(participantA: counters(1), participantB: counters(UInt64(tick)), at: Double(tick))
    }
    #expect(evaluation.failure == nil)
    evaluation.observe(participantA: counters(2), participantB: counters(5), at: 4.25)
    #expect(evaluation.failure == .stalled)
    #expect(!evaluation.passed)
}

@Test func callbackGapDetectsStallBetweenPolls() {
    var evaluation = TransportEvaluator(required: 1, hostTicksPerSecond: 1000)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    evaluation.observe(participantA: counters(1), participantB: counters(1), at: 1)
    var resumed = counters(2)
    resumed.maxCallbackGap = 3001
    evaluation.observe(participantA: resumed, participantB: counters(2), at: 3.5)
    #expect(evaluation.failure == .stalled)
    #expect(!evaluation.passed)
}

@Test func startupCountersDoNotEstablishOverlap() {
    var evaluation = TransportEvaluator(required: 1, hostTicksPerSecond: 1000)
    evaluation.observe(participantA: counters(5), participantB: counters(5), at: 0)
    #expect(evaluation.overlapStart == nil)
    #expect(!evaluation.passed)
    evaluation.observe(participantA: counters(6), participantB: counters(6), at: 1)
    #expect(evaluation.overlapStart == 1)
    #expect(!evaluation.passed)
    evaluation.observe(participantA: counters(7), participantB: counters(7), at: 2)
    #expect(evaluation.passed)
}

@Test func boundedCallbackGapAndQuietContinuousInputPass() {
    var evaluation = TransportEvaluator(required: 2, hostTicksPerSecond: 1000)
    evaluation.observe(participantA: counters(0), participantB: counters(0), at: 0)
    for tick in 1...3 {
        var quiet = counters(UInt64(tick))
        quiet.maxCallbackGap = 3000
        evaluation.observe(participantA: quiet, participantB: quiet, at: Double(tick))
    }
    #expect(evaluation.failure == nil)
    #expect(evaluation.passed)
}

@Test func generationAndRenderErrorsInvalidateWindow() {
    var generation = TransportEvaluator(required: 60)
    generation.observe(participantA: counters(1), participantB: counters(1), at: 0)
    generation.observe(participantA: counters(2, generation: 2), participantB: counters(2), at: 1)
    #expect(generation.failure == .generationChanged)
    var render = TransportEvaluator(required: 60)
    render.observe(participantA: counters(1), participantB: counters(1), at: 0)
    render.observe(participantA: counters(2, failures: 1), participantB: counters(2), at: 1)
    #expect(render.failure == .renderFailed)
}
