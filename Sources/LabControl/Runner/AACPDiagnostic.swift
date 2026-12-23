import Foundation

enum AACPStart: String {
    case disconnected = "aacp-channel"
    case connected = "aacp-connected"
}

// Dependencies keep the timing and route state machine testable without Bluetooth hardware.
struct AACPEnvironment {
    var now: () -> TimeInterval
    var pump: (TimeInterval) -> Void
    var authorized: () -> Bool
    var routes: () throws -> [Endpoint]
    var defaults: () throws -> AudioDefaults
    var idle: (Endpoint) throws -> Bool
    var start: (String, AACPStart) -> String?
    var state: () -> AACPLinkState
    var close: () -> Bool
}

enum AACPDiagnostic {
    fileprivate static func address(_ input: String, _ output: String) -> String? {
        guard input.hasSuffix(":input"), output.hasSuffix(":output") else { return nil }
        let inputAddress = String(input.dropLast(":input".count))
        let outputAddress = String(output.dropLast(":output".count))
        guard inputAddress == outputAddress, AirPodsLink.validAddress(inputAddress) else { return nil }
        return inputAddress
    }

    static func validate(_ selection: Selection) throws {
        guard selection.schemaVersion == 1,
              let addressA = address(selection.participantA.inputUID, selection.participantA.outputUID),
              let addressB = address(selection.participantB.inputUID, selection.participantB.outputUID),
              addressA != addressB else { throw RunContractError.invalidIdentity }
    }

    static func run(selection: Selection, start: AACPStart, deadline: TimeInterval, cancelled: () -> Bool,
                    event: (String, String) throws -> Void) throws -> (RunOutcome, String) {
        let link = AirPodsLink()
        let environment = AACPEnvironment(
            now: { ProcessInfo.processInfo.systemUptime },
            pump: { interval in
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: interval))
            },
            authorized: { BluetoothAccess.authorized }, routes: { try inventory() },
            defaults: { try audioDefaults() }, idle: { try $0.isIdle() },
            start: { link.start(address: $0, start: $1) }, state: { link.state }, close: { link.closeOwned() }
        )
        let result = Result {
            try run(selection: selection, start: start, deadline: deadline, cancelled: cancelled,
                    event: event, environment: environment)
        }
        // Unregister even if progress publication failed. Keep file I/O off the Bluetooth callbacks.
        let details = link.finishTrace()
        let outcome = try result.get()
        for detail in details { try event("channelTrace", detail) }
        return outcome
    }

    static func run(selection: Selection, start: AACPStart, deadline: TimeInterval, cancelled: () -> Bool,
                    event: (String, String) throws -> Void,
                    environment: AACPEnvironment) throws -> (RunOutcome, String) {
        try validate(selection)
        let diagnostic = Diagnostic(selection: selection, start: start, deadline: deadline, environment: environment)
        return try diagnostic.run(cancelled: cancelled, event: event)
    }

}

    private final class Diagnostic {
        let selection: Selection
        let start: AACPStart
        let environment: AACPEnvironment
        let began: TimeInterval
        let end: TimeInterval
        let workEnd: TimeInterval
        var initialDefaults: AudioDefaults?
        var initialB: [Endpoint] = []
        var initialA: [Endpoint]?
        var stableA: [Endpoint]?
        var openedAt: TimeInterval?
        var sawParticipantA = false
        var stableAt: TimeInterval?
        var requestedAt: TimeInterval = 0
        var lastEvent: TimeInterval = 0

        init(selection: Selection, start: AACPStart, deadline: TimeInterval, environment: AACPEnvironment) {
            self.selection = selection
            self.start = start
            self.environment = environment
            began = environment.now()
            end = min(deadline, began + 20)
            workEnd = end - 0.75
            lastEvent = began
        }

        func elapsed() -> String {
            String(format: "%.2f", max(0, environment.now() - began))
        }

        func stop(cancelled: () -> Bool, limit: TimeInterval) -> (RunOutcome, String)? {
            if cancelled() { return (.cancelled, "Cancelled at \(elapsed()) s.") }
            if environment.now() >= limit { return (.timedOut, "Diagnostic deadline reached at \(elapsed()) s.") }
            return nil
        }

        func pair(_ pair: Selection.Pair, in devices: [Endpoint]) -> [Endpoint]? {
            func endpoint(_ uid: String, input: Bool) -> Endpoint? {
                let matches = devices.filter { $0.uid == uid }
                guard matches.count == 1, let match = matches.first, match.isBluetooth,
                      (input ? match.inputChannels : match.outputChannels) > 0 else { return nil }
                return match
            }
            guard let input = endpoint(pair.inputUID, input: true),
                  let output = endpoint(pair.outputUID, input: false) else { return nil }
            return [input, output]
        }

        func sameIDs(_ first: [Endpoint], _ second: [Endpoint]) -> Bool {
            first.count == second.count && zip(first, second).allSatisfy { $0.deviceID == $1.deviceID }
        }

        func idle(_ devices: [Endpoint]) throws -> Bool {
            for device in devices where try !environment.idle(device) { return false }
            return true
        }

        func preflight() -> (RunOutcome, String)? {
            guard environment.authorized() else {
                return (.pending, "Authorize Bluetooth access before running this diagnostic.")
            }
            do {
                let devices = try environment.routes()
                if start == .disconnected {
                    guard !devices.contains(where: {
                        $0.uid == selection.participantA.inputUID || $0.uid == selection.participantA.outputUID
                    }) else { return (.pending, "Disconnect participant A before the diagnostic.") }
                } else {
                    guard let found = pair(selection.participantA, in: devices), try idle(found) else {
                        return (.pending, "Connect participant A and leave both directions idle.")
                    }
                    initialA = found
                }
                guard let found = pair(selection.participantB, in: devices), try idle(found) else {
                    return (.pending, "Connect participant B and leave both directions idle.")
                }
                initialB = found
                initialDefaults = try environment.defaults()
            } catch {
                return (.pending, "Audio routes could not be inspected; check the selected devices.")
            }
            return nil
        }

        func observeState(now: TimeInterval, event: (String, String) throws -> Void) throws -> (RunOutcome, String)? {
            switch environment.state() {
            case .failed(let code):
                return (.failed, "Channel opening failed with code \(code) at \(elapsed()) s.")
            case .ambiguous:
                return (.failed, "Channel ownership is ambiguous at \(elapsed()) s.")
            case .closed:
                return (.failed, "Channel closed unexpectedly at \(elapsed()) s.")
            case .waiting:
                if openedAt != nil { return (.failed, "Channel state was lost at \(elapsed()) s.") }
                if now - requestedAt >= 5 { return (.timedOut, "No channel-open callback within five seconds.") }
            case .open:
                if openedAt == nil {
                    try event("progress", "Channel-open completion observed at \(elapsed()) s.")
                    guard now - requestedAt <= 5 else {
                        return (.timedOut, "Channel-open callback arrived after five seconds.")
                    }
                    openedAt = now
                }
            }
            return nil
        }

        func inspectRoutes(now: TimeInterval) throws -> (RunOutcome, String)? {
            let devices = try environment.routes()
            if devices.contains(where: {
                $0.uid == selection.participantA.inputUID || $0.uid == selection.participantA.outputUID
            }) { sawParticipantA = true }
            guard try environment.defaults() == initialDefaults else {
                return (.failed, "An audio default changed at \(elapsed()) s; restore it manually.")
            }
            guard let currentB = pair(selection.participantB, in: devices), sameIDs(initialB, currentB),
                  try idle(currentB) else {
                return (.failed, "Participant B changed, disappeared, or became busy at \(elapsed()) s.")
            }
            if let initialA {
                guard let currentA = pair(selection.participantA, in: devices), sameIDs(initialA, currentA),
                      try idle(currentA) else {
                    return (.failed, "Participant A changed, disappeared, or became busy at \(elapsed()) s.")
                }
                guard let openedAt else { return nil }
                if stableAt == nil { stableAt = openedAt }
                if now - openedAt >= 10 {
                    return (.passed, "Channel and four idle routes remained stable for 10 seconds.")
                }
                return nil
            }
            guard openedAt != nil else { return nil }
            guard let currentA = pair(selection.participantA, in: devices) else {
                if stableA != nil { return (.failed, "Participant A route disappeared at \(elapsed()) s.") }
                return nil
            }
            guard try idle(currentA) else { return (.failed, "Participant A became busy at \(elapsed()) s.") }
            if let previous = stableA {
                guard sameIDs(previous, currentA) else {
                    return (.failed, "Participant A route changed at \(elapsed()) s.")
                }
            } else {
                stableA = currentA
                stableAt = now
            }
            if let stableAt, now - stableAt >= 10 {
                return (.passed, "Channel and four idle routes remained stable for 10 seconds.")
            }
            return nil
        }

        func monitor(cancelled: () -> Bool, event: (String, String) throws -> Void) throws -> (RunOutcome, String) {
            while true {
                if let result = stop(cancelled: cancelled, limit: workEnd) { return result }
                let now = environment.now()
                if let result = try observeState(now: now, event: event) { return result }
                let previouslyStable = stableAt != nil
                let routeResult: (RunOutcome, String)?
                do {
                    routeResult = try inspectRoutes(now: now)
                } catch {
                    return (.failed, "Audio routes could not be inspected at \(elapsed()) s.")
                }
                if !previouslyStable && stableAt != nil {
                    try event("progress", "All four idle Bluetooth directions resolved at \(elapsed()) s.")
                }
                if let routeResult { return routeResult }
                if let stopped = stop(cancelled: cancelled, limit: workEnd) { return stopped }
                if now - lastEvent >= 1 {
                    try event("progress", "Channel diagnostic active at \(elapsed()) s.")
                    lastEvent = now
                }
                environment.pump(min(0.1, max(0, workEnd - environment.now())))
            }
        }

        func postcheck() -> String? {
            do {
                let devices = try environment.routes()
                guard try environment.defaults() == initialDefaults else { return "Audio defaults changed." }
                guard let currentB = pair(selection.participantB, in: devices), sameIDs(initialB, currentB),
                      try idle(currentB) else { return "Participant B routes are not stable and idle." }
                let presentA = devices.contains {
                    $0.uid == selection.participantA.inputUID || $0.uid == selection.participantA.outputUID
                }
                guard presentA else {
                    if initialA != nil { return "Participant A routes are absent." }
                    if openedAt != nil { return "Participant A routes are absent after channel open." }
                    return sawParticipantA ? "Participant A routes are absent; channel open did not complete." :
                        "No participant A routes were ever observed; channel open did not complete."
                }
                guard let currentA = pair(selection.participantA, in: devices), try idle(currentA),
                      let expectedA = initialA ?? stableA, sameIDs(expectedA, currentA) else {
                    return "Participant A routes are not stable and idle."
                }
                return nil
            } catch { return "Audio routes could not be inspected." }
        }

        func cleanup(result: (RunOutcome, String), thrown: Error?, cancelled: () -> Bool,
                     event: (String, String) throws -> Void) throws -> (RunOutcome, String) {
            var publicationError = thrown
            do { try event("progress", "Requesting channel cleanup at \(elapsed()) s.") } catch {
                if publicationError == nil { publicationError = error }
            }
            let cleanupEnd = min(end, environment.now() + 0.75)
            var reportedLateOpen = openedAt != nil
            func observeLateOpen() {
                if !reportedLateOpen, environment.state() == .open {
                    reportedLateOpen = true
                    do {
                        try event("progress", "Late channel-open completion observed at \(elapsed()) s.")
                    } catch { if publicationError == nil { publicationError = error } }
                }
            }
            observeLateOpen()
            var routeIssue = initialA == nil ? nil : postcheck()
            var closed = environment.close()
            while !closed && environment.now() < cleanupEnd {
                environment.pump(min(0.1, max(0, cleanupEnd - environment.now())))
                observeLateOpen()
                if initialA != nil, routeIssue == nil { routeIssue = postcheck() }
                closed = environment.close()
            }
            observeLateOpen()
            if result.0 == .passed && environment.state() != .closed { closed = false }
            let finalIssue = postcheck()
            let issue = routeIssue ?? finalIssue
            do {
                let status = closed ? "confirmed" : "unresolved"
                let routeStatus = (issue ?? "passed").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                try event("progress", "Channel cleanup \(status); route postcheck " +
                          "\(routeStatus) at \(elapsed()) s.")
            } catch { if publicationError == nil { publicationError = error } }
            if let publicationError { throw publicationError }
            if let stopped = stop(cancelled: cancelled, limit: end) {
                return (stopped.0, "\(stopped.1) Prior result: \(result.1)")
            }
            guard closed, issue == nil else {
                let outcome: RunOutcome = result.0 == .cancelled || result.0 == .timedOut ? result.0 : .pending
                let detail = (issue ?? "closure not observed").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return (outcome, "Cleanup or route postcheck is inconclusive: \(detail). Prior result: \(result.1)")
            }
            return (result.0, "\(result.1) Cleanup and route postcheck confirmed at \(elapsed()) s.")
        }

        func run(cancelled: () -> Bool, event: (String, String) throws -> Void) throws -> (RunOutcome, String) {
            if let result = stop(cancelled: cancelled, limit: workEnd) { return result }
            if let result = preflight() { return result }
            if let result = stop(cancelled: cancelled, limit: workEnd) { return result }
            try event("progress", "Preflight complete at \(elapsed()) s; requesting one channel.")
            if start == .connected {
                do {
                    if let issue = try inspectRoutes(now: environment.now()) {
                        return (.pending, "Channel request was not submitted: \(issue.1)")
                    }
                } catch {
                    return (.pending, "Channel request was not submitted: audio routes could not be inspected.")
                }
                if let result = stop(cancelled: cancelled, limit: workEnd) { return result }
            }
            requestedAt = environment.now()
            guard let target = AACPDiagnostic.address(selection.participantA.inputUID,
                                                      selection.participantA.outputUID) else {
                throw RunContractError.invalidIdentity
            }
            if let reason = environment.start(target, start) {
                return (.pending, "Channel request was not submitted: \(reason)")
            }
            var result: (RunOutcome, String) = (.failed, "Channel diagnostic did not complete.")
            var thrown: Error?
            do { result = try monitor(cancelled: cancelled, event: event) } catch { thrown = error }
            return try cleanup(result: result, thrown: thrown, cancelled: cancelled, event: event)
        }
    }
