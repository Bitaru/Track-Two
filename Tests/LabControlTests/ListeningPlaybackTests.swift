import ConversationCore
import Foundation
import Testing

@testable import LabControl

private final class PlaybackExercise: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let ticks = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var values: [ListeningMix] = []
    private var events: [String] = []

    func record(_ mix: ListeningMix) { lock.withLock { values.append(mix) } }
    func record(_ event: String) { lock.withLock { events.append(event) } }
    func snapshot() -> ([ListeningMix], [String]) { lock.withLock { (values, events) } }
}

private enum PlaybackExerciseError: Error { case expected }

private extension ListeningPlayback.Handoff {
    func waitForResult(timeout: DispatchTime) -> Bool {
        while DispatchTime.now() < timeout {
            if result() != nil { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return false
    }
}

@Test @MainActor func t60PlaybackHandoffKeepsMonitoringWhileUIIsUnavailable() throws {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .denied)
    let handoff = ListeningPlayback.Handoff<Int>(mix: model.mix)
    let exercise = PlaybackExercise()
    model.playbackChanged = { mix, stopped in handoff.publish(mix: mix, stopped: stopped) }
    handoff.launch { state in
        state.markStarted(conversation: false, duration: .trial)
        exercise.ready.signal()
        exercise.proceed.wait()
        for _ in 0..<4 { exercise.record(state.mix()) }
        exercise.ticks.signal()
        exercise.finish.wait()
        if state.stopped() { exercise.record("stop") }
        exercise.record("cleanup")
        return 42
    }
    #expect(exercise.ready.wait(timeout: .now() + 2) == .success)
    #expect(handoff.takeStarted() == false)
    #expect(handoff.takeStarted() == nil)
    let originalB = model.mix.movieB
    model.setMovieA(0.2)
    exercise.proceed.signal()
    // The main thread does not pump UI events while the audio thread performs its ticks.
    #expect(exercise.ticks.wait(timeout: .now() + 2) == .success)
    let (mixes, events) = exercise.snapshot()
    #expect(mixes.count == 4)
    #expect(mixes.allSatisfy { $0.movieA == 0.2 && $0.movieB == originalB })
    #expect(events.isEmpty)
    #expect(handoff.result().map { _ in true } == nil)
    model.stop()
    exercise.finish.signal()
    #expect(handoff.waitForResult(timeout: .now() + 2))
    #expect(try handoff.result()?.get() == 42)
    #expect(exercise.snapshot().1 == ["stop", "cleanup"])
}

@Test func t60PlaybackHandoffPublishesErrorOnlyAfterCleanup() {
    let handoff = ListeningPlayback.Handoff<Int>(mix: ListeningMix())
    let exercise = PlaybackExercise()
    handoff.launch { _ in
        defer { exercise.record("cleanup") }
        exercise.ready.signal()
        exercise.proceed.wait()
        throw PlaybackExerciseError.expected
    }
    #expect(exercise.ready.wait(timeout: .now() + 2) == .success)
    #expect(handoff.result().map { _ in true } == nil)
    exercise.proceed.signal()
    #expect(handoff.waitForResult(timeout: .now() + 2))
    guard case .failure(let error) = handoff.result() else {
        Issue.record("Expected the control error")
        return
    }
    #expect(error is PlaybackExerciseError)
    #expect(exercise.snapshot().1 == ["cleanup"])
}
