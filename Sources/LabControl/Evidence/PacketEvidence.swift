import Foundation

/// Offline PacketLogger evidence. Only link lifetimes and traffic summaries cross the report boundary.
public enum PacketEvidence {
    public struct Report: Encodable {
        let scope = "offlineVoiceHeaders"
        let status: String
        let reason: String
        let intervals: [Interval]
    }

    struct Interval: Encodable {
        let startUs: Int
        var endUs: Int?
        var links: [Link]

        // Totals alone also count sequential bursts. Require the spans of good input to intersect.
        var coverageProblem: Problem? {
            var start = startUs
            var end = endUs ?? startUs
            for link in links {
                guard link.incoming.packets > 0, link.outgoing.packets > 0 else { return .missingDirection }
                guard let first = link.incoming.firstGoodUs, let last = link.incoming.lastGoodUs,
                      link.outgoing.goodPackets > 0 else { return .noGoodPackets }
                start = max(start, first)
                end = min(end, last)
            }
            return start < end ? nil : .noInputOverlap
        }
    }

    struct Link: Encodable {
        let label: String
        var incoming = Traffic()
        var outgoing = Traffic()
    }

    struct Traffic: Encodable {
        var packets = 0
        var declaredBytes = 0
        var goodPackets = 0
        var goodBytes = 0
        var firstGoodUs: Int?
        var lastGoodUs: Int?
        var possiblyInvalid = 0
        var noData = 0
        var partiallyLost = 0
        var empty = 0

        mutating func count(status: Int, bytes: Int, at time: Int) {
            packets += 1
            declaredBytes += bytes
            switch status {
            case 1: possiblyInvalid += 1
            case 2: noData += 1
            case 3: partiallyLost += 1
            default:
                guard bytes > 0 else { empty += 1; return }
                goodPackets += 1
                goodBytes += bytes
                if firstGoodUs == nil { firstGoodUs = time }
                lastGoodUs = time
            }
        }
    }

    enum Problem: String, Error {
        case truncatedRecord, invalidRecord, invalidTime, unexpectedPayload, interruptedTrace
        case ambiguousLink, unmatchedPacket, unclosedLink, noVoiceLinks, noLinkOverlap
        case missingDirection, noGoodPackets, noInputOverlap
    }

    private enum InputError: Error { case notRegularFile }

    public static func analyze(trace: URL) throws -> Report {
        guard trace.isFileURL, try trace.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw InputError.notRegularFile
        }
        let file = try FileHandle(forReadingFrom: trace)
        defer { try? file.close() }
        var timeline = Timeline()
        do {
            try read(file, into: &timeline)
            return timeline.report(problem: timeline.coverageProblem)
        } catch let problem as Problem {
            return timeline.report(problem: problem)
        }
    }
}

private extension PacketEvidence {
    // A handle belongs to one open connection only. Never reuse its label after teardown.
    struct Active {
        let handle: Int
        let peerToken: Int
        let label: String
    }

    struct Timeline {
        var active: [Active] = []
        var serial = 0
        var intervals: [Interval] = []

        var coverageProblem: Problem? {
            guard active.isEmpty else { return .unclosedLink }
            guard !intervals.isEmpty else { return .noVoiceLinks }
            var sawPair = false
            for interval in intervals where interval.links.count == 2 {
                sawPair = true
                if let problem = interval.coverageProblem { return problem }
            }
            return sawPair ? nil : .noLinkOverlap
        }

        func report(problem: Problem?) -> Report {
            Report(status: problem == nil ? "OBSERVED" : "INCONCLUSIVE",
                   reason: problem?.rawValue ?? "overlappingInputHeaders", intervals: intervals)
        }

        mutating func event(_ code: UInt8, parameters: Data, at time: Int) throws {
            guard parameters[0] == 0 else { return } // A failed command does not change ownership.
            let handle = little16(parameters, 1)
            let index = active.firstIndex { $0.handle == handle }
            if code == 0x05 { // Disconnection Complete also covers non-voice connections.
                guard let index else { return }
                active.remove(at: index)
            } else {
                let type = parameters[9]
                if code == 0x03, type == 1, index == nil { return } // ACL
                guard type == 0 || type == 2, handle <= 0x0eff, index == nil, active.count < 2 else {
                    throw Problem.ambiguousLink
                }
                // Compare peers only while connected. Neither addresses nor tokens enter the report.
                let peer = parameters[3..<9]
                let token = peer.hashValue
                guard !peer.allSatisfy({ $0 == 0 }), !peer.allSatisfy({ $0 == 0xff }),
                      !active.contains(where: { $0.peerToken == token }) else { throw Problem.ambiguousLink }
                serial += 1
                active.append(Active(handle: handle, peerToken: token, label: "link-\(serial)"))
            }
            if let last = intervals.indices.last, intervals[last].endUs == nil { intervals[last].endUs = time }
            if !active.isEmpty {
                intervals.append(Interval(startUs: time, links: active.map { Link(label: $0.label) }))
            }
        }

        mutating func voice(_ header: Data, incoming: Bool, at time: Int) throws {
            let flags = little16(header, 0)
            let handle = flags & 0x0fff
            guard let index = active.firstIndex(where: { $0.handle == handle }) else {
                throw Problem.unmatchedPacket
            }
            let bytes = header.count == 3 ? Int(header[2]) : little16(header, 2)
            let status = (flags >> 12) & 3
            let last = intervals.count - 1
            if incoming {
                intervals[last].links[index].incoming.count(status: status, bytes: bytes, at: time)
            } else {
                intervals[last].links[index].outgoing.count(status: status, bytes: bytes, at: time)
            }
        }
    }

    // PacketLogger uses a big-endian envelope. The controller fields inside it are little-endian.
    static func little16(_ bytes: Data, _ index: Int) -> Int {
        Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
    }

    static func big32(_ bytes: Data, _ index: Int) -> Int {
        (Int(bytes[index]) << 24) | (Int(bytes[index + 1]) << 16) | (Int(bytes[index + 2]) << 8) | Int(bytes[index + 3])
    }

    static func readEvent(body: Int, take: (Int) throws -> Data, into timeline: inout Timeline, at time: Int) throws {
        guard body >= 2 else { throw Problem.truncatedRecord }
        let event = try take(2)
        let count = Int(event[1])
        guard count + 2 == body else { throw Problem.invalidRecord }
        let expected: Int
        switch event[0] {
        case 0x03: expected = 11 // Connection Complete
        case 0x2c: expected = 17 // Synchronous Connection Complete
        case 0x05: expected = 4  // Disconnection Complete
        case 0x10, 0x1a: throw Problem.interruptedTrace // Controller error or buffer overflow.
        case 0x0e where count == 4 && !timeline.active.isEmpty:
            let command = try take(4)
            if little16(command, 1) == 0x0c03, command[3] == 0 { throw Problem.interruptedTrace } // Reset
            return
        default: return
        }
        guard count == expected else { throw Problem.invalidRecord }
        try timeline.event(event[0], parameters: take(count), at: time)
    }

    static func readRecord(_ kind: UInt8, body: Int, take: (Int) throws -> Data,
                           into timeline: inout Timeline, at time: Int) throws {
        switch kind {
        case 0x08, 0x09, 0x18, 0x19:
            let width = kind < 0x18 ? 3 : 4
            guard body >= width else { throw Problem.truncatedRecord }
            guard body == width else { throw Problem.unexpectedPayload }
            try timeline.voice(take(width), incoming: kind == 0x09 || kind == 0x19, at: time)
        case 0x01:
            try readEvent(body: body, take: take, into: &timeline, at: time)
        case 0xfa, 0xfe: // Logger error or a change of controller.
            if !timeline.active.isEmpty { throw Problem.interruptedTrace }
        default: break
        }
    }

    static func read(_ file: FileHandle, into timeline: inout Timeline) throws {
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        var offset: UInt64 = 0
        var origin = 0
        var previous = 0

        func take(_ count: Int) throws -> Data {
            guard let data = try file.read(upToCount: count), data.count == count else {
                throw Problem.truncatedRecord
            }
            offset += UInt64(count)
            return data
        }

        while offset < size {
            let envelope = try take(13)
            let length = big32(envelope, 0) // Excludes the length itself, includes time and type.
            guard (9...65535).contains(length) else { throw Problem.invalidRecord }
            let body = length - 9
            let end = offset + UInt64(body)
            guard end <= size else { throw Problem.truncatedRecord }
            let micros = big32(envelope, 8)
            let stamp = big32(envelope, 4) * 1_000_000 + micros
            guard micros < 1_000_000, stamp >= previous else { throw Problem.invalidTime }
            previous = stamp
            if offset == 13 { origin = stamp }
            let time = stamp - origin

            try readRecord(envelope[12], body: body, take: take, into: &timeline, at: time)
            // Skip unrelated traffic without reading or retaining its payload.
            if offset < end {
                try file.seek(toOffset: end)
                offset = end
            }
        }
        guard try file.seekToEnd() == size else { throw Problem.interruptedTrace }
    }
}
