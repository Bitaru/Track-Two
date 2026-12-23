import Darwin
import Foundation

/// One short, filtered, same-Mac NDJSON stream. Never infer a headset or a link lifetime.
public enum VoiceCounters {
    public struct Report: Encodable {
        let scope = "voiceRadioCounters"
        let status: String
        let reason: String
        let groups: [Group]
    }

    struct Group: Encodable {
        let label: String
        let startUs: Int
        let txWin: Window
        let reTxWin: Window
    }

    struct Window: Encodable {
        let nack, ack, noPkt, noAudio, badAudio, goodAudio: UInt16
        let txNoPkt, txGoodAudio, ePA, sched, granted, denied: UInt16

        init(_ fields: ArraySlice<Substring>) throws(Problem) {
            var iterator = fields.makeIterator()
            func count(_ name: Substring) throws(Problem) -> UInt16 {
                guard iterator.next() == name, let digits = iterator.next(),
                      digits.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(digits) else {
                    throw Problem.invalidMessage
                }
                return number
            }
            nack = try count("NACK")
            ack = try count("ACK")
            noPkt = try count("noPkt")
            noAudio = try count("noAudio")
            badAudio = try count("badAudio")
            goodAudio = try count("goodAudio")
            txNoPkt = try count("txNoPkt")
            txGoodAudio = try count("txGoodAudio")
            ePA = try count("ePA")
            sched = try count("sched")
            granted = try count("granted")
            denied = try count("denied")
            guard iterator.next() == nil else { throw Problem.invalidMessage }
        }
    }

    public static func analyzeTimeline(input: FileHandle) throws -> VoiceAlignment.Report {
        try readTimeline(usPerTick: timebase()) {
            try input.read(upToCount: 8192)
        }
    }

    public static func analyzeBindings(input: FileHandle, timeline: Bool) throws -> VoiceBindings.Report {
        try readBindings(usPerTick: timebase(), timeline: timeline) {
            try input.read(upToCount: 8192)
        }
    }

    public static func analyze(input: FileHandle) throws -> Report {
        try read(usPerTick: timebase()) {
            try input.read(upToCount: 8192)
        }
    }

    private static func timebase() throws(Problem) -> Double {
        var scale = mach_timebase_info_data_t()
        guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom != 0, scale.numer != 0 else {
            throw Problem.invalidTime
        }
        return Double(scale.numer) / Double(scale.denom) / 1_000
    }

    // Bound a partial line even if the producer never sends a delimiter.
    static func read(usPerTick: Double, next: () throws -> Data?) rethrows -> Report {
        let decoder = JSONDecoder()
        var timeline = Timeline(usPerTick: usPerTick)
        let problem = try frame(next: next) { line in
            do {
                try timeline.consume(line, decoder: decoder)
                return nil
            } catch {
                return error as? Problem ?? .invalidRecord
            }
        }
        if let problem { return timeline.report(problem) }
        if timeline.pending != nil { return timeline.report(.incompleteGroup) }
        if timeline.groups.isEmpty { return timeline.report(.noReports) }
        if !timeline.finished { return timeline.report(.interruptedStream) }
        return timeline.report(timeline.groups.contains { $0.txWin.sched > 0 } ? nil : .noSchedule)
    }

    static func readTimeline(usPerTick: Double, next: () throws -> Data?) rethrows -> VoiceAlignment.Report {
        var stream = VoiceReportStream(usPerTick: usPerTick, bindings: nil)
        let problem = try stream.read(next: next)
        return stream.alignmentReport(problem)
    }

    static func readBindings(usPerTick: Double, timeline: Bool,
                             next: () throws -> Data?) rethrows -> VoiceBindings.Report {
        var stream = VoiceReportStream(usPerTick: usPerTick, bindings: timeline)
        let problem = try stream.read(next: next)
        return stream.bindingsReport(problem)
    }

    static func frame(next: () throws -> Data?,
                      consume: (Data) -> Problem?) rethrows -> Problem? {
        var line = Data()
        while let chunk = try next(), !chunk.isEmpty {
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                guard line.count + (end - start) <= 16_384 else { return .inputLimit }
                line.append(contentsOf: chunk[start..<end])
                if end == chunk.endIndex { break }
                if let problem = consume(line) { return problem }
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
        }
        return line.isEmpty ? nil : .truncatedRecord
    }
}

extension VoiceCounters {
    enum Problem: String, Error {
        case invalidRecord, unexpectedSource, invalidMessage, truncatedRecord, inputLimit
        case invalidTime, interruptedStream, incompleteGroup, ambiguousLink, noReports, noSchedule
        case invalidMarker, incompleteTimeline, noOverlap, invalidBinding, incompleteBinding
    }
}

extension VoiceCounters {
    struct Event: Decodable {
        let eventType: String
        let messageType: String
        let processImagePath: String
        let processID: Int32
        let threadID: UInt64
        let machTimestamp: UInt64
        let subsystem: String
        let category: String
        let eventMessage: String
    }

    struct Pending {
        let thread: UInt64
        let start: UInt64
        var first: Window?
    }

    struct Timeline {
        let usPerTick: Double
        var process: Int32?
        var link: UInt16?
        var origin: UInt64?
        var last: UInt64 = 0
        var pending: Pending?
        var groups: [Group] = []
        var finished = false

        mutating func consume(_ line: Data, decoder: JSONDecoder) throws(Problem) {
            guard !finished else { throw Problem.interruptedStream }
            if let event = try? decoder.decode(Event.self, from: line) {
                return try consume(event)
            }

            // The native NDJSON footer counts events, not groups or the footer itself.
            guard let footer = try? decoder.decode([String: Int].self, from: line),
                  footer.count == 2, footer["finished"] == 1, let count = footer["count"] else {
                throw Problem.invalidRecord
            }
            guard pending == nil else { throw Problem.incompleteGroup }
            guard count == groups.count * 3 else { throw Problem.interruptedStream }
            finished = true
        }

        func report(_ problem: Problem?) -> Report {
            Report(status: problem == nil ? "OBSERVED" : "INCONCLUSIVE",
                   reason: problem?.rawValue ?? "completeWindows", groups: groups)
        }

        mutating func begin(_ fields: [Substring], event: Event) throws(Problem) {
            guard pending == nil else { throw Problem.incompleteGroup }
            let number = try Self.handle(fields)
            if let link, link != number { throw Problem.ambiguousLink }
            link = number
            pending = Pending(thread: event.threadID, start: event.machTimestamp)
        }

        static func fields(_ event: Event) throws(Problem) -> [Substring] {
            let fields = event.eventMessage.split(separator: " ", maxSplits: 26)
            guard fields.count >= 3, fields[0] == "HFP" else { throw Problem.invalidMessage }
            return fields
        }

        static func handle(_ fields: [Substring]) throws(Problem) -> UInt16 {
            guard fields.count == 3 else { throw Problem.invalidMessage }
            return try hexHandle(fields[2])
        }

        static func hexHandle(_ token: Substring) throws(Problem) -> UInt16 {
            guard token.hasPrefix("0x"), token.utf8.count == 6,
                  token.dropFirst(2).allSatisfy(\.isHexDigit),
                  let number = UInt16(token.dropFirst(2), radix: 16), number <= 0x0eff else {
                throw Problem.invalidMessage
            }
            return number
        }

        static func validate(_ event: Event) throws(Problem) {
            guard event.eventType == "logEvent", event.messageType == "Debug",
                  event.processImagePath == "/usr/sbin/bluetoothd", event.processID > 0, event.threadID > 0,
                  event.subsystem == "com.apple.bluetooth", event.category == "Server.A2DP" else {
                throw Problem.unexpectedSource
            }
        }

        mutating func consume(_ event: Event) throws(Problem) {
            try Self.validate(event)
            if let process, process != event.processID { throw Problem.interruptedStream }
            process = event.processID
            let now = event.machTimestamp
            guard now >= last else { throw Problem.invalidTime }
            last = now
            let base = origin ?? now
            origin = base
            guard Double(now - base) * usPerTick <= 30_000_000, groups.count < 128 else {
                throw Problem.inputLimit
            }

            let fields = try Self.fields(event)
            if fields[1] == "handle" { return try begin(fields, event: event) }

            // The service emits all three messages synchronously. A window has no identity on its own.
            guard let group = pending, group.thread == event.threadID,
                  Double(now - group.start) * usPerTick <= 50_000 else { throw Problem.incompleteGroup }
            let window = try Window(fields.dropFirst(2))
            if let first = group.first {
                guard fields[1] == "reTxWin" else { throw Problem.incompleteGroup }
                // A repeated number does not prove continuity. Label each group independently.
                groups.append(Group(label: "group-\(groups.count + 1)",
                                    startUs: Int(Double(group.start - base) * usPerTick),
                                    txWin: first, reTxWin: window))
                pending = nil
            } else {
                guard fields[1] == "txWin" else { throw Problem.incompleteGroup }
                pending?.first = window
            }
        }
    }
}
