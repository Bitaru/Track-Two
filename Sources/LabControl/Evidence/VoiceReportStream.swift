import Foundation

struct VoiceReportStream {
    private typealias Problem = VoiceCounters.Problem
    private typealias Event = VoiceCounters.Event
    private typealias Timeline = VoiceCounters.Timeline
    private typealias Window = VoiceCounters.Window

    private enum State {
        case alignment(VoiceAlignment)
        case bindings(VoiceBindings)
    }

    private struct Pending {
        let base: UInt16?
        let interval: UInt8?
        let start: UInt64
        var voice: UInt16?
        var first: Window?
    }

    private enum KindKey: String, CodingKey {
        case eventType, machTimestamp, participant, handle, frames, nonzeroSamples, connected
    }

    private struct Kind: Decodable {
        let eventType: String?
        let machTimestamp: UInt64?
        let hasMarkerFields: Bool
        let hasConnected: Bool

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: KindKey.self)
            eventType = try fields.decodeIfPresent(String.self, forKey: .eventType)
            machTimestamp = try fields.decodeIfPresent(UInt64.self, forKey: .machTimestamp)
            hasMarkerFields = fields.contains(.participant) || fields.contains(.handle)
                || fields.contains(.frames) || fields.contains(.nonzeroSamples)
            hasConnected = fields.contains(.connected)
        }
    }

    private let usPerTick: Double
    private var state: State
    private var process: Int32?
    private var origin: UInt64?
    private var last: UInt64 = 0
    private var pending: [UInt64: Pending] = [:]
    private var count = 0
    private var finished = false
    private var ended = false

    init(usPerTick: Double, bindings: Bool?) {
        self.usPerTick = usPerTick
        if let bindings {
            state = .bindings(VoiceBindings(timeline: bindings))
        } else {
            state = .alignment(VoiceAlignment())
        }
    }

    func alignmentReport(_ problem: VoiceCounters.Problem?) -> VoiceAlignment.Report {
        guard case let .alignment(alignment) = state else { preconditionFailure("Wrong stream mode") }
        return alignment.report(origin: origin ?? 0, usPerTick: usPerTick, problem: problem)
    }

    func bindingsReport(_ problem: VoiceCounters.Problem?) -> VoiceBindings.Report {
        guard case let .bindings(bindings) = state else { preconditionFailure("Wrong stream mode") }
        return bindings.report(origin: origin ?? 0, usPerTick: usPerTick, problem: problem)
    }

    mutating func read(next: () throws -> Data?) rethrows -> VoiceCounters.Problem? {
        guard usPerTick.isFinite, usPerTick > 0 else { return .invalidTime }
        let decoder = JSONDecoder()
        let problem = try VoiceCounters.frame(next: next) { line in
            do {
                try consume(line, decoder: decoder)
                return nil
            } catch {
                return error as? VoiceCounters.Problem ?? .invalidRecord
            }
        }
        if let problem { return problem }
        if !pending.isEmpty { return .incompleteGroup }
        if count == 0 { return .noReports }
        return finished ? nil : .interruptedStream
    }

    private mutating func checkTime(_ now: UInt64) throws(Problem) {
        guard now >= last else { throw Problem.invalidTime }
        let base = origin ?? now
        guard Double(now - base) * usPerTick <= 30_000_000 else { throw Problem.inputLimit }
        origin = base
        last = now
    }

    private mutating func consume(_ line: Data, decoder: JSONDecoder) throws(Problem) {
        guard !finished else { throw Problem.interruptedStream }
        guard let kind = try? decoder.decode(Kind.self, from: line) else { throw Problem.invalidRecord }
        guard let eventType = kind.eventType else { return try footer(line, decoder: decoder) }
        if eventType != "logEvent" {
            return try marker(line, kind: kind, eventType: eventType, decoder: decoder)
        }
        guard !kind.hasMarkerFields, !(isBindings && kind.hasConnected),
              let event = try? decoder.decode(Event.self, from: line) else { throw Problem.invalidRecord }
        guard !ended else { throw Problem.invalidBinding }
        try consume(event)
    }

    private var isBindings: Bool {
        if case .bindings = state { return true }
        return false
    }

    private mutating func footer(_ line: Data, decoder: JSONDecoder) throws(Problem) {
        guard let footer = try? decoder.decode([String: Int].self, from: line),
              footer.count == 2, footer["finished"] == 1, let footerCount = footer["count"] else {
            throw Problem.invalidRecord
        }
        guard pending.isEmpty else { throw Problem.incompleteGroup }
        guard footerCount == count * (isBindings ? 4 : 3) else { throw Problem.interruptedStream }
        finished = true
    }

    private mutating func marker(_ line: Data, kind: Kind, eventType: String,
                                 decoder: JSONDecoder) throws(Problem) {
        guard let now = kind.machTimestamp else { throw Problem.invalidMarker }
        try checkTime(now)
        switch state {
        case .alignment(var alignment):
            defer { state = .alignment(alignment) }
            _ = try alignment.mark(line, decoder: decoder)
        case .bindings(var bindings):
            if eventType == "baseStart" || eventType == "baseEnd" {
                guard pending.isEmpty else { throw Problem.invalidBinding }
            }
            defer { state = .bindings(bindings) }
            try bindings.mark(line, eventType: eventType, decoder: decoder)
            if eventType == "baseEnd" { ended = true }
        }
    }

    private mutating func consume(_ event: Event) throws(Problem) {
        try Timeline.validate(event)
        if let process, process != event.processID { throw Problem.interruptedStream }
        process = event.processID
        let now = event.machTimestamp
        try checkTime(now)
        if isBindings, event.eventMessage.hasPrefix("  loggingIntervalInSeconds ") {
            return try beginBinding(event)
        }
        if !isBindings, count + pending.count >= 128, pending[event.threadID] == nil {
            throw Problem.inputLimit
        }
        let fields = try Timeline.fields(event)
        if !isBindings, fields[1] == "handle" { return try beginAlignment(event, fields: fields) }
        try advance(event, fields: fields)
    }

    private mutating func beginBinding(_ event: Event) throws(Problem) {
        guard pending[event.threadID] == nil else { throw Problem.incompleteGroup }
        guard count + pending.count < 128 else { throw Problem.inputLimit }
        let (interval, base) = try Self.interval(event.eventMessage)
        guard !pending.values.contains(where: { $0.base == base }) else { throw Problem.ambiguousLink }
        pending[event.threadID] = Pending(base: base, interval: interval, start: event.machTimestamp)
    }

    private mutating func beginAlignment(_ event: Event, fields: [Substring]) throws(Problem) {
        guard pending[event.threadID] == nil else { throw Problem.incompleteGroup }
        let handle = try Timeline.handle(fields)
        guard !pending.values.contains(where: { $0.voice == handle }) else { throw Problem.ambiguousLink }
        pending[event.threadID] = Pending(base: nil, interval: nil, start: event.machTimestamp, voice: handle)
    }

    private mutating func advance(_ event: Event, fields: [Substring]) throws(Problem) {
        let now = event.machTimestamp
        guard var group = pending[event.threadID],
              Double(now - group.start) * usPerTick <= 50_000 else { throw Problem.incompleteGroup }
        if group.voice == nil {
            guard fields[1] == "handle" else { throw Problem.incompleteGroup }
            let voice = try Timeline.handle(fields)
            guard !pending.values.contains(where: { $0.voice == voice }) else { throw Problem.ambiguousLink }
            group.voice = voice
            pending[event.threadID] = group
            return
        }
        let window = try Window(fields.dropFirst(2))
        if let first = group.first {
            guard fields[1] == "reTxWin" else { throw Problem.incompleteGroup }
            try record(group, end: now, first: first, window: window)
            pending.removeValue(forKey: event.threadID)
            count += 1
        } else {
            guard fields[1] == "txWin" else { throw Problem.incompleteGroup }
            group.first = window
            pending[event.threadID] = group
        }
    }

    private mutating func record(_ group: Pending, end: UInt64, first: Window,
                                 window: Window) throws(Problem) {
        switch state {
        case .alignment(var alignment):
            defer { state = .alignment(alignment) }
            try alignment.record(handle: group.voice!, start: group.start, end: end, txWin: first, reTxWin: window)
        case .bindings(var bindings):
            defer { state = .bindings(bindings) }
            let observation = VoiceBindings.Observation(base: group.base!, voice: group.voice!,
                                                        intervalSeconds: group.interval!, start: group.start,
                                                        end: end, txWin: first, reTxWin: window)
            try bindings.record(observation)
        }
    }

    private static func interval(_ message: String) throws(Problem) -> (UInt8, UInt16) {
        let parts = message.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0].isEmpty, parts[1].isEmpty,
              parts[2] == "loggingIntervalInSeconds", parts[4] == "handleA2DP",
              let interval = UInt8(parts[3]), String(interval) == parts[3] else {
            throw Problem.invalidMessage
        }
        return (interval, try Timeline.hexHandle(parts[5]))
    }
}
