import AudioToolbox
import Foundation

@testable import LabControl

final class FormatWarmupFixture: IndependentAdapter {
    enum Pattern {
        case transition, churn, lateSignal, noFrames, noSignal, stall, unsupported, malformed
        case changedAfterLock, malformedAfterLock
    }

    let bridge = BridgeFixture()
    let pattern: Pattern
    private(set) var sessions: [FormatWarmupSession] = []
    var observedBeforeLock = false
    var transitionObserved = false
    var transitionTime: Double?
    var transitionFrames: UInt64?
    var bFrozenWhenAStarted = false

    init(_ pattern: Pattern = .transition) {
        self.pattern = pattern
        bridge.onSleep = { [weak self] in self?.pump() }
    }

    func transport() throws -> OutputTransport {
        var transport = try bridge.transport()
        transport.inputAdapter = self
        return transport
    }

    func makeSession(uid: String) throws -> any IndependentSession {
        let session = FormatWarmupSession(base: try bridge.makeSession(uid: uid), uid: uid, fixture: self)
        sessions.append(session)
        return session
    }

    func now() -> Double { bridge.now() }
    func sleep(_ seconds: Double) { bridge.sleep(seconds) }

    private func pump() {
        for session in sessions where session.running {
            let elapsed = now() - session.started
            let attached = bridge.sessions.contains { $0.lane != nil }
            if !session.frozen && (!bridge.silent.sinks.isEmpty || attached) {
                // B's output may already run while A settles.
                if session.uid == SimulatedAdapter.secondUID { observedBeforeLock = true }
            }
            if session.uid == SimulatedAdapter.secondUID && session.initialBuffers == 0 && pattern != .noFrames {
                for _ in 0..<6 { session.ingest(value: 0, rate: 24_000) }
                session.initialBuffers = 6
                continue
            }
            if session.uid == SimulatedAdapter.firstUID {
                session.ingest(value: 0.25, rate: 48_000)
                continue
            }
            pumpB(session, elapsed: elapsed)
        }
    }

    private func pumpB(_ session: FormatWarmupSession, elapsed: Double) {
        switch pattern {
        case .transition:
            pumpTransition(session, elapsed: elapsed)
        case .churn:
            pumpChurn(session, elapsed: elapsed)
        case .lateSignal:
            pumpLateSignal(session, elapsed: elapsed)
        case .noFrames:
            return
        case .noSignal:
            session.ingest(value: 0, rate: 48_000)
        case .stall:
            pumpStall(session, elapsed: elapsed)
        case .unsupported:
            session.ingest(value: 0.25, rate: 48_000, unsupported: true)
        case .malformed:
            session.ingest(value: 0.25, rate: 48_000, malformed: true)
        case .changedAfterLock:
            session.ingest(value: 0.25, rate: 48_000, changedFlags: session.frozen)
        case .malformedAfterLock:
            session.ingest(value: 0.25, rate: 48_000, malformed: session.frozen)
        }
    }

    private func pumpStall(_ session: FormatWarmupSession, elapsed: Double) {
        if elapsed < 0.25 { session.ingest(value: 0.25, rate: 48_000) }
    }

    private func pumpChurn(_ session: FormatWarmupSession, elapsed: Double) {
        session.ingest(value: 0.25, rate: Int(elapsed / 0.1) % 2 == 0 ? 24_000 : 48_000)
    }

    private func pumpLateSignal(_ session: FormatWarmupSession, elapsed: Double) {
        session.ingest(value: elapsed >= 2.95 ? 0.25 : 0, rate: elapsed >= 2.95 ? 48_000 : 24_000)
    }

    private func pumpTransition(_ session: FormatWarmupSession, elapsed: Double) {
        guard elapsed >= 0.32 else { return }
        session.ingest(value: 0.25, rate: 48_000)
        if session.tap.accumulator.formatGeneration == 2 && !transitionObserved {
            transitionObserved = true
            transitionTime = elapsed
            transitionFrames = session.tap.accumulator.frames
        }
    }

    func clear() { bridge.onSleep = {} }
}

final class FormatWarmupSession: IndependentSession, SettlingInputSession, VoiceInput {
    let base: any IndependentSession
    let uid: String
    unowned let fixture: FormatWarmupFixture
    var tap = VoiceInputTap()
    var running = false
    var started = 0.0
    var initialBuffers = 0
    var frozen = false
    var failure: (any Error)?
    var acceptedAtAttach: UInt64?
    var frozenAtAttach = false
    struct Poll {
        let elapsed: Double
        let generation: UInt64
        let frames: UInt64
        let due: Bool
        let frozen: Bool
    }
    var polls: [Poll] = []
    var formatIssue: CaptureFormatIssue? { tap.accumulator.formatIssue }

    init(base: any IndependentSession, uid: String, fixture: FormatWarmupFixture) {
        self.base = base
        self.uid = uid
        self.fixture = fixture
    }

    func start() throws {
        try base.start()
        running = true
        started = fixture.now()
        if uid == SimulatedAdapter.firstUID {
            fixture.bFrozenWhenAStarted = fixture.sessions.first {
                $0.uid == SimulatedAdapter.secondUID
            }?.frozen == true
        }
    }
    func stop() { running = false; base.stop() }
    func check() throws {
        if let failure { throw failure }
        try base.check()
    }
    func beginIdentityStartup() { tap.beginStartup() }
    func freezeIdentityStartup(uid: String, elapsed: Double) throws -> IndependentCaptureReport {
        _ = try tap.freezeStartup()
        return report(uid: uid, elapsed: elapsed)
    }
    func pollStartup(uid: String, elapsed: Double, due: Bool) throws -> StartupInputSample {
        try check()
        let locked = tap.pollStartup(due: due)
        frozen = locked
        let accumulator = tap.accumulator
        polls.append(.init(elapsed: elapsed, generation: accumulator.formatGeneration,
                           frames: accumulator.frames, due: due, frozen: locked))
        return .init(
            report: report(uid: uid, elapsed: elapsed),
            generation: accumulator.formatGeneration, frozen: locked)
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        let value = tap.accumulator
        return .init(
            requestedUID: uid, resolvedUniqueID: self.uid, resolvedName: "synthetic", backend: "synthetic",
            sampleBuffers: value.buffers, frames: value.frames, zeroSamples: value.zeros,
            nonzeroSamples: value.nonzeros, rms: value.rms, peak: value.peak, observedFormat: value.format,
            completedSeconds: elapsed, disposition: "inconclusive", limitations: [])
    }
    func attachVoice(_ lane: VoiceLane) throws {
        acceptedAtAttach = lane.snapshot().acceptedFrames
        frozenAtAttach = frozen
        try tap.attach(lane)
    }

    func ingest(
        value: Float, rate: Double, unsupported: Bool = false, malformed: Bool = false,
        changedFlags: Bool = false
    ) {
        guard failure == nil else { return }
        var samples = [Float](repeating: value, count: 480)
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(list.unsafeMutablePointer) }
        let description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat
                | (changedFlags ? kAudioFormatFlagIsNonMixable : 0),
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: unsupported ? 2 : 1, mBitsPerChannel: 32, mReserved: 0)
        do {
            try samples.withUnsafeMutableBytes { bytes in
                list[0] = AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(malformed ? 4 : bytes.count), mData: bytes.baseAddress)
                try tap.ingest(list, frames: 480, description: description)
            }
        } catch { failure = error }
    }
}
