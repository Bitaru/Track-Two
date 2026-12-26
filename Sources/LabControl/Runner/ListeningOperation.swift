import ConversationCore
import Foundation

private final class ListeningLoadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<ListeningClip, Error>?

    func set(_ result: Result<ListeningClip, Error>) {
        lock.lock()
        defer { lock.unlock() }
        value = result
    }

    func get() -> Result<ListeningClip, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct ListeningOperation {
    let store: RunStore
    let permission: PermissionSnapshot?

    private struct Evidence<Measurement: Encodable>: Encodable {
        let runID: String
        let requestHash: String
        let builtInSample: Bool
        let conversation: Bool
        let source: String?
        let approvedSeconds: Double
        let measurement: Measurement
    }

    enum Problem: Error, Equatable {
        case noConsent, denied, changedRoutes, promptTimeout, busy, missingClip, invalidDuration
        case conversationUnavailable
    }

    static func approve(
        _ choice: ListeningChoice?, microphoneAllowed: Bool, maximumDuration: ListeningDuration = .trial
    ) throws -> ListeningChoice {
        guard let choice else { throw Problem.noConsent }
        guard choice.duration.rawValue <= maximumDuration.rawValue,
              choice.source == .macAudio || choice.duration == .trial else { throw Problem.invalidDuration }
        guard !choice.conversation || microphoneAllowed else { throw Problem.denied }
        return choice
    }

    static func timelyChoice(
        _ choice: ListeningChoice?, now: TimeInterval, deadline: TimeInterval
    ) throws -> ListeningChoice? {
        guard now < deadline else { throw Problem.promptTimeout }
        return choice
    }

    static func supportsConversation(_ endpoints: [String: Endpoint]) -> Bool {
        HeadsetFamily.supportsConversation(endpoints["aOutput"]?.headsetFamily, endpoints["bOutput"]?.headsetFamily)
    }

    static func checkPermission(_ choice: ListeningChoice, status: () throws -> PermissionSnapshot) throws {
        if choice.conversation, try status().status != .authorized { throw Problem.denied }
    }

    static func begin<T>(
        _ choice: ListeningChoice?, microphoneAllowed: Bool, maximumDuration: ListeningDuration = .trial,
        idle: () throws -> Bool, run: (ListeningChoice) throws -> T
    ) throws -> T {
        let approved = try approve(choice, microphoneAllowed: microphoneAllowed, maximumDuration: maximumDuration)
        if approved.source == .macAudio, try !idle() { throw Problem.busy }
        return try run(approved)
    }

    static func outcome(_ measurement: MacAudioMeasurement, approved: ListeningDuration = .trial) -> RunOutcome {
        guard measurement.requestedSeconds == approved.rawValue else { return .failed }
        if measurement.silent && !measurement.preflight.synthetic && measurement.transportComplete {
            return .pending
        }
        return measurement.completed ? .passed : .failed
    }

    static func outcome(_ measurement: ListeningMeasurement) -> RunOutcome {
        measurement.completed && !measurement.preflight.synthetic && measurement.preflight.issue == nil
            && measurement.preflight.recovered && measurement.sourceFrames > 0
            && measurement.outputA?.sourceFrames == measurement.sourceFrames
            && measurement.outputB?.sourceFrames == measurement.sourceFrames ? .passed : .failed
    }

    func run(
        inventory: @escaping () throws -> [Endpoint], timedOut: @escaping () -> Bool,
        cancelled: @escaping () -> Bool, event: @escaping (String, String) throws -> Void,
        finish: @escaping (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let data = store.request.selectionJSON, let permission else { throw RunContractError.invalidIdentity }
        guard let maximumDuration = ListeningDuration(rawValue: store.request.durationSeconds) else {
            return try finish(.invalid, "The listening duration limit is invalid.")
        }
        if let start = store.request.trackTwoStart {
            guard start.isValid else { return try finish(.invalid, "Invalid listening request.") }
            if start.conversation && permission.status != .authorized {
                return try finish(.pending, ListeningSelection.Feedback.microphonePermission)
            }
        }
        let selection: Selection
        let endpoints: [String: Endpoint]
        let devices: [Endpoint]
        do {
            selection = try JSONDecoder().decode(Selection.self, from: data)
            try AACPDiagnostic.validate(selection)
            devices = try inventory()
            endpoints = try selection.resolve(in: devices)
            _ = try SilentRoutes.validateSelection(endpoints)
        } catch Selection.Problem.unavailable {
            return try finish(.pending, ListeningSelection.Feedback.reconnect)
        } catch {
            return try finish(.invalid, "Invalid selected endpoints.")
        }
        let pairs = ListeningSelection.eligible(devices)
        guard let first = pairs.first(where: { $0.input.uid == selection.participantA.inputUID }),
              let second = pairs.first(where: { $0.input.uid == selection.participantB.inputUID }) else {
            return try finish(.invalid, "Selected output names are unavailable.")
        }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired.") }
        if cancelled() { return try finish(.cancelled, "Cancelled.") }
        let supportsConversation = Self.supportsConversation(endpoints)
        if store.request.trackTwoStart?.conversation == true && !supportsConversation {
            return try finish(.pending, ListeningSelection.Feedback.conversationUnavailable)
        }
        let panel: ListeningPanel
        do {
            panel = try ListeningPanel(nameA: ListeningSetup.label(for: first, among: pairs),
                                       nameB: ListeningSetup.label(for: second, among: pairs),
                                       microphoneStatus: permission.status, maximumDuration: maximumDuration,
                                       supportsConversation: supportsConversation, store: store)
        } catch {
            return try finish(.error, "The listening panel could not open.")
        }
        defer { panel.close() }
        return try perform(selection: selection, endpoints: endpoints, panel: panel,
                           context: Context(inventory: inventory, timedOut: timedOut, cancelled: cancelled,
                                            event: event, finish: finish, maximumDuration: maximumDuration))
    }

    private struct Context {
        let inventory: () throws -> [Endpoint]
        let timedOut: () -> Bool
        let cancelled: () -> Bool
        let event: (String, String) throws -> Void
        let finish: (RunOutcome, String) throws -> Int32
        let maximumDuration: ListeningDuration
    }

    private func perform(
        selection: Selection, endpoints: [String: Endpoint], panel: ListeningPanel, context: Context
    ) throws -> Int32 {
        let result: (RunOutcome, String)
        do {
            var readiness = ListeningReadiness()
            let choice: ListeningChoice
            if store.request.trackTwoStart != nil {
                guard !stopped(panel, context), let approved = panel.choice() else {
                    throw IndependentCapture.Problem.cancelled
                }
                choice = try Self.approve(approved, microphoneAllowed: panel.microphoneAllowed,
                                          maximumDuration: context.maximumDuration)
            } else {
                choice = try waitForChoice(panel: panel, endpoints: endpoints, readiness: &readiness, context: context)
            }
            try context.event("listening", "Approved listening time: \(Int(choice.duration.rawValue)) seconds.")
            panel.preparing()
            try Self.checkPermission(choice, status: PermissionSnapshot.status)
            result = try execute(choice, selection: selection, binding: ListeningBinding(
                endpoints: endpoints, readiness: readiness), panel: panel, context: context)
        } catch {
            result = failure(error, panel: panel, context: context)
        }
        return try finishPanel(panel, context: context, outcome: result.0, message: result.1)
    }

    private func execute(
        _ choice: ListeningChoice, selection: Selection, binding: ListeningBinding,
        panel: ListeningPanel, context: Context
    ) throws -> (RunOutcome, String) {
        let clip = choice.source == .macAudio ? nil : try load(choice.source, panel: panel, context: context)
        let current = try selection.resolve(in: context.inventory())
        _ = try SilentRoutes.validateSelection(current)
        guard RecordingGate.sameRoutes(binding.endpoints, current) else { throw Problem.changedRoutes }
        if choice.conversation && !Self.supportsConversation(current) { throw Problem.conversationUnavailable }
        guard !stopped(panel, context) else { throw IndependentCapture.Problem.cancelled }
        return try Self.begin(choice, microphoneAllowed: panel.microphoneAllowed,
                              maximumDuration: context.maximumDuration, idle: {
            for endpoint in current.values where try !endpoint.isIdle() { return false }
            return true
        }, run: { approved in
            let inputs = ListeningPlayback.Inputs(
                selection: selection, binding: ListeningBinding(endpoints: current, readiness: binding.readiness),
                inventory: context.inventory)
            return try play(approved, clip: clip, inputs: inputs, panel: panel, context: context)
        })
    }

    private func play(
        _ choice: ListeningChoice, clip: ListeningClip?, inputs: ListeningPlayback.Inputs,
        panel: ListeningPanel, context: Context
    ) throws -> (RunOutcome, String) {
        let control = ListeningPlayback.Control(
            timedOut: context.timedOut, cancelled: context.cancelled, event: context.event)
        let (result, finalChoice) = try ListeningPlayback.run(
            choice, clip: clip, inputs: inputs, panel: panel, control: control)
        let outcome: RunOutcome
        let issue: SilentIssue?
        let recovered: Bool
        let inputFailure: InputFailure?
        switch result {
        case .mac(let measurement):
            try save(measurement, choice: finalChoice, source: "macAudio")
            outcome = Self.outcome(measurement, approved: choice.duration)
            issue = measurement.preflight.issue
            recovered = measurement.preflight.recovered
            inputFailure = measurement.preflight.inputFailure
        case .clip(let measurement):
            try save(measurement, choice: finalChoice, source: nil)
            outcome = Self.outcome(measurement)
            issue = measurement.preflight.issue
            recovered = measurement.preflight.recovered
            inputFailure = measurement.preflight.inputFailure
        }
        if !recovered || issue == .cleanup {
            return Self.preflightFailure(issue: issue, recovered: recovered, inputFailure: inputFailure)
        }
        if stopped(panel, context) { throw IndependentCapture.Problem.cancelled }
        if issue != nil || inputFailure != nil {
            return Self.preflightFailure(issue: issue, recovered: recovered, inputFailure: inputFailure)
        }
        switch outcome {
        case .passed: return (outcome, "Listening completed. Sound delivery was not verified.")
        case .pending: return (outcome, ListeningSelection.Feedback.silent)
        default: return (outcome, "Listening did not complete cleanly. Check the selected devices.")
        }
    }

    private func waitForChoice(
        panel: ListeningPanel, endpoints: [String: Endpoint], readiness: inout ListeningReadiness, context: Context
    ) throws -> ListeningChoice {
        let deadline = ProcessInfo.processInfo.systemUptime + 90
        var heartbeat = 0.0
        while !stopped(panel, context) {
            let choice = panel.choice()
            let now = ProcessInfo.processInfo.systemUptime
            if let choice = try Self.timelyChoice(choice, now: now, deadline: deadline) {
                return try Self.approve(choice, microphoneAllowed: panel.microphoneAllowed,
                                        maximumDuration: context.maximumDuration)
            }
            if now >= heartbeat {
                try context.event("listening", "Waiting for Start.")
                heartbeat = now + 1
            }
            readiness.sample(endpoints: endpoints, at: now)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        throw IndependentCapture.Problem.cancelled
    }

    private func load(_ source: ListeningSource, panel: ListeningPanel, context: Context) throws -> ListeningClip {
        let result = ListeningLoadResult()
        let task = Task.detached {
            do { result.set(.success(try await source.load())) } catch { result.set(.failure(error)) }
        }
        defer { task.cancel() }
        var heartbeat = 0.0
        while !stopped(panel, context) {
            if let value = result.get() { return try value.get() }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= heartbeat {
                try context.event("listening", "Preparing selected audio.")
                heartbeat = now + 1
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        throw IndependentCapture.Problem.cancelled
    }

    private func stopped(_ panel: ListeningPanel, _ context: Context) -> Bool {
        context.timedOut() || context.cancelled() || panel.cancelled()
    }
}

extension ListeningOperation {
    private func failure(_ error: Error, panel: ListeningPanel, context: Context) -> (RunOutcome, String) {
        Self.failure(error, timedOut: context.timedOut(), cancelled: context.cancelled() || panel.cancelled())
    }

    static func requireSafeRelease(
        issue: SilentIssue?, recovered: Bool, inputFailure: InputFailure? = nil
    ) throws {
        if !recovered || issue == .cleanup {
            throw MacAudioSession.PreflightFailure(issue: issue, recovered: recovered, inputFailure: inputFailure)
        }
    }

    static func failure(_ error: Error, timedOut: Bool, cancelled: Bool) -> (RunOutcome, String) {
        if case MacAudioCaptureError.cleanup = error { return failure(error) }
        if case ListeningArbitration.Problem.unsafe = error { return failure(error) }
        if let preflight = error as? MacAudioSession.PreflightFailure,
           !preflight.recovered || preflight.issue == .cleanup {
            return failure(error)
        }
        if timedOut { return (.timedOut, "Worker deadline expired.") }
        if cancelled || error is CancellationError { return (.cancelled, "Listening cancelled.") }
        return failure(error)
    }

    static func failure(_ error: Error) -> (RunOutcome, String) {
        if let capture = error as? MacAudioCaptureError { return captureFailure(capture) }
        if let preflight = error as? MacAudioSession.PreflightFailure {
            return preflightFailure(
                issue: preflight.issue, recovered: preflight.recovered, inputFailure: preflight.inputFailure)
        }
        if let approval = approvalFailure(error) { return approval }
        if let problem = error as? ListeningArbitration.Problem { return arbitrationFailure(problem) }
        switch error {
        case is Selection.Problem, is SilentRoutes.Blocked:
            return (.pending, ListeningSelection.Feedback.reconnect)
        case let problem as MacAudioSession.Problem: return sessionFailure(problem)
        case is ListeningClip.Problem: return (.failed, "Select a supported unprotected stereo audio file.")
        case IndependentCapture.Problem.cancelled: return (.cancelled, "Listening cancelled.")
        default: return (.error, "Listening could not start or complete. Check the selected audio and routes.")
        }
    }

    private static func arbitrationFailure(_ problem: ListeningArbitration.Problem) -> (RunOutcome, String) {
        switch problem {
        case .reconnect: return (.pending, ListeningSelection.Feedback.reconnect)
        case .authorization: return (.pending, ListeningSelection.Feedback.bluetoothPermission)
        case .ownership: return (.pending, ListeningSelection.Feedback.ownership)
        case .unsafe: return (.error, ListeningSelection.Feedback.unsafe)
        }
    }

    private static func sessionFailure(_ problem: MacAudioSession.Problem) -> (RunOutcome, String) {
        switch problem {
        case .stalled: return (.failed, ListeningSelection.Feedback.stalled)
        case .timeout: return (.failed, ListeningSelection.Feedback.timeout)
        case .invalidInput: return (.failed, ListeningSelection.Feedback.invalidInput)
        case .invalidClock: return (.failed, ListeningSelection.Feedback.invalidClock)
        }
    }

    private static func approvalFailure(_ error: Error) -> (RunOutcome, String)? {
        switch error {
        case Problem.busy: return (.pending, ListeningSelection.Feedback.busy)
        case Problem.changedRoutes: return (.pending, ListeningSelection.Feedback.reconnect)
        case Problem.promptTimeout: return (.timedOut, "Start was not selected within 90 seconds.")
        case Problem.denied: return (.pending, ListeningSelection.Feedback.microphonePermission)
        case Problem.conversationUnavailable: return (.pending, ListeningSelection.Feedback.conversationUnavailable)
        case Problem.noConsent: return (.cancelled, "Listening was not approved.")
        case Problem.invalidDuration: return (.invalid, "The selected listening time is not allowed.")
        default: return nil
        }
    }

    static func preflightFailure(
        issue: SilentIssue?, recovered: Bool, inputFailure: InputFailure? = nil
    ) -> (RunOutcome, String) {
        let message: String
        switch issue {
        case .timing: message = "Audio monitoring fell behind. Pause playback."
        case .route: message = ListeningSelection.Feedback.routeUnavailable
        case .cleanup: message = "Audio output cleanup failed. Pause playback."
        default:
            message = inputFailure?.diagnostic
                ?? "Audio output monitoring did not complete. Pause playback and check the selected devices."
        }
        return (.failed, recovered ? message : message + " " + ListeningSelection.Feedback.releaseWarning)
    }

    private static func captureFailure(_ error: MacAudioCaptureError) -> (RunOutcome, String) {
        switch error {
        case .unsupported: return (.pending, "Mac Audio requires macOS 14.2 or later.")
        case .permission:
            return (.pending, ListeningSelection.Feedback.audioPermission)
        case .formatChanged: return (.failed, ListeningSelection.Feedback.formatChanged)
        case .unavailable: return (.failed, ListeningSelection.Feedback.unavailable)
        case .cleanup: return (.error, ListeningSelection.Feedback.cleanup)
        }
    }

    private func save<Measurement: Encodable>(
        _ measurement: Measurement, choice: ListeningChoice, source: String?
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let evidence = Evidence(runID: store.request.runID, requestHash: store.manifest.requestHash,
                                builtInSample: choice.source == .sample, conversation: choice.conversation,
                                source: source, approvedSeconds: choice.duration.rawValue, measurement: measurement)
        try encoder.encode(evidence).write(to: store.directory.appendingPathComponent("listening.json"),
                                           options: .atomic)
    }

    private func finishPanel(
        _ panel: ListeningPanel, context: Context, outcome: RunOutcome, message: String
    ) throws -> Int32 {
        let receipt = panel.finish(message, failed: outcome != .passed && outcome != .cancelled,
                                   runID: store.request.runID)
        try JSONEncoder().encode(receipt).write(
            to: store.directory.appendingPathComponent(TrackTwoReceipt.filename), options: .atomic)
        return try context.finish(outcome, message)
    }
}
