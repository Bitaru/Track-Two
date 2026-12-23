import AVFoundation
import AudioToolbox
import Foundation

public struct IndependentCaptureReport: Codable, Sendable {
    public let requestedUID: String
    public let resolvedUniqueID: String
    public let resolvedName: String
    public let backend: String
    public let sampleBuffers: UInt64
    public let frames: UInt64
    public let zeroSamples: UInt64
    public let nonzeroSamples: UInt64
    public let rms: Double
    public let peak: Double
    public let observedFormat: String?
    public let completedSeconds: Double
    public let disposition: String
    public let limitations: [String]
}

public enum IndependentCapture {
    public enum Problem: Error {
        case cancelled
        case unavailable(String)
        case unsupportedFormat(String)
    }

    public static func run(
        uid: String, duration: Double, onProgress: () throws -> Void,
        cancelled: () -> Bool
    ) throws -> IndependentCaptureReport {
        try run(
            uid: uid, duration: duration, adapter: IndependentLiveAdapter(),
            onProgress: onProgress, cancelled: cancelled)
    }

    static func run(
        uid: String, duration: Double, adapter: any IndependentAdapter,
        onProgress: () throws -> Void, cancelled: () -> Bool
    ) throws -> IndependentCaptureReport {
        guard duration.isFinite, (1...30).contains(duration) else {
            throw Problem.unavailable("Duration must be between 1 and 30 seconds")
        }
        if cancelled() { throw Problem.cancelled }
        let session = try adapter.makeSession(uid: uid)
        defer { session.stop() }
        try session.start()
        let start = adapter.now()
        var nextProgress = start + 0.25
        while true {
            if cancelled() { throw Problem.cancelled }
            try session.check()
            let now = adapter.now()
            if now >= start + duration { break }
            if now >= nextProgress {
                try onProgress()
                nextProgress = now + 0.25
            }
            adapter.sleep(min(0.05, start + duration - now))
        }
        session.stop()
        try session.check()
        return session.report(uid: uid, elapsed: max(0, adapter.now() - start))
    }
}

// The adapter boundary also permits deterministic lifecycle tests without hardware.
protocol IndependentSession: AnyObject {
    func start() throws
    func stop()
    func check() throws
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport
}
// Only live identity capture opts into a bounded startup format boundary.
protocol IndependentIdentityStartup: AnyObject {
    func beginIdentityStartup()
    func freezeIdentityStartup(uid: String, elapsed: Double) throws -> IndependentCaptureReport
}
protocol SettlingInputSession: IndependentIdentityStartup {
    var formatIssue: CaptureFormatIssue? { get }
    func pollStartup(uid: String, elapsed: Double, due: Bool) throws -> StartupInputSample
}
struct StartupInputSample {
    let report: IndependentCaptureReport
    let generation: UInt64
    let frozen: Bool
}
protocol IndependentAdapter {
    func makeSession(uid: String) throws -> any IndependentSession
    func now() -> Double
    func sleep(_ seconds: Double)
}

struct IndependentLiveAdapter: IndependentAdapter {
    func makeSession(uid: String) throws -> any IndependentSession {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone, .externalUnknown],
            mediaType: .audio, position: .unspecified
        ).devices
        guard let device = devices.first(where: { $0.uniqueID == uid }) else {
            let candidates = devices.map { "\($0.localizedName) [\($0.uniqueID)]" }.joined(separator: ", ")
            throw IndependentCapture.Problem.unavailable(
                "No AVFoundation device has UID \(uid). Candidates: \(candidates)")
        }
        return try IndependentLiveSession(device: device)
    }
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func sleep(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}

private final class IndependentLiveSession: IndependentSession, SettlingInputSession, VoiceInput {
    private let session: AVCaptureSession
    private let output: AVCaptureAudioDataOutput
    private let state: IndependentCaptureState
    private let queue = DispatchQueue(label: "intercom.independent-capture.audio")
    private let device: AVCaptureDevice
    private var observer: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    private var stopped = false

    private static func makeState(
        device: AVCaptureDevice, session: AVCaptureSession, output: AVCaptureAudioDataOutput
    ) throws -> IndependentCaptureState {
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) } catch {
            throw IndependentCapture.Problem.unavailable("Cannot create audio input: \(error)")
        }
        guard session.canAddInput(input) else {
            throw IndependentCapture.Problem.unavailable("Cannot add selected audio input")
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw IndependentCapture.Problem.unavailable("Cannot add audio data output")
        }
        session.addOutput(output)
        let ports = input.ports
        guard device.isConnected, ports.count == 1, let connection = output.connection(with: .audio) else {
            throw IndependentCapture.Problem.unavailable("Selected audio input binding is ambiguous or disconnected")
        }
        let connectionPorts = connection.inputPorts
        guard connectionPorts.count == 1, connectionPorts[0] === ports[0] else {
            throw IndependentCapture.Problem.unavailable("Selected audio input binding is ambiguous or disconnected")
        }
        return IndependentCaptureState(
            input: input, device: device, port: ports[0], connection: connection, session: session)
    }

    init(device: AVCaptureDevice) throws {
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        let state = try Self.makeState(device: device, session: session, output: output)
        let disconnectObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasDisconnected, object: device, queue: nil
        ) { _ in
            state.fail(.unavailable("Selected audio device disconnected"))
        }
        if !device.isConnected {
            state.fail(.unavailable("Selected audio device disconnected"))
        }
        if let failure = state.snapshot().1 {
            NotificationCenter.default.removeObserver(disconnectObserver)
            throw failure
        }
        self.device = device
        self.session = session
        self.output = output
        self.state = state
        self.disconnectObserver = disconnectObserver
        output.setSampleBufferDelegate(state, queue: queue)
        observer = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session, queue: nil
        ) { notification in
            let detail =
                notification.userInfo?[AVCaptureSessionErrorKey].map { String(describing: $0) }
                ?? "Unknown session runtime error"
            state.fail(.unavailable(detail))
        }
    }
    deinit { stop() }

    func start() throws {
        if !device.isConnected { state.fail(.unavailable("Selected audio device disconnected")) }
        if let failure = state.snapshot().1 { throw failure }
        guard !stopped else { throw IndependentCapture.Problem.unavailable("AVCaptureSession has stopped") }
        session.startRunning()
        try check()
        guard session.isRunning else { throw IndependentCapture.Problem.unavailable("AVCaptureSession did not start") }
    }
    func attachVoice(_ lane: VoiceLane) throws {
        try check()
        guard !stopped, session.isRunning else {
            throw IndependentCapture.Problem.unavailable("Voice input session is not running")
        }
        try queue.sync { try state.attachVoice(lane) }
    }
    func stop() {
        state.invalidate()
        guard !stopped else { return }
        stopped = true
        session.stopRunning()
        output.setSampleBufferDelegate(nil, queue: nil)
        queue.sync {}
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if let disconnectObserver {
            NotificationCenter.default.removeObserver(disconnectObserver)
            self.disconnectObserver = nil
        }
    }
    func check() throws {
        if let failure = state.snapshot().1 { throw failure }
        if !stopped && !session.isRunning {
            let problem = IndependentCapture.Problem.unavailable("AVCaptureSession stopped unexpectedly")
            state.fail(problem)
            throw problem
        }
        if !stopped {
            let devices = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInMicrophone, .externalUnknown],
                mediaType: .audio, position: .unspecified
            ).devices
            guard device.isConnected, devices.contains(where: { $0 === device }) else {
                let problem = IndependentCapture.Problem.unavailable("Selected audio device disappeared")
                state.fail(problem)
                throw problem
            }
        }
    }
    var formatIssue: CaptureFormatIssue? { state.formatIssue }
    func beginIdentityStartup() {
        state.beginIdentityStartup()
    }
    func pollStartup(uid: String, elapsed: Double, due: Bool) throws -> StartupInputSample {
        let (snapshot, frozen) = try state.pollStartup(due: due)
        return StartupInputSample(
            report: makeReport(uid: uid, elapsed: elapsed, snapshot: snapshot),
            generation: snapshot.formatGeneration, frozen: frozen)
    }
    func freezeIdentityStartup(uid: String, elapsed: Double) throws -> IndependentCaptureReport {
        try makeReport(uid: uid, elapsed: elapsed, snapshot: state.freezeIdentityStartup())
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        makeReport(uid: uid, elapsed: elapsed, snapshot: state.snapshot().0)
    }
    private func makeReport(
        uid: String, elapsed: Double, snapshot: IndependentAccumulator
    ) -> IndependentCaptureReport {
        return IndependentCaptureReport(
            requestedUID: uid, resolvedUniqueID: device.uniqueID,
            resolvedName: device.localizedName, backend: "AVFoundation", sampleBuffers: snapshot.buffers,
            frames: snapshot.frames, zeroSamples: snapshot.zeros, nonzeroSamples: snapshot.nonzeros, rms: snapshot.rms,
            peak: snapshot.peak, observedFormat: snapshot.format, completedSeconds: elapsed,
            disposition: "inconclusive",
            limitations: [
                "Samples were discarded; metrics do not establish physical microphone independence "
                    + "or signal provenance."
            ])
    }
}
