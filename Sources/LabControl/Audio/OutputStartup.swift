import ConversationCore
import Foundation

extension OutputMonitor {
    func handoff(_ body: (any VoiceTransport) throws -> Void) throws {
        inputs?.endWarmup()
        var handedOff = false
        do {
            try stage(recovery ? "monitoring" : "routing")
            try transport.routes.playback?.stage("active")
            try check()
            if transport.routes.playback != nil {
                _ = try inspect()
                try check()
            }
            handedOff = true
            try body(self)
            try poll(forceInspection: true)
        } catch let failure as SilentEventError {
            throw failure
        } catch IndependentCapture.Problem.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch is VoiceTransportFailure {
            throw VoiceTransportFailure()
        } catch {
            if !handedOff && transport.routes.playback != nil { throw error }
            throw VoiceBodyFailure(underlying: error)
        }
    }

    func reportTeardownContext() {
        let trigger: String
        if issue != nil || inputs?.failure != nil {
            trigger = "fault"
        } else if case .cancelled = escaped as? IndependentCapture.Problem {
            trigger = "cancel"
        } else if escaped != nil {
            trigger = "fault"
        } else {
            trigger = "normal"
        }
        let stop = localStopSucceeded ? "succeeded" : "failed"
        try? emit("teardownContext", "trigger=\(trigger) localStop=\(stop)")
    }

    func beginStartupProfile(first: Bool) throws {
        if !first && (bridge || recovery) {
            trackingStartupProfile = true
            try observeStartupProfile()
        }
    }

    func startStartupInput(_ inputs: OutputInputs, first: Bool) throws {
        do {
            try inputs.start(first: first)
        } catch {
            if trackingStartupProfile { try observeStartupProfile() }
            throw error
        }
        if !first && (bridge || (recovery && transport.routes.commitAlignment != nil)) {
            let isRecovery = recovery
            transport.routes.beginBridgeDefaults(now: transport.now, event: { [weak self] detail in
                guard let self else { return }
                try self.emit(isRecovery ? "startupDefaults" : "bridgeDefaults", detail)
            }, recovery: isRecovery)
        }
        if trackingStartupProfile { try observeStartupProfile() }
    }

    func observeStartupProfile() throws {
        guard let probe = transport.routes.startupProbe,
            let endpoint = transport.endpoints["bOutput"] else {
            if transport.routes.recoveryRestart { throw SilentInterruption(issue: .route) }
            return
        }
        let profile = probe.profile(endpoint.deviceID)
        let value = profile.rawValue
        if value != startupProfile {
            startupProfile = value
            try emit("routeProfileB", value)
        }
        if transport.routes.recoveryRestart && profile != .media && profile != .voice {
            throw SilentInterruption(issue: .route)
        }
    }

    func finishStartupDefaults() throws {
        do {
            try transport.routes.finishBridgeDefaults()
        } catch {
            reportRouteFailure(error, cleanup: false)
            throw error
        }
    }

    func reportRead(_ failure: RecoveryReadFailure, phase: String) {
        let roles = ["aInput", "aOutput", "bInput", "bOutput"].filter {
            failure.deviceID != nil && transport.endpoints[$0]?.deviceID == failure.deviceID
        }
        let role = roles.count == 1 ? roles[0] : "unknown"
        report("recoveryRead", "phase=\(phase) role=\(role) selector=\(failure.selector) status=\(failure.status)")
    }

    func reportRouteFailure(_ error: Error, cleanup: Bool) {
        let detail: String?
        if let failure = error as? RecoveryReadFailure {
            detail = recovery ? RecoveryRouteFault.readDetail(failure) ?? "read" : "read"
        } else if let fault = error as? RecoveryRouteFault {
            detail = fault.detail
        } else if let blocked = error as? SilentRoutes.Blocked {
            switch blocked {
            case .defaultsChanged:
                detail = transport.routes.defaultFailure
            case .deviceChanged:
                detail = transport.routes.routeFailure
            case .busy:
                detail = transport.routes.routeFailure == "busy" ? "busy" : nil
            case .formatChanged:
                detail = transport.routes.routeFailure == "format" ? "format" : nil
            case .quiescing:
                detail = transport.routes.routeFailure == "quiescing" ? "quiescing" : nil
            case .selection:
                detail = transport.routes.routeFailure
            }
        } else {
            detail = transport.routes.defaultFailure == "unavailable" ? "unavailable" : nil
        }
        if let detail { report(cleanup ? "cleanupRouteFailure" : "routeFailure", detail) }
    }
}
