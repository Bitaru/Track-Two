import ConversationCore
import Foundation

struct HandoffEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let report: MicrophoneHandoff.Report
    let finding: MicrophoneHandoff.Finding

    init(store: RunStore, report: MicrophoneHandoff.Report) {
        runID = store.request.runID
        requestHash = store.manifest.requestHash
        self.report = report
        finding = report.finding
    }

    var outcome: RunOutcome {
        switch finding {
        case .completed: .passed
        case .silent: .pending
        case .noFrames: .failed
        }
    }

    func validate(store: RunStore, result: RunResult) throws {
        let turns = report.turns
        guard !report.synthetic, runID == store.request.runID, requestHash == store.manifest.requestHash,
              result.outcome == outcome, finding == report.finding, !turns.isEmpty,
              turns.map(\.role).elementsEqual(MicrophoneHandoff.order.prefix(turns.count)),
              finding != .completed || turns.count == MicrophoneHandoff.order.count,
              turns.dropLast().allSatisfy({ $0.input.nonzeroSamples > 0 }) else {
            throw RunContractError.invalidIdentity
        }
        for turn in turns {
            let input = turn.input
            guard (3..<8).contains(turn.guardSeconds), turn.idleObservedSeconds >= 0,
                  turn.guardSeconds - turn.idleObservedSeconds >= 0.5,
                  (input.frames > 0) == (input.firstFramesSeconds != nil),
                  (input.nonzeroSamples > 0) == (input.firstSignalSeconds != nil),
                  input.frames > 0 || input.nonzeroSamples == 0,
                  (input.firstFramesSeconds ?? 0) >= 0,
                  (input.firstSignalSeconds ?? .infinity) >= (input.firstFramesSeconds ?? 0) else {
                throw RunContractError.invalidIdentity
            }
        }
    }
}

enum HandoffCapture {
    static func run(first: String, second: String, duration: Double, adapter: any IndependentAdapter,
                    isolation: RouteIsolation, event: (String, String) throws -> Void,
                    cancelled: () -> Bool) throws -> MicrophoneHandoff.Report {
        guard !first.isEmpty, !second.isEmpty, first != second else { throw RunContractError.invalidIdentity }
        return try MicrophoneHandoff.measure(synthetic: !(adapter is IndependentLiveAdapter), waitForIdle: {
            try isolation.wait(now: adapter.now, sleep: adapter.sleep, cancelled: cancelled, event: event)
        }, capture: { role in
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            try event("turn", "Speak near microphone \(role.rawValue.uppercased()).")
            let uid = role == .first ? first : second
            let start = adapter.now()
            let session = try adapter.makeSession(uid: uid)
            var stopped = false
            defer { if !stopped { session.stop() } }
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            try session.start()
            let end = adapter.now() + duration
            var firstFrames: Double?
            var firstSignal: Double?
            var latest: IndependentCaptureReport?
            var lastProgress = start
            var nextHeartbeat = start + 0.5
            while true {
                if cancelled() { throw IndependentCapture.Problem.cancelled }
                try session.check()
                let time = adapter.now()
                let current = session.report(uid: uid, elapsed: time - start)
                try DualCapture.validate(current, uid: uid)
                if let latest {
                    let window = try DualCapture.delta(latest, current)
                    if window.frames > 0 { lastProgress = time }
                    if firstFrames != nil && time - lastProgress >= 0.5 {
                        throw IndependentCapture.Problem.unavailable("Capture stopped delivering frames")
                    }
                } else { lastProgress = time }
                latest = current
                if current.frames > 0 && firstFrames == nil { firstFrames = time - start }
                if current.nonzeroSamples > 0 && firstSignal == nil { firstSignal = time - start }
                if time >= end { break }
                if time >= nextHeartbeat {
                    try event("progress", "Measuring microphone \(role.rawValue.uppercased()).")
                    nextHeartbeat = time + 0.5
                }
                adapter.sleep(min(firstSignal == nil ? 0.05 : 0.25, end - time))
            }
            session.stop()
            stopped = true
            try session.check()
            guard let latest else { throw RunContractError.incompleteResult }
            try event("stopped", "\(role.rawValue): \(latest.frames) frames, \(latest.nonzeroSamples) nonzero samples.")
            return MicrophoneHandoff.Observation(frames: latest.frames, nonzeroSamples: latest.nonzeroSamples,
                                                  firstFramesSeconds: firstFrames, firstSignalSeconds: firstSignal)
        })
    }
}
