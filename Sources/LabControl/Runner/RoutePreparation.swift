import ConversationCore
import Foundation

public enum RoutePreparation {
    enum Prompt: String {
        case connectB = "Keep A disconnected. Connect B first."
        case connectA = "Connect A now."
    }

    struct Clock {
        let now: () -> Double
        let sleep: (Double) -> Void
    }

    public struct Report: Encodable {
        public let ready: Bool
        public let reason: String
        public let snapshot: RouteSnapshot
        public let cueSeconds: Double?
        public let elapsedSeconds: Double
    }

    public static func run(selection: Selection, guide: Bool, prompt: (String) -> Void) throws -> Report {
        try validate(selection, guide: guide)
        let clock = Clock(
            now: { ProcessInfo.processInfo.systemUptime },
            sleep: { Thread.sleep(forTimeInterval: $0) })
        guard guide else {
            return observeValidated(
                selection: selection, guide: false, probe: .live,
                clock: clock, prompt: { prompt($0.rawValue) })
        }
        let surface: RouteGuidePanel
        do {
            surface = try RouteGuidePanel()
        } catch {
            return emptyReport("popupUnavailable")
        }
        defer { surface.close() }
        let report = try {
            let lease = try HardwareLease.acquire()
            defer { lease.release() }
            return observeWithSurface(
                selection: selection, probe: .live, clock: clock, surface: surface,
                prompt: { prompt($0.rawValue) })
        }()
        if report.reason != "cancelled" && report.reason != "popupUnavailable" {
            finish(report, surface: surface, clock: clock, wait: true)
        }
        return report
    }

    static func observe(
        selection: Selection, guide: Bool, probe: RouteProbe, clock: Clock,
        surface: RouteGuideSurface? = nil, prompt: (Prompt) -> Void
    ) throws -> Report {
        try validate(selection, guide: guide)
        if guide, let surface {
            defer { surface.close() }
            let report = observeWithSurface(
                selection: selection, probe: probe, clock: clock, surface: surface, prompt: prompt)
            if report.reason != "cancelled" && report.reason != "popupUnavailable" {
                finish(report, surface: surface, clock: clock, wait: false)
            }
            return report
        }
        return observeValidated(
            selection: selection, guide: guide, probe: probe,
            clock: clock, prompt: prompt)
    }

    private static func observeValidated(
        selection: Selection, guide: Bool, probe: RouteProbe, clock: Clock,
        prompt: (Prompt) -> Void
    ) -> Report {
        if guide {
            return measure(selection: selection, probe: probe, clock: clock, surface: nil, prompt: prompt)
        }
        let snapshot = probe.sample(selection)
        return Report(
            ready: snapshot.ready, reason: snapshot.ready ? "ready" : snapshotReason(snapshot),
            snapshot: snapshot, cueSeconds: nil, elapsedSeconds: 0)
    }

}

extension RoutePreparation {
    private static func emptyReport(_ reason: String) -> Report {
        let unknown = RouteEndpoint(state: .unknown)
        return Report(
            ready: false, reason: reason,
            snapshot: RouteSnapshot(
                aInput: unknown, aOutput: unknown, bInput: unknown, bOutput: unknown,
                aProfile: .unknown, bProfile: .unknown, bIsDefaultOutput: nil),
            cueSeconds: nil, elapsedSeconds: 0)
    }

    private static func interruption(_ input: RouteGuideInput) -> String? {
        switch input {
        case .cancelled: return "cancelled"
        case .unavailable: return "popupUnavailable"
        case .waiting, .started: return nil
        }
    }

    private static func setup(surface: RouteGuideSurface, clock: Clock) -> String? {
        let start = clock.now()
        var previous = start
        guard start.isFinite else { return "setupTimeout" }
        for iteration in 0..<1201 {
            if iteration > 0 { clock.sleep(0.1) }
            let now = clock.now()
            guard now.isFinite, now >= previous, now - start < 120 else {
                return "setupTimeout"
            }
            previous = now
            let input = surface.update(.setup, secondsLeft: Int(ceil(120 - (now - start))))
            if let reason = interruption(input) { return reason }
            if input == .started {
                let started = clock.now()
                guard started.isFinite, started >= now, started - start < 120 else {
                    return "setupTimeout"
                }
                return nil
            }
        }
        return "setupTimeout"
    }

    private static func observeWithSurface(
        selection: Selection, probe: RouteProbe, clock: Clock, surface: RouteGuideSurface,
        prompt: (Prompt) -> Void
    ) -> Report {
        if let reason = setup(surface: surface, clock: clock) { return emptyReport(reason) }
        return measure(selection: selection, probe: probe, clock: clock, surface: surface, prompt: prompt)
    }

    private static func finish(
        _ report: Report, surface: RouteGuideSurface, clock: Clock, wait: Bool
    ) {
        let start = clock.now()
        guard start.isFinite else { return }
        var previous = start
        for iteration in 0..<(wait ? 31 : 1) {
            if iteration > 0 { clock.sleep(0.1) }
            let now = clock.now()
            guard now.isFinite, now >= previous, now - start < 3 else { return }
            previous = now
            let input = surface.update(.finished(report.reason), secondsLeft: Int(ceil(3 - (now - start))))
            if interruption(input) != nil { return }
        }
    }

    private static func measure(
        selection: Selection, probe: RouteProbe, clock: Clock, surface: RouteGuideSurface?,
        prompt: (Prompt) -> Void
    ) -> Report {
        var measurement = Measurement(selection: selection, probe: probe, clock: clock, surface: surface)
        for iteration in 0..<460 {
            guard measurement.start.isFinite else { break }
            if iteration > 0 { clock.sleep(0.1) }
            if !measurement.step(prompt: prompt) { break }
        }
        return measurement.report()
    }

    private struct Measurement {
        let selection: Selection
        let probe: RouteProbe
        let clock: Clock
        let surface: RouteGuideSurface?
        let start: Double
        var previous: Double
        var snapshot: RouteSnapshot?
        var policy = RouteGuide()
        var cue: Double?
        var screen: RouteGuideScreen = .waitingForB
        var promptedB = false
        var reason: String?

        init(selection: Selection, probe: RouteProbe, clock: Clock, surface: RouteGuideSurface?) {
            self.selection = selection
            self.probe = probe
            self.clock = clock
            self.surface = surface
            let start = clock.now()
            self.start = start
            self.previous = start
        }

        mutating func time() -> Double? {
            let now = clock.now()
            guard now.isFinite, now >= previous else { return nil }
            previous = now
            return now - start < 45 ? now : nil
        }

        mutating func display(_ screen: RouteGuideScreen, at now: Double) -> Bool {
            guard let surface else { return true }
            let remaining = max(0, 45 - (now - start))
            if let stopped = RoutePreparation.interruption(
                surface.update(screen, secondsLeft: Int(ceil(remaining)))
            ) {
                reason = stopped
                return false
            }
            return true
        }

        mutating func step(prompt: (Prompt) -> Void) -> Bool {
            guard let before = time(), display(screen, at: before) else { return false }
            if surface != nil && time() == nil { return false }
            if !promptedB {
                prompt(.connectB)
                promptedB = true
            }
            let current = probe.sample(selection)
            snapshot = current
            let after = time()
            if let surface {
                let remaining = max(0, 45 - (previous - start))
                if let stopped = RoutePreparation.interruption(
                    surface.update(screen, secondsLeft: Int(ceil(remaining)))
                ) {
                    reason = stopped
                    return false
                }
                guard after != nil, time() != nil else { return false }
            }
            guard let after else { return false }
            let action = policy.observe(current, at: after)
            return handle(action, prompt: prompt)
        }

        mutating func handle(_ action: RouteGuide.Action, prompt: (Prompt) -> Void) -> Bool {
            switch action {
            case .wait:
                return true
            case .finish(let result):
                reason = result
                return false
            case .connectA:
                if surface != nil {
                    guard let now = time(), display(.connectA, at: now), let shown = time() else {
                        return false
                    }
                    cue = shown - start
                } else {
                    cue = previous - start
                }
                screen = .connectA
                prompt(.connectA)
                return true
            }
        }

        func report() -> Report {
            let finalSnapshot = snapshot ?? RoutePreparation.emptyReport("timeout").snapshot
            let elapsed = start.isFinite && previous.isFinite ? max(0, min(45, previous - start)) : 0
            let fallback = RoutePreparation.snapshotReason(finalSnapshot)
            let result = reason ?? (fallback == "hiddenA" || fallback == "hiddenB" ? fallback : "timeout")
            return Report(
                ready: result == "ready", reason: result, snapshot: finalSnapshot,
                cueSeconds: cue, elapsedSeconds: elapsed)
        }
    }

}

extension RoutePreparation {
    private static func validate(_ selection: Selection, guide: Bool) throws {
        try selection.validateStructure()
        if guide { try AACPDiagnostic.validate(selection) }
    }

    private static func snapshotReason(_ snapshot: RouteSnapshot) -> String {
        if snapshot.aInput.state == .hidden || snapshot.aOutput.state == .hidden { return "hiddenA" }
        if snapshot.bInput.state == .hidden || snapshot.bOutput.state == .hidden { return "hiddenB" }
        let groups = [
            ("A", snapshot.aInput, snapshot.aOutput, snapshot.aProfile),
            ("B", snapshot.bInput, snapshot.bOutput, snapshot.bProfile)
        ]
        for (name, input, output, profile) in groups {
            if input.state == .absent || output.state == .absent { return "absent\(name)" }
            if input.state == .unknown || output.state == .unknown
                || input.id == nil || input.id == 0 || output.id == nil || output.id == 0 {
                return "unknown\(name)"
            }
            if input.idle == false || output.idle == false { return "busy\(name)" }
            if input.idle == nil || output.idle == nil { return "unknown\(name)" }
            if profile == .virtual { return "virtualProfile\(name)" }
            if profile == .unknown { return "unknownProfile\(name)" }
        }
        return "unknown"
    }
}
