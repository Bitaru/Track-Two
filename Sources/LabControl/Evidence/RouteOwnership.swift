import Foundation

/// Offline evidence from a filtered, chronological log stream. States are observations, not stability claims.
public enum RouteOwnership {
    public struct Role: Encodable {
        public let state: String
        public let acquired: Int
        public let relinquished: Int
    }

    public struct Report: Encodable {
        public let status: String
        public let participantA: Role
        public let participantB: Role
    }

    public enum Problem: Error { case invalidConfiguration, invalidStream }

    public static func analyze(selection: Selection, input: FileHandle) throws -> Report {
        try read(selection: selection) { try input.read(upToCount: 8192) }
    }

    static func read(selection: Selection, next: () throws -> Data?) throws -> Report {
        guard let pairA = canonical(selection.participantA), let pairB = canonical(selection.participantB) else {
            throw Problem.invalidConfiguration
        }
        let canonicalSelection = Selection(schemaVersion: selection.schemaVersion,
                                           participantA: pairA, participantB: pairB)
        do { try AACPDiagnostic.validate(canonicalSelection) } catch { throw Problem.invalidConfiguration }
        guard let addressA = normalize(String(pairA.inputUID.dropLast(6))),
              let addressB = normalize(String(pairB.inputUID.dropLast(6))) else {
            throw Problem.invalidConfiguration
        }
        var stream = OwnershipStream(addressA: addressA, addressB: addressB)
        var total = 0
        let problem = try VoiceCounters.frame(next: {
            let chunk = try next()
            total += chunk?.count ?? 0
            if total > 4_194_304 { throw Problem.invalidStream }
            return chunk
        }, consume: { line in
            stream.consume(line) ? nil : .invalidRecord
        })
        guard problem == nil else { throw Problem.invalidStream }
        return stream.report
    }

    private static func canonical(_ pair: Selection.Pair) -> Selection.Pair? {
        func uid(_ value: String, suffix: String) -> String? {
            guard value.hasSuffix(suffix), let address = normalize(String(value.dropLast(suffix.count))) else {
                return nil
            }
            let bytes = Array(address)
            let parts = stride(from: 0, to: 12, by: 2).map { String(bytes[$0...($0 + 1)]) }
            return parts.joined(separator: "-") + suffix
        }
        guard let input = uid(pair.inputUID, suffix: ":input"),
              let output = uid(pair.outputUID, suffix: ":output") else { return nil }
        return .init(inputUID: input, outputUID: output)
    }

    fileprivate static func normalize(_ value: String) -> String? {
        let bytes = Array(value.utf8)
        let hex: [UInt8]
        if bytes.count == 12 {
            hex = bytes
        } else if bytes.count == 17, bytes[2] == 45 || bytes[2] == 58 {
            let separator = bytes[2]
            guard [5, 8, 11, 14].allSatisfy({ bytes[$0] == separator }) else { return nil }
            hex = bytes.enumerated().filter { $0.offset % 3 != 2 }.map(\.element)
        } else { return nil }
        guard hex.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return String(bytes: hex, encoding: .utf8)?.uppercased()
    }
}

private struct OwnershipStream {
    private struct Event: Decodable {
        let processImagePath: String
        let machTimestamp: UInt64
        let eventMessage: String
    }

    private struct State {
        var owned: Bool?
        var acquired = 0
        var relinquished = 0
        var timestamp: UInt64?
        var transitionCounted = false

        mutating func observe(old: Bool?, new: Bool, at time: UInt64) -> Bool {
            guard timestamp != time || owned == new else { return false }
            if owned != new {
                transitionCounted = owned != nil || old != nil
                if transitionCounted {
                    if new { acquired += 1 } else { relinquished += 1 }
                }
            } else if old != nil && !transitionCounted {
                if new { acquired += 1 } else { relinquished += 1 }
                transitionCounted = true
            }
            owned = new
            timestamp = time
            return true
        }

        var role: RouteOwnership.Role {
            .init(state: owned.map { $0 ? "owned" : "notOwned" } ?? "unobserved",
                  acquired: acquired, relinquished: relinquished)
        }
    }

    let addressA: String
    let addressB: String
    private var stateA = State()
    private var stateB = State()
    private var last: UInt64?
    private var count = 0
    private var finished = false

    init(addressA: String, addressB: String) {
        self.addressA = addressA
        self.addressB = addressB
    }

    var report: RouteOwnership.Report {
        .init(status: stateA.owned == nil && stateB.owned == nil ? "NO_EVIDENCE" : "OBSERVED",
              participantA: stateA.role, participantB: stateB.role)
    }

    mutating func consume(_ line: Data) -> Bool {
        guard !finished else { return false }
        let decoder = JSONDecoder()
        guard let event = try? decoder.decode(Event.self, from: line) else {
            guard let footer = try? decoder.decode([String: Int].self, from: line),
                  footer.count == 2, footer["finished"] == 1, footer["count"] == count else { return false }
            finished = true
            return true
        }
        guard ["/usr/libexec/audioaccessoryd", "/System/Library/CoreServices/audioaccessoryd"]
            .contains(event.processImagePath), event.machTimestamp > 0,
              last.map({ event.machTimestamp >= $0 }) ?? true else { return false }
        last = event.machTimestamp
        count += 1
        guard let signal = Self.signal(event.eventMessage) else { return true }
        if signal.address == addressA {
            return stateA.observe(old: signal.old, new: signal.new, at: event.machTimestamp)
        }
        if signal.address == addressB {
            return stateB.observe(old: signal.old, new: signal.new, at: event.machTimestamp)
        }
        return true
    }

    private struct Signal {
        let address: String
        let old: Bool?
        let new: Bool
    }

    private static func signal(_ message: String) -> Signal? {
        let fields = message.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let address: String
        let old: Bool?
        let new: Bool
        if fields.count == 8, Array(fields[0...4]) == ["OwnershipChanged:", "Received", "AACP", "message.", "Wx"],
           fields[6] == "isOwned", let value = boolean(fields[7]) {
            address = fields[5]
            old = nil
            new = value
        } else if fields.count == 7, Array(fields[0...2]) == ["Updating", "Wx", "ownership"],
                  fields[5] == "->", let from = boolean(fields[4]), let target = boolean(fields[6]),
                  from != target {
            address = fields[3]
            old = from
            new = target
        } else { return nil }
        guard let normalized = RouteOwnership.normalize(address) else { return nil }
        return Signal(address: normalized, old: old, new: new)
    }

    private static func boolean(_ value: String) -> Bool? {
        switch value {
        case "yes": true
        case "no": false
        default: nil
        }
    }
}
