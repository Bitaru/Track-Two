import ConversationCore
import Foundation

extension StagedOrder {
    init?(command: String) {
        switch command {
        case "capture-control-staged-ab": self = .ab
        case "capture-control-staged-ba": self = .ba
        default: return nil
        }
    }
}

struct StagedEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let measurement: StagedCapture.Measurement

    static func read(store: RunStore, result: RunResult) throws -> Self? {
        let identity = store.request.command == "capture-control-identity"
        let order = StagedOrder(command: store.request.command)
        guard identity || order != nil || store.request.command == "capture-control-staged" else { return nil }
        if order != nil && store.request.durationSeconds != StagedOrder.duration {
            throw RunContractError.invalidDuration
        }
        let file = store.directory.appendingPathComponent("staged.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if result.outcome == .passed { throw RunContractError.incompleteResult }
            return nil
        }
        let evidence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let measurement = evidence.measurement
        guard evidence.runID == store.request.runID, evidence.requestHash == store.manifest.requestHash,
            !measurement.synthetic, result.outcome == measurement.outcome, measurement.order == order
        else {
            throw RunContractError.invalidIdentity
        }
        let schedule = StagedIdentity.Schedule(rawValue: store.request.durationSeconds)
        guard !identity || schedule != nil else { throw RunContractError.invalidDuration }
        var pair = order.map { StagedPair(order: $0) } ?? StagedPair(identity: identity ? schedule : nil)
        do {
            for window in measurement.windows { try pair.observe(window) }
        } catch StagedPair.Problem.invalidWindow { throw RunContractError.invalidIdentity }
        guard pair.finding == measurement.finding, pair.sustainedSeconds == measurement.sustainedSeconds,
            pair.identity == measurement.identity
        else {
            throw RunContractError.invalidIdentity
        }
        return evidence
    }
}

struct StagedCapture {
    let first: String
    let second: String
    let adapter: any IndependentAdapter
    let isolation: RouteIsolation
    let verify: (_ paired: Bool) throws -> Void

    enum Blocked: String, Error {
        case busy = "Another stream is active on a selected route. The lab stopped without retrying."
        case startup = "The lab could not verify continuous input while starting the second microphone."
    }

    struct Measurement: Codable, Sendable {
        let synthetic: Bool
        let windows: [StagedPair.Window]
        let finding: StagedPair.Finding
        let sustainedSeconds: Double
        let recovered: Bool
        let identity: StagedIdentity?
        let order: StagedOrder?

        init(
            synthetic: Bool, windows: [StagedPair.Window], finding: StagedPair.Finding,
            sustainedSeconds: Double, recovered: Bool, identity: StagedIdentity? = nil,
            order: StagedOrder? = nil
        ) {
            self.synthetic = synthetic
            self.windows = windows
            self.finding = finding
            self.sustainedSeconds = sustainedSeconds
            self.recovered = recovered
            self.identity = identity
            self.order = order
        }

        var outcome: RunOutcome {
            if !recovered || finding == .stalled { return .failed }
            if let identity {
                return !synthetic && finding == .sustained && identity.finding == .separated ? .passed : .pending
            }
            return !synthetic && finding == .sustained ? .passed : .pending
        }
    }

    static func live(
        endpoints: [String: Endpoint], identity: Bool = false, order: StagedOrder? = nil,
        event: (String, String) throws -> Void,
        cancelled: () -> Bool
    ) throws -> Measurement {
        guard let first = endpoints["aInput"], let second = endpoints["bInput"],
            let left = endpoints["aOutput"], let right = endpoints["bOutput"],
            first.inputChannels == 1, second.inputChannels == 1,
            endpoints.values.allSatisfy(\.isBluetooth), Set(endpoints.values.map(\.deviceID)).count == 4,
            let isolation = RouteIsolation.bluetoothPair(endpoints)
        else { throw RunContractError.invalidIdentity }
        let capture = Self(
            first: first.uid, second: second.uid, adapter: IndependentLiveAdapter(),
            isolation: isolation
        ) { paired in
            let busy: Bool
            do {
                // isIdle also verifies that the HAL object is alive and still owns the selected UID.
                let firstIdle = try first.isIdle()
                let secondIdle = try second.isIdle()
                let peerIdle = order == .ba ? firstIdle : secondIdle
                busy = try !left.isIdle() || !right.isIdle() || (!paired && !peerIdle)
            } catch { throw RouteIsolation.Blocked.deviceChanged }
            if busy { throw Blocked.busy }
        }
        return try capture.run(identity: identity, order: order, event: event, cancelled: cancelled)
    }

    func run(
        identity: Bool = false, order: StagedOrder? = nil, event: (String, String) throws -> Void,
        cancelled: () -> Bool
    ) throws -> Measurement {
        guard first != second, !first.isEmpty, !second.isEmpty, !(identity && order != nil) else {
            throw RunContractError.invalidIdentity
        }
        func waitForIdle() throws {
            try isolation.wait(now: adapter.now, sleep: adapter.sleep, cancelled: cancelled, event: event)
        }
        try waitForIdle()
        var pair = order.map { StagedPair(order: $0) } ?? StagedPair(identity: identity ? .paced : nil)
        let levels = identity || order != nil
        let anchorLabel = order?.anchor ?? "A"
        let peerLabel = order?.peer ?? "B"
        let anchorUID = order == .ba ? second : first
        let peerUID = order == .ba ? first : second
        var windows: [StagedPair.Window] = []
        var lastCue: String?
        var lastProgress: Int?
        func check() throws {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
        }
        try check()
        try event("anchor", "Keep speaking near both microphones. Starting \(anchorLabel) only.")
        try check()
        let anchor = try Source(uid: anchorUID, adapter: adapter, identity: levels)
        var peer: Source?
        do {
            defer {
                peer?.session.stop()
                anchor.session.stop()
            }
            try check()
            try verify(false)
            try anchor.start()
            var previous = adapter.now()
            while pair.finding == nil {
                try check()
                if pair.readyForPeer && peer == nil {
                    try event("join", "\(anchorLabel) has sustained signal. Adding \(peerLabel) once.")
                    try check()
                    try verify(false)
                    let joining = try Source(uid: peerUID, adapter: adapter, identity: levels)
                    peer = joining
                    try verify(false)
                    try anchor.session.check()
                    try check()
                    guard adapter.now() - previous <= 0.5 else { throw Blocked.startup }
                    try joining.start()
                    try check()
                    // Do not count any frames accumulated while only the anchor was running.
                    _ = try anchor.sample(identity: levels)
                    let joined = adapter.now()
                    guard joined >= previous, joined - previous <= 0.5 else { throw Blocked.startup }
                    previous = joined
                }
                let window = try measure(
                    anchor: anchor, peer: peer, previous: &previous,
                    identity: levels, check: check)
                try pair.observe(window)
                windows.append(window)
                if order != nil && (pair.firstJoint || lastProgress != nil) {
                    let seconds = Int(pair.sustainedSeconds)
                    if seconds != lastProgress {
                        try event("stagedProgress", String(seconds))
                        lastProgress = seconds
                    }
                }
                if identity && (pair.firstJoint || lastCue != nil),
                    let cue = StagedIdentity.cue(at: pair.sustainedSeconds), cue != lastCue
                {
                    try event("identityCue", cue)
                    lastCue = cue
                }
                if windows.count.isMultiple(of: 4) {
                    try event("progress", "Sustained paired signal: \(pair.sustainedSeconds) s.")
                }
            }
        }
        try check()
        try peer?.session.check()
        try anchor.session.check()
        guard let finding = pair.finding else { throw RunContractError.incompleteResult }
        try event("stopped", "Staged capture stopped: \(finding.rawValue).")
        var recovered = true
        do { try waitForIdle() } catch let reason as RouteIsolation.Blocked {
            recovered = false
            try event("recovery", reason.rawValue)
        }
        try check()
        return Measurement(
            synthetic: !(adapter is IndependentLiveAdapter), windows: windows, finding: finding,
            sustainedSeconds: pair.sustainedSeconds, recovered: recovered, identity: pair.identity, order: order)
    }

    private func measure(
        anchor: Source, peer: Source?, previous: inout Double,
        identity: Bool, check: () throws -> Void
    ) throws -> StagedPair.Window {
        let end = previous + 0.25
        while adapter.now() < end {
            try check()
            adapter.sleep(min(0.05, max(0, end - adapter.now())))
        }
        try check()
        try verify(peer != nil)
        let first = try anchor.sample(identity: identity)
        let second = try peer?.sample(identity: identity)
        let now = adapter.now()
        // Subtracting two uptime values can round a complete 250 ms window just below the cutoff.
        let nanoseconds = ((now - previous) * 1_000_000_000).rounded()
        previous = now
        return StagedPair.Window(seconds: nanoseconds / 1_000_000_000, first: first, second: second)
    }

    final class Source {
        let uid: String
        let session: any IndependentSession
        let adapter: any IndependentAdapter
        var startTime = 0.0
        var previous: IndependentCaptureReport?
        let identityStartup: (any IndependentIdentityStartup)?
        var startupPending = false

        init(uid: String, adapter: any IndependentAdapter, identity: Bool) throws {
            self.uid = uid
            self.adapter = adapter
            let session = try adapter.makeSession(uid: uid)
            self.session = session
            identityStartup = identity ? session as? any IndependentIdentityStartup : nil
        }

        func start(didStart: () -> Void = {}) throws {
            identityStartup?.beginIdentityStartup()
            try session.start()
            didStart()
            startTime = adapter.now()
            let current = try snapshot()
            if identityStartup != nil {
                previous = IndependentCaptureReport(
                    requestedUID: current.requestedUID, resolvedUniqueID: current.resolvedUniqueID,
                    resolvedName: current.resolvedName, backend: current.backend,
                    sampleBuffers: 0, frames: 0, zeroSamples: 0, nonzeroSamples: 0,
                    rms: 0, peak: 0, observedFormat: nil, completedSeconds: current.completedSeconds,
                    disposition: current.disposition, limitations: current.limitations)
                startupPending = true
            } else {
                previous = current
            }
        }

        func snapshot() throws -> IndependentCaptureReport {
            try session.check()
            let current = session.report(uid: uid, elapsed: adapter.now() - startTime)
            try DualCapture.validate(current, uid: uid)
            return current
        }

        func sample(identity: Bool) throws -> StagedPair.Input {
            guard let previous else { throw RunContractError.incompleteResult }
            let current: IndependentCaptureReport
            if startupPending, let identityStartup {
                try session.check()
                current = try identityStartup.freezeIdentityStartup(uid: uid, elapsed: adapter.now() - startTime)
                try DualCapture.validate(current, uid: uid)
                startupPending = false
            } else {
                current = try snapshot()
            }
            let change = try DualCapture.delta(previous, current)
            self.previous = current
            guard (change.frames == 0) == (change.sampleBuffers == 0) else { throw Blocked.startup }
            return StagedPair.Input(
                frames: change.frames, nonzeroSamples: change.nonzeroSamples,
                rms: identity ? change.rms : nil)
        }
    }
}
