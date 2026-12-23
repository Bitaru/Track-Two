import ConversationCore
import Foundation

extension OutputMonitor {
    func warmup(mode: OutputMode) throws {
        if inputs != nil {
            try warmupStage(.inputB)
            try startInput(first: false)
            if listening {
                _ = try listeningMonitor(minimum: fastSwitch ? 0 : 1, limit: 3, settleDefaults: true)
            } else {
                let duration = try monitor(seconds: 3)
                if recovery && inputs?.silentBWindow == true {
                    try emit("recoveryBWindow", String(duration))
                    try check()
                }
            }
            try inputs?.requireSettledInputs()
            if recovery { try inputs?.requireStageSignal() }
            if bridge || (recovery && transport.routes.commitAlignment != nil) {
                currentIssue = .route
                try finishStartupDefaults()
            }
            trackingStartupProfile = false
            try warmupStage(.outputB)
            try start(destinationA: false, seconds: 3)
            if mode == .bAddMicA || mode.startsALast {
                try warmupStage(.inputA)
                try startInput(first: true)
                inputs?.reset()
                try inputStage(seconds: listening ? (fastSwitch ? 0 : 1) : 10)
                if mode.startsALast {
                    try warmupStage(.outputA)
                    try start(destinationA: true, seconds: 10, lastSink: true)
                }
            }
        } else if transport.routes.playback != nil && mode == .abNoMics {
            let firstA = transport.routes.initialDefaults.output != transport.endpoints["bOutput"]!.deviceID
            try start(destinationA: firstA, seconds: 3)
            try start(destinationA: !firstA, seconds: 10)
        } else {
            if mode == .abNoMics { try start(destinationA: true, seconds: 3) }
            try start(destinationA: false, seconds: mode == .bOnly ? 3 : 10)
        }
    }
    private func warmupStage(_ value: InputFailure.Stage) throws {
        inputs?.begin(value)
        try stage(value.rawValue)
    }
    func stage(_ value: String) throws {
        guard bridge || recovery || listening else { return }
        try check()
        try emit("voiceStage", value)
        try check()
        if inputs?.activeB == true && transport.now() - sampledAt > 0.35 {
            throw SilentInterruption(issue: .timing)
        }
    }
    private func start(destinationA: Bool, seconds: Double, lastSink: Bool = false) throws {
        try check()
        let role = destinationA ? "A" : "B"
        currentIssue = .route
        try transport.routes.playback?.begin(destinationA: destinationA)
        try check()
        _ = try inspect()
        currentIssue = .output
        let endpoint = transport.endpoints[destinationA ? "aOutput" : "bOutput"]!
        let stream = OutputStream(destinationA: destinationA, sink: try transport.makeSink(endpoint.deviceID))
        streams.append(stream)
        try startStream(stream, role: role, lastSink: lastSink)
        try warmupStream(stream, role: role, seconds: seconds, lastSink: lastSink)
    }

    private func startStream(_ stream: OutputStream, role: String, lastSink: Bool) throws {
        try check()
        _ = try inspect()
        try check()
        currentIssue = .route
        try transport.routes.playback?.stage("start\(role)")
        try check()
        let transition = transport.now()
        currentIssue = .output
        try stream.sink.start()
        stream.active = true
        stream.startedAt = transport.now()
        try check()
        let limit = inputs?.activeB == true ? 0.35 : (streams.count == 1 ? 2.0 : 0.5)
        guard stream.startedAt - transition <= limit, stream.startedAt >= transition else {
            throw SilentInterruption(issue: .timing)
        }
        let value = try inspect()
        if inputs?.activeB == true && transport.now() - sampledAt > 0.35 {
            throw SilentInterruption(issue: .timing)
        }
        let due = transport.now() - sampledAt >= 0.20
        if due || lastSink {
            for ongoing in streams where ongoing.active && ongoing !== stream {
                try sample(ongoing, snapshot: value, requireProgress: due)
            }
        }
        if let inputs {
            currentIssue = .input
            try inputs.sampleAll(requireProgress: due)
        }
        try sample(stream, snapshot: value, requireProgress: false)
        inputs?.reset()
    }

    private func warmupStream(_ stream: OutputStream, role: String, seconds: Double, lastSink: Bool) throws {
        let bInitial = lastSink ? streams.first(where: { !$0.destinationA })?.previous : nil
        sampledAt = transport.now()
        let duration: Double
        if listening {
            let minimum = transport.routes.playback != nil
                ? (streams.count == 1 ? 0.5 : 1)
                : (inputs == nil ? (stream.destinationA ? 0.5 : 1) : (stream.destinationA ? 1 : 0.5))
            duration = try listeningMonitor(minimum: fastSwitch ? 0 : minimum, limit: seconds)
        } else {
            duration = try monitor(seconds: seconds)
        }
        if let playback = transport.routes.playback {
            currentIssue = .route
            try playback.stage("warmup\(role)")
            _ = try inspect()
            guard playback.ready else { throw SilentInterruption(issue: .route) }
            try playback.finish()
        }
        try publishStart(stream, seconds: duration, lastSink: lastSink, bInitial: bInitial)
        if transport.routes.playback != nil, let initial = stream.initial, let latest = stream.previous {
            try emit("playbackProgress", "\(role) frames=\(latest.frames - initial.frames) "
                + "callbacks=\(latest.callbacks - initial.callbacks)")
            try check()
        }
    }

    private func publishStart(
        _ stream: OutputStream, seconds: Double, lastSink: Bool, bInitial: SilentTotals?
    ) throws {
        guard let initial = stream.initial, let latest = stream.previous,
              latest.frames > initial.frames, latest.callbacks > initial.callbacks
        else { throw SilentInterruption(issue: .output) }
        let start = OutputStart(
            destinationA: stream.destinationA, routes: routes, seconds: seconds,
            frames: latest.frames - initial.frames, callbacks: latest.callbacks - initial.callbacks)
        if lastSink {
            guard let initialB = bInitial,
                  let latestB = streams.first(where: { !$0.destinationA })?.previous,
                  latestB.frames > initialB.frames, latestB.callbacks > initialB.callbacks
            else { throw SilentInterruption(issue: .output) }
            try inputs?.append(
                withA: true, routes: start.routes, seconds: start.seconds,
                frames: latestB.frames - initialB.frames, callbacks: latestB.callbacks - initialB.callbacks)
        } else {
            try inputs?.append(
                withA: false, routes: start.routes, seconds: start.seconds,
                frames: start.frames, callbacks: start.callbacks)
        }
        starts.append(start)
    }
}
