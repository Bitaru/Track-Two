import Foundation

extension OutputMonitor {
    func emit(_ kind: String, _ detail: String) throws {
        do { try event?(kind, detail) } catch { throw SilentEventError(underlying: error) }
    }

    func report(_ kind: String, _ detail: String) {
        do { try emit(kind, detail) } catch let failure as SilentEventError {
            if escaped == nil { escaped = failure.underlying }
        } catch {
            if escaped == nil { escaped = error }
        }
    }

    func withMediaReturnDiagnostic(when enabled: () -> Bool, operation: () throws -> Void) throws {
        do { try operation() } catch {
            if enabled() { mediaReturnFailure(error) }
            throw error
        }
    }

    private func routeReason(_ failure: String?, error: Error) -> String {
        switch failure {
        case "busy": return "busy"
        case "format": return "format"
        case "identity", "disconnected": return "identity"
        case "quiescing": return "quiescing"
        default: break
        }
        switch error as? SilentRoutes.Blocked {
        case .deviceChanged, .selection: return "identity"
        case .formatChanged: return "format"
        case .quiescing: return "quiescing"
        case .busy: return "busy"
        default: return "readFailure"
        }
    }

    private func mediaReturnFailure(_ error: Error) {
        if error is SilentEventError { return }
        if case .cancelled? = error as? IndependentCapture.Problem { return }
        let routes = transport.routes
        let reason: String
        if let specific = routes.mediaReturnReason, specific != "same" {
            reason = specific
        } else if routes.defaultFailure != nil || (error as? SilentRoutes.Blocked) == .defaultsChanged {
            reason = "defaults"
        } else {
            reason = routeReason(routes.routeFailure, error: error)
        }
        let role = routes.mediaReturnRole.map { " role=\($0)" } ?? ""
        try? emit("mediaReturnDiagnostic",
                  "stage=readiness reason=\(reason)\(role) interruptions=\(routes.mediaReturnInterruptions)")
    }
}
