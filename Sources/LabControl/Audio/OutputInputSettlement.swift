import Foundation

extension OutputInputs {
    var hasStageProgress: Bool {
        (!activeA || dueSamplesA >= 2) && (!activeB || dueSamplesB >= 2)
    }

    func requireStageProgress() throws {
        if activeB && dueSamplesB < 2 {
            capture(.bInput, .noProgress)
            throw SilentInterruption(issue: .input)
        }
        if activeA && dueSamplesA < 2 {
            capture(.aInput, .noProgress)
            throw SilentInterruption(issue: .input)
        }
    }

    func settlementSample(
        _ source: StagedCapture.Source, startup: any SettlingInputSession, due: Bool
    ) throws -> StartupInputSample {
        try source.session.check()
        let sample = try startup.pollStartup(
            uid: source.uid, elapsed: source.adapter.now() - source.startTime, due: due)
        try DualCapture.validate(sample.report, uid: source.uid)
        return sample
    }

    func settlementPrevious(
        _ source: StagedCapture.Source, sample: StartupInputSample, role: InputFailure.Role,
        previous: IndependentCaptureReport
    ) throws -> IndependentCaptureReport {
        let generation = role == .aInput ? generationA : generationB
        if let generation, sample.generation < generation {
            capture(role, .invalidCounters)
            throw SilentInterruption(issue: .input)
        }
        guard generation != sample.generation else { return previous }
        if role == .aInput { generationA = sample.generation } else { generationB = sample.generation }
        resetCounts(role: role)
        let report = sample.report
        return IndependentCaptureReport(
            requestedUID: report.requestedUID, resolvedUniqueID: report.resolvedUniqueID,
            resolvedName: report.resolvedName, backend: report.backend,
            sampleBuffers: 0, frames: 0, zeroSamples: 0, nonzeroSamples: 0,
            rms: 0, peak: 0, observedFormat: nil, completedSeconds: report.completedSeconds,
            disposition: report.disposition, limitations: report.limitations)
    }
}

extension OutputMonitor {
    func samplePaths(_ value: SilentRoutes.Snapshot, due: Bool, started: Double) throws {
        for stream in streams where stream.active {
            try sample(stream, snapshot: value, requireProgress: due)
        }
        if let inputs {
            currentIssue = .input
            try inputs.sampleAll(requireProgress: due)
        }
        sampledAt = transport.now()
        guard sampledAt - started <= 0.35 else { throw SilentInterruption(issue: .timing) }
    }

    func monitor(seconds: Double) throws -> Double {
        let start = transport.now()
        let end = start + seconds
        var stagnant = 0
        while transport.now() < end {
            let before = transport.now()
            try poll(forceInspection: false)
            let remaining = end - transport.now()
            if remaining > 0 { transport.sleep(min(0.02, remaining)) }
            stagnant = transport.now() == before ? stagnant + 1 : 0
            guard stagnant < 100 else { throw SilentInterruption(issue: .timing) }
        }
        try poll(forceInspection: true, finalSample: true)
        let duration = ((transport.now() - start) * 1_000_000_000).rounded() / 1_000_000_000
        guard duration >= seconds, duration <= seconds + 0.35 else {
            throw SilentInterruption(issue: .timing)
        }
        return duration
    }

    func listeningMonitor(minimum: Double, limit: Double, settleDefaults: Bool = false) throws -> Double {
        let start = transport.now()
        let deadline = start + limit
        var samples = 0
        var stagnant = 0
        while true {
            let before = transport.now()
            let previousSample = sampledAt
            try poll(forceInspection: false)
            if sampledAt > previousSample { samples += 1 }
            let time = transport.now()
            let ready = time - start >= minimum && samples >= 2
                && (inputs?.hasStageProgress ?? true)
                && (inputs?.hasStageSignal ?? true)
                && (inputs?.hasSettledInputs ?? true)
                && (!settleDefaults || transport.routes.bridgeDefaultsReady)
                && (transport.routes.playback?.ready ?? true)
            if ready {
                try poll(forceInspection: true)
                if (inputs?.hasStageProgress ?? true)
                    && (inputs?.hasStageSignal ?? true)
                    && (inputs?.hasSettledInputs ?? true)
                    && (!settleDefaults || transport.routes.bridgeDefaultsReady)
                    && (transport.routes.playback?.ready ?? true) {
                    return ((transport.now() - start) * 1_000_000_000).rounded() / 1_000_000_000
                }
            }
            if time >= deadline {
                try inputs?.requireStageSignal()
                try inputs?.requireSettledInputs()
                try inputs?.requireStageProgress()
                if settleDefaults && !transport.routes.bridgeDefaultsReady {
                    currentIssue = .route
                    try finishStartupDefaults()
                    throw SilentInterruption(issue: .route)
                }
                throw SilentInterruption(issue: .output)
            }
            transport.sleep(min(0.02, deadline - time))
            stagnant = transport.now() == before ? stagnant + 1 : 0
            guard stagnant < 100 else { throw SilentInterruption(issue: .timing) }
        }
    }

    func inputStage(seconds: Double) throws {
        guard let stream = streams.first, let initial = stream.previous else {
            throw SilentInterruption(issue: .output)
        }
        let duration = try listening
            ? listeningMonitor(minimum: seconds, limit: 10)
            : monitor(seconds: seconds)
        try inputs?.requireSettledInputs()
        guard let latest = stream.previous, latest.frames > initial.frames,
              latest.callbacks > initial.callbacks
        else { throw SilentInterruption(issue: .output) }
        try inputs?.append(
            withA: true, routes: routes, seconds: duration,
            frames: latest.frames - initial.frames, callbacks: latest.callbacks - initial.callbacks)
    }
}
