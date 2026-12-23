import Foundation

/// Associates synthetic selected-device brackets with complete radio reports.
public struct VoiceBindings {
    public struct Report: Encodable {
        let scope = "voiceRadioBindings"
        let synthetic = true
        let status: String
        let reason: String
        let groups: [Group]
        let tracks: [VoiceAlignment.Track]?
    }

    struct Group: Encodable {
        let participant: String
        let startUs: Int
        let endUs: Int
        let intervalSeconds: UInt8
        let txWin: VoiceCounters.Window
        let reTxWin: VoiceCounters.Window
        let phase: String?
        let sampleIndex: Int?
    }

    private struct Marker: Decodable {
        let type: String
        let tick: UInt64
        let participant: Int
        let handle: UInt16

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: VoiceMarkerKey.self)
            guard Set(fields.allKeys.map(\.stringValue)) ==
                Set(["eventType", "machTimestamp", "participant", "handle", "connected"]) else {
                throw DecodingError.dataCorruptedError(
                    forKey: VoiceMarkerKey("eventType"), in: fields, debugDescription: "Invalid marker fields")
            }
            type = try fields.decode(String.self, forKey: VoiceMarkerKey("eventType"))
            tick = try fields.decode(UInt64.self, forKey: VoiceMarkerKey("machTimestamp"))
            let name = try fields.decode(String.self, forKey: VoiceMarkerKey("participant"))
            handle = try fields.decode(UInt16.self, forKey: VoiceMarkerKey("handle"))
            guard type == "baseStart" || type == "baseEnd", name == "a" || name == "b",
                  handle <= 3839, try fields.decode(Bool.self, forKey: VoiceMarkerKey("connected")) else {
                throw DecodingError.dataCorruptedError(
                    forKey: VoiceMarkerKey("eventType"), in: fields, debugDescription: "Invalid base marker")
            }
            participant = name == "a" ? 0 : 1
        }
    }

    struct Observation {
        let base: UInt16
        let voice: UInt16
        let intervalSeconds: UInt8
        let start: UInt64
        let end: UInt64
        let txWin: VoiceCounters.Window
        let reTxWin: VoiceCounters.Window
    }

    private struct Participant {
        var base: UInt16?
        var voice: UInt16?
        var start: UInt64?
        var end: UInt64?
        var scheduled = false
    }

    private let timeline: Bool
    private var alignment = VoiceAlignment()
    private var participants = [Participant(), Participant()]
    private var ending = false
    private var lastEnd: UInt64?

    init(timeline: Bool) {
        self.timeline = timeline
    }

    mutating func mark(_ line: Data, eventType: String, decoder: JSONDecoder) throws(VoiceCounters.Problem) {
        guard eventType == "baseStart" || eventType == "baseEnd" else {
            guard timeline else { throw .invalidMarker }
            _ = try alignment.mark(line, decoder: decoder)
            return
        }
        guard let marker = try? decoder.decode(Marker.self, from: line) else { throw .invalidBinding }
        let index = marker.participant
        if marker.type == "baseStart" {
            guard lastEnd == nil, !ending, participants[index].base == nil,
                  !participants.contains(where: { $0.base == marker.handle }) else { throw .invalidBinding }
            participants[index].base = marker.handle
            participants[index].start = marker.tick
        } else {
            guard participants[index].base == marker.handle, let start = participants[index].start,
                  participants[index].end == nil, marker.tick > start,
                  let lastEnd, marker.tick > lastEnd else { throw .invalidBinding }
            participants[index].end = marker.tick
            ending = true
        }
    }

    mutating func record(_ report: Observation) throws(VoiceCounters.Problem) {
        guard !ending, let index = participants.firstIndex(where: { $0.base == report.base }),
              let opened = participants[index].start, report.start >= opened, report.end >= report.start,
              participants[index].end == nil,
              participants[index].voice == nil || participants[index].voice == report.voice,
              !participants.enumerated().contains(where: { $0.offset != index && $0.element.voice == report.voice })
        else { throw .invalidBinding }
        try alignment.record(participant: index, observation: report, timeline: timeline)
        participants[index].voice = report.voice
        if report.txWin.sched > 0 { participants[index].scheduled = true }
        lastEnd = max(lastEnd ?? report.end, report.end)
    }

    func report(origin: UInt64, usPerTick: Double, problem: VoiceCounters.Problem?) -> Report {
        func failed(_ reason: String) -> Report {
            Report(status: "INCONCLUSIVE", reason: reason, groups: [], tracks: nil)
        }
        if let problem { return failed(problem.rawValue) }
        let selected = participants.filter { $0.base != nil }
        guard !selected.isEmpty, !timeline || selected.count == 2,
              selected.allSatisfy({ $0.end != nil && $0.voice != nil }) else {
            return failed(VoiceCounters.Problem.incompleteBinding.rawValue)
        }
        guard selected.allSatisfy(\.scheduled) else { return failed(VoiceCounters.Problem.noSchedule.rawValue) }
        if !timeline {
            return Report(status: "OBSERVED", reason: "matchedBindings",
                          groups: alignment.bindingGroups(origin: origin, usPerTick: usPerTick), tracks: nil)
        }
        let result = alignment.report(origin: origin, usPerTick: usPerTick, problem: nil)
        guard result.reason == "alignedWindows" || result.reason == VoiceCounters.Problem.noOverlap.rawValue else {
            return failed(result.reason)
        }
        guard result.groups.count == alignment.groupCount else {
            return failed(VoiceCounters.Problem.incompleteTimeline.rawValue)
        }
        let output = result.groups.compactMap { group -> Group? in
            guard let interval = group.intervalSeconds else { return nil }
            return Group(participant: group.participant, startUs: group.startUs, endUs: group.endUs,
                         intervalSeconds: interval, txWin: group.txWin, reTxWin: group.reTxWin,
                         phase: group.phase, sampleIndex: group.sampleIndex)
        }
        guard output.count == result.groups.count else {
            return failed(VoiceCounters.Problem.incompleteTimeline.rawValue)
        }
        return Report(status: result.status, reason: result.reason, groups: output, tracks: result.tracks)
    }
}

struct VoiceMarkerKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
    init(_ value: String) { stringValue = value }
}
