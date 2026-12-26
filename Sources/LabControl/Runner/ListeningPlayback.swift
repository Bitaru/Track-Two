import ConversationCore
import Foundation
import RealtimeCore

enum ListeningPlayback {
    enum Measurement: Sendable {
        case mac(MacAudioMeasurement)
        case clip(ListeningMeasurement)
    }

    struct Control {
        let timedOut: () -> Bool
        let cancelled: () -> Bool
        let event: (String, String) throws -> Void
    }

    struct Inputs {
        let selection: Selection
        let binding: ListeningBinding
        let inventory: () throws -> [Endpoint]
    }

    // Only the fields below cross threads. No caller executes code while holding the lock.
    final class Handoff<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var currentMix: ListeningMix
        private var isStopped = false
        private var session = TrackTwoSession()
        private var started: Bool?
        private var rebuilding = false
        private var completed: Result<Value, Error>?

        init(mix: ListeningMix) { currentMix = mix }

        func publish(mix: ListeningMix, stopped: Bool) {
            lock.withLock {
                currentMix = mix
                isStopped = isStopped || stopped
                if stopped { session.stop(.stop) }
            }
        }

        func mix() -> ListeningMix { lock.withLock { currentMix } }
        func stopped() -> Bool {
            lock.withLock {
                if rebuilding, let end = session.end, ProcessInfo.processInfo.systemUptime >= end { return true }
                return isStopped
            }
        }

        func requestMode(_ enabled: Bool, current: Bool) -> Bool {
            lock.withLock {
                guard completed == nil else { return false }
                return session.request(enabled, current: current, allowed: true)
            }
        }

        func switching() -> Bool { lock.withLock { session.requested != nil } }

        func forwardEvent(_ name: String, _ detail: String, event: (String, String) throws -> Void) throws {
            if name == "teardownContext" {
                try event(name, "\(detail) modeChangeQueued=\(switching())")
            } else {
                try event(name, detail)
            }
        }

        func consumeChange(allowed: Bool) -> Bool? {
            lock.withLock {
                let next = session.next(afterCleanRelease: true, at: ProcessInfo.processInfo.systemUptime,
                                        allowed: allowed)
                if next != nil {
                    rebuilding = true
                    currentMix.muted = false
                }
                return next
            }
        }

        func markStarted(conversation: Bool, duration: ListeningDuration) {
            lock.withLock {
                guard !isStopped else { return }
                session.started(at: ProcessInfo.processInfo.systemUptime, duration: duration)
                started = conversation
            }
        }

        func takeStarted() -> Bool? {
            lock.withLock {
                defer { started = nil }
                return started
            }
        }
        func result() -> Result<Value, Error>? { lock.withLock { completed } }

        func launch(_ body: @escaping @Sendable (Handoff<Value>) throws -> Value) {
            Thread { [self] in
                let result = Result { try body(self) }
                lock.withLock { completed = result }
            }.start()
        }
    }

    // Ownership of these non-Sendable inputs transfers to one audio thread until
    // its result is published. The caller must not invoke Control during that time.
    private final class Work: @unchecked Sendable {
        private let release = ListeningRelease.macAudio
        let choice: ListeningChoice
        let clip: ListeningClip?
        let binding: ListeningBinding
        let selection: Selection
        let inventory: () throws -> [Endpoint]
        let control: Control

        init(_ choice: ListeningChoice, clip: ListeningClip?, inputs: Inputs, control: Control) {
            self.choice = choice
            self.clip = clip
            self.selection = inputs.selection
            self.binding = inputs.binding
            self.inventory = inputs.inventory
            self.control = control
        }

        func run(_ handoff: Handoff<Measurement>) throws -> Measurement {
            let cancelled = { self.control.timedOut() || self.control.cancelled() || handoff.stopped() }
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let startup = ListeningStartup(
                selection: selection, binding: binding, inventory: inventory,
                sample: { RouteProbe.live.sample($0) },
                environment: { ArbiterLive.listening(conversation: self.choice.conversation) },
                permission: { try ListeningOperation.checkPermission(self.choice, status: PermissionSnapshot.status) })
            let measurement: Measurement = try startup.run(
                cancelled: cancelled, event: control.event, body: { binding, stop in
                    if self.choice.source == .macAudio {
                        return try MacAudioSession.withContinuousCapture { capture in
                            try self.share(binding, handoff: handoff, capture: capture, stop: stop)
                        }
                    }
                    return try self.share(binding, handoff: handoff, capture: nil, stop: stop)
                })
            return try ListeningPlayback.finish(measurement, stopped: cancelled())
        }

        private func share(_ initial: ListeningBinding, handoff: Handoff<Measurement>,
                           capture: (any MacAudioCapture)?, stop: () -> Bool) throws -> Measurement {
            var current = initial
            var mode = choice
            while true {
                guard !stop() else { throw IndependentCapture.Problem.cancelled }
                if mode.conversation && !ListeningOperation.supportsConversation(current.endpoints) {
                    throw ListeningOperation.Problem.conversationUnavailable
                }
                try ListeningOperation.checkPermission(mode, status: PermissionSnapshot.status)
                var switching = false
                do {
                    let result = try segment(mode, binding: current, handoff: handoff, capture: capture) {
                        if stop() { return true }
                        switching = handoff.switching()
                        return switching
                    }
                    return try ListeningPlayback.finish(result, stopped: stop())
                } catch IndependentCapture.Problem.cancelled {
                    guard switching, !stop() else { throw IndependentCapture.Problem.cancelled }
                    let allowed = try PermissionSnapshot.status().status == .authorized
                    guard let next = handoff.consumeChange(allowed: allowed) else {
                        throw IndependentCapture.Problem.cancelled
                    }
                    if let capture {
                        try capture.check()
                        guard lab_mac_audio_rearm(capture.receiver) == 1 else {
                            throw MacAudioCaptureError.unavailable("switch conversation", 0)
                        }
                    }
                    let endpoints = try selection.resolve(in: inventory())
                    _ = try SilentRoutes.validateSelection(endpoints)
                    guard RecordingGate.sameRoutes(initial.endpoints, endpoints) else {
                        throw ListeningOperation.Problem.changedRoutes
                    }
                    current = ListeningBinding(endpoints: endpoints, readiness: ListeningReadiness())
                    mode = ListeningChoice(source: choice.source, conversation: next, duration: choice.duration)
                    try control.event("listening", next ? "Conversation requested." : "Media only requested.")
                }
            }
        }

        private func segment(_ mode: ListeningChoice, binding: ListeningBinding,
                             handoff: Handoff<Measurement>, capture: (any MacAudioCapture)?,
                             stop: () -> Bool) throws -> Measurement {
            try withoutActuallyEscaping(stop) { cancelled in
                let event: (String, String) throws -> Void = { name, detail in
                    try handoff.forwardEvent(name, detail, event: self.control.event)
                }
                let callbacks = MacAudioSession.Callbacks(mix: handoff.mix, started: {
                    guard !cancelled() else { throw IndependentCapture.Problem.cancelled }
                    try ListeningOperation.checkPermission(mode, status: PermissionSnapshot.status)
                    handoff.markStarted(conversation: mode.conversation, duration: mode.duration)
                }, cancelled: cancelled)
                if let capture {
                    let session = MacAudioSession(conversation: mode.conversation, duration: mode.duration)
                    return .mac(try session.run(capture: capture, binding: binding, release: release,
                                                callbacks: callbacks, event: event))
                }
                guard let clip else { throw ListeningOperation.Problem.missingClip }
                return .clip(try ListeningSession(clip: clip, conversation: mode.conversation).run(
                    binding: binding, mix: handoff.mix, started: callbacks.started,
                    event: event, cancelled: cancelled))
            }
        }
    }

    static func finish(_ measurement: Measurement, stopped: Bool) throws -> Measurement {
        guard stopped else { return measurement }
        switch measurement {
        case .mac(let value):
            try ListeningOperation.requireSafeRelease(
                issue: value.preflight.issue, recovered: value.preflight.recovered,
                inputFailure: value.preflight.inputFailure)
        case .clip(let value):
            try ListeningOperation.requireSafeRelease(
                issue: value.preflight.issue, recovered: value.preflight.recovered,
                inputFailure: value.preflight.inputFailure)
        }
        throw IndependentCapture.Problem.cancelled
    }

    static func run(
        _ choice: ListeningChoice, clip: ListeningClip?, inputs: Inputs, panel: ListeningPanel, control: Control
    ) throws -> (Measurement, ListeningChoice) {
        guard Thread.isMainThread else { throw ListeningPanel.Problem.mainThreadRequired }
        let handoff = Handoff<Measurement>(mix: panel.mix())
        panel.observePlayback(handoff)
        defer { panel.observePlayback(nil) }
        let work = Work(choice, clip: clip, inputs: inputs, control: control)
        handoff.launch { try work.run($0) }
        var finalChoice = choice
        while true {
            let result = handoff.result()
            if let mode = handoff.takeStarted() {
                finalChoice = ListeningChoice(source: choice.source, conversation: mode, duration: choice.duration)
                panel.listening(conversation: mode)
            }
            if let result { return (try result.get(), finalChoice) }
            _ = panel.cancelled()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }
}
