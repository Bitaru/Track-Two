import Foundation

typealias BluetoothAuthorization = (TimeInterval, () -> Bool, () throws -> Void) throws -> (RunOutcome, String)
typealias AACPChannelOperation = (Selection, AACPStart, TimeInterval, () -> Bool, (String, String) throws -> Void)
    throws -> (RunOutcome, String)
typealias ConnectBOperation = (Selection, TimeInterval, () -> Bool, (String, String) throws -> Void)
    throws -> ConnectBResult
typealias ArbiterOperation = (ArbiterMode, Selection, TimeInterval, () -> Bool, (String, String) throws -> Void)
    throws -> (RunOutcome, String)

private struct BluetoothOperationResult {
    let outcome: RunOutcome
    let detail: String
    let observation: ConnectBSummary?

    init(_ outcome: RunOutcome, _ detail: String, _ observation: ConnectBSummary? = nil) {
        self.outcome = outcome
        self.detail = detail
        self.observation = observation
    }
}

struct BluetoothOperation {
    let store: RunStore
    let start: TimeInterval
    let deadline: TimeInterval
    let authorize: BluetoothAuthorization?
    let channel: AACPChannelOperation?
    let connectB: ConnectBOperation?
    let arbiter: ArbiterOperation?

    static func supports(_ command: String) -> Bool {
        command == "bluetooth-authorize" || command == "connect-b" || ArbiterMode(rawValue: command) != nil
            || AACPStart(rawValue: command) != nil
    }

    func run(
        monotonic: () -> TimeInterval, cancelled: () -> Bool, timedOut: () -> Bool,
        heartbeat: (UInt64, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        var sequence: UInt64 = 2
        var lastPulse = monotonic()
        let result: BluetoothOperationResult
        do {
            result = try perform(cancelled: cancelled, timedOut: timedOut) {
                let current = monotonic()
                guard current - lastPulse >= 1 else { return }
                sequence += 1
                try heartbeat(sequence, "running")
                lastPulse = current
            }
        } catch {
            result = BluetoothOperationResult(.error, "Bluetooth diagnostic failed")
        }
        if ArbiterMode(rawValue: store.request.command) != nil {
            if cancelled() { return try finish(.cancelled, "Cancelled. \(result.detail)") }
            if timedOut() { return try finish(.timedOut, "Worker deadline expired. \(result.detail)") }
            return try finish(result.outcome, result.detail)
        }
        if store.request.command == "connect-b" {
            if cancelled() {
                return try finish(
                    .cancelled, connectBDetail(ConnectBReason.cancelled.rawValue, result.observation, false))
            }
            if timedOut() {
                return try finish(
                    .timedOut, connectBDetail(ConnectBReason.deadline.rawValue, result.observation, false))
            }
            return try finish(result.outcome, connectBDetail(result.detail, result.observation, true))
        }
        return try finish(result.outcome, result.detail)
    }

    private func perform(
        cancelled: () -> Bool, timedOut: () -> Bool, pulse: () throws -> Void
    ) throws -> BluetoothOperationResult {
        let request = store.request
        if request.command == "bluetooth-authorize" {
            let result = try (authorize ?? BluetoothAccess.authorize)(deadline, cancelled, pulse)
            return BluetoothOperationResult(result.0, result.1)
        }
        guard let data = request.selectionJSON else { throw RunContractError.invalidIdentity }
        let selection = try JSONDecoder().decode(Selection.self, from: data)
        try AACPDiagnostic.validate(selection)
        func event(_ name: String, _ detail: String) throws {
            try store.appendEvent(name: name, detail: detail)
            try pulse()
        }
        if let mode = ArbiterMode(rawValue: request.command) {
            if cancelled() { return BluetoothOperationResult(.cancelled, "Cancelled") }
            if timedOut() { return BluetoothOperationResult(.timedOut, "Worker deadline expired") }
            let result = try (arbiter ?? ArbiterDiagnostic.run)(
                mode, selection, deadline, { cancelled() || timedOut() }, event)
            return BluetoothOperationResult(result.0, result.1)
        }
        if request.command == "connect-b" {
            if cancelled() { return BluetoothOperationResult(.cancelled, ConnectBReason.cancelled.rawValue) }
            if timedOut() { return BluetoothOperationResult(.timedOut, ConnectBReason.deadline.rawValue) }
            let result = try (connectB ?? ConnectBDiagnostic.run)(
                selection, deadline, { cancelled() || timedOut() }, event)
            return BluetoothOperationResult(result.outcome, result.reason.rawValue, result.observation)
        }
        guard let mode = AACPStart(rawValue: request.command) else { throw RunContractError.invalidIdentity }
        let result = try (channel ?? AACPDiagnostic.run)(
            selection, mode, min(deadline, start + 20), cancelled, event)
        return BluetoothOperationResult(result.0, result.1)
    }

    private func connectBDetail(_ reason: String, _ summary: ConnectBSummary?, _ current: Bool) -> String {
        guard let summary else { return reason }
        let routes = current && summary.routesStable ? "stable" : "not confirmed"
        let defaults = current && summary.defaultsStable ? "stable" : "not confirmed"
        var changed: [String] = []
        if summary.inputChanged { changed.append("input") }
        if summary.outputChanged { changed.append("output") }
        if summary.systemOutputChanged { changed.append("system output") }
        let changes =
            changed.isEmpty
            ? "No default changes observed."
            : "Defaults changed at least once: \(changed.joined(separator: ", ")); "
                + "A later reversal does not clear this change."
        return "\(reason) Routes: \(routes). Current defaults: \(defaults). \(changes)"
    }
}
