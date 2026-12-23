import Foundation

/// Aligns explicitly bound radio reports with synthetic worker sample windows.
public struct VoiceAlignment {
    public struct Report: Encodable {
        let scope = "voiceRadioTimeline"
        let synthetic = true
        let status: String
        let reason: String
        let groups: [Group]
        let tracks: [Track]
    }

    struct Group: Encodable {
        let participant: String
        let startUs: Int
        let endUs: Int
        let phase: String
        let sampleIndex: Int?
        let txWin: VoiceCounters.Window
        let reTxWin: VoiceCounters.Window
        let intervalSeconds: UInt8?
    }

    struct Track: Encodable {
        let participant: String
        let openUs: Int
        let closeUs: Int
        let startUs: Int
        let stopUs: Int
        let samples: [SampleOutput]
    }

    struct SampleOutput: Encodable {
        let startUs: Int
        let endUs: Int
        let frames: UInt32
        let nonzeroSamples: UInt32
    }

    private struct Sample {
        let start: UInt64
        let end: UInt64
        let frames: UInt32
        let nonzeroSamples: UInt32
    }

    private struct Participant {
        var handle: UInt16?
        var open: UInt64?
        var close: UInt64?
        var start: UInt64?
        var stop: UInt64?
        var samples: [Sample] = []
    }

    private struct RadioGroup {
        let participant: Int
        let start: UInt64
        let end: UInt64
        let txWin: VoiceCounters.Window
        let reTxWin: VoiceCounters.Window
        let intervalSeconds: UInt8?
    }

    private struct Marker: Decodable {
        let type: String
        let tick: UInt64
        let participant: Int
        let handle: UInt16?
        let frames: UInt32?
        let nonzeroSamples: UInt32?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: VoiceMarkerKey.self)
            type = try fields.decode(String.self, forKey: VoiceMarkerKey("eventType"))
            tick = try fields.decode(UInt64.self, forKey: VoiceMarkerKey("machTimestamp"))
            let name = try fields.decode(String.self, forKey: VoiceMarkerKey("participant"))
            guard name == "a" || name == "b" else {
                throw DecodingError.dataCorruptedError(
                    forKey: VoiceMarkerKey("participant"), in: fields, debugDescription: "Invalid participant")
            }
            participant = name == "a" ? 0 : 1
            var expected: Set<String> = ["eventType", "machTimestamp", "participant"]
            switch type {
            case "linkOpen", "linkClose":
                expected.insert("handle")
                let value = try fields.decode(UInt16.self, forKey: VoiceMarkerKey("handle"))
                guard value <= 3839 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: VoiceMarkerKey("handle"), in: fields, debugDescription: "Invalid handle")
                }
                handle = value
                frames = nil
                nonzeroSamples = nil
            case "workerStart", "workerStop":
                handle = nil
                frames = nil
                nonzeroSamples = nil
            case "workerSample":
                expected.formUnion(["frames", "nonzeroSamples"])
                let count = try fields.decode(UInt32.self, forKey: VoiceMarkerKey("frames"))
                let nonzero = try fields.decode(UInt32.self, forKey: VoiceMarkerKey("nonzeroSamples"))
                guard nonzero <= count else {
                    throw DecodingError.dataCorruptedError(
                        forKey: VoiceMarkerKey("nonzeroSamples"), in: fields, debugDescription: "Invalid sample count")
                }
                handle = nil
                frames = count
                nonzeroSamples = nonzero
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: VoiceMarkerKey("eventType"), in: fields, debugDescription: "Invalid marker")
            }
            guard Set(fields.allKeys.map(\.stringValue)) == expected else {
                throw DecodingError.dataCorruptedError(
                    forKey: VoiceMarkerKey("eventType"), in: fields, debugDescription: "Invalid marker fields")
            }
        }
    }

    private var participants = [Participant(), Participant()]
    private var groups: [RadioGroup] = []

    public init() {}

    mutating func mark(_ line: Data, decoder: JSONDecoder) throws(VoiceCounters.Problem) -> UInt64 {
        guard let marker = try? decoder.decode(Marker.self, from: line) else { throw .invalidMarker }
        let index = marker.participant
        let tick = marker.tick
        switch marker.type {
        case "linkOpen":
            try openLink(marker)
        case "linkClose":
            try closeLink(marker)
        case "workerStart":
            guard participants[index].start == nil else { throw .invalidMarker }
            participants[index].start = tick
        case "workerSample":
            try addSample(marker)
        case "workerStop":
            guard let last = participants[index].samples.last, participants[index].stop == nil,
                  tick >= last.end else { throw .invalidMarker }
            participants[index].stop = tick
        default:
            throw .invalidMarker
        }
        return tick
    }

    private mutating func openLink(_ marker: Marker) throws(VoiceCounters.Problem) {
        let index = marker.participant
        guard let handle = marker.handle, participants[index].handle == nil,
              !participants.contains(where: { $0.handle == handle }) else { throw .ambiguousLink }
        participants[index].handle = handle
        participants[index].open = marker.tick
    }

    private mutating func closeLink(_ marker: Marker) throws(VoiceCounters.Problem) {
        let index = marker.participant
        guard let handle = marker.handle, participants[index].handle == handle,
              let open = participants[index].open, participants[index].close == nil,
              marker.tick > open,
              !groups.contains(where: { $0.participant == index && $0.end >= marker.tick }) else {
            throw .ambiguousLink
        }
        participants[index].close = marker.tick
    }

    private mutating func addSample(_ marker: Marker) throws(VoiceCounters.Problem) {
        let index = marker.participant
        guard let start = participants[index].samples.last?.end ?? participants[index].start,
              participants[index].stop == nil, marker.tick > start,
              let frames = marker.frames, let nonzero = marker.nonzeroSamples else { throw .invalidMarker }
        guard participants[index].samples.count < 128 else { throw .inputLimit }
        participants[index].samples.append(
            Sample(start: start, end: marker.tick, frames: frames, nonzeroSamples: nonzero))
    }

    mutating func record(handle: UInt16, start: UInt64, end: UInt64,
                         txWin: VoiceCounters.Window, reTxWin: VoiceCounters.Window) throws(VoiceCounters.Problem) {
        guard let index = participants.firstIndex(where: { $0.handle == handle }) else { throw .ambiguousLink }
        try record(participant: index, start: start, end: end, txWin: txWin, reTxWin: reTxWin)
    }

    mutating func record(participant index: Int, start: UInt64, end: UInt64,
                         txWin: VoiceCounters.Window, reTxWin: VoiceCounters.Window) throws(VoiceCounters.Problem) {
        guard participants.indices.contains(index), let open = participants[index].open,
              participants[index].close == nil, start >= open, end >= start else { throw .ambiguousLink }
        groups.append(RadioGroup(participant: index, start: start, end: end, txWin: txWin, reTxWin: reTxWin,
                                 intervalSeconds: nil))
    }

    private struct Interval {
        let open, close, start, stop, sampleEnd: UInt64

        func contains(_ group: RadioGroup) -> Bool {
            group.start >= open && group.end < close &&
                group.start >= start && group.end < sampleEnd
        }
    }

    private func interval(_ participant: Participant) -> Interval? {
        guard let open = participant.open, let close = participant.close,
              let start = participant.start, let stop = participant.stop,
              let last = participant.samples.last else { return nil }
        return Interval(open: open, close: close, start: start, stop: stop, sampleEnd: last.end)
    }

    private func phase(_ group: RadioGroup, interval: Interval, sampleIndex: Int?) -> String {
        if sampleIndex != nil { return "duringSample" }
        if group.end < interval.start { return "beforeStart" }
        if group.start >= interval.stop { return "afterStop" }
        if group.start >= interval.sampleEnd && group.end < interval.stop { return "unsampled" }
        return "boundary"
    }

    private func track(_ index: Int, interval: Interval, relative: (UInt64) -> Int) -> Track {
        let samples = participants[index].samples.map {
            SampleOutput(startUs: relative($0.start), endUs: relative($0.end),
                         frames: $0.frames, nonzeroSamples: $0.nonzeroSamples)
        }
        return Track(participant: index == 0 ? "a" : "b",
                     openUs: relative(interval.open), closeUs: relative(interval.close),
                     startUs: relative(interval.start), stopUs: relative(interval.stop), samples: samples)
    }

    private func output(_ group: RadioGroup, interval: Interval, sampleIndex: Int?,
                        relative: (UInt64) -> Int) -> Group {
        Group(participant: group.participant == 0 ? "a" : "b",
              startUs: relative(group.start), endUs: relative(group.end),
              phase: phase(group, interval: interval, sampleIndex: sampleIndex), sampleIndex: sampleIndex,
              txWin: group.txWin, reTxWin: group.reTxWin, intervalSeconds: group.intervalSeconds)
    }

    func report(origin: UInt64, usPerTick: Double, problem: VoiceCounters.Problem?) -> Report {
        func relative(_ tick: UInt64) -> Int {
            self.relative(tick, origin: origin, usPerTick: usPerTick)
        }
        let intervals = participants.map(interval)
        let tracks = intervals.enumerated().compactMap { index, interval in
            interval.map { track(index, interval: $0, relative: relative) }
        }
        var scheduled = [false, false]
        var paired = [false, false]
        let output = sortedGroups.compactMap { group -> Group? in
            guard let own = intervals[group.participant],
                  group.start >= own.open, group.end < own.close else { return nil }
            let sampleIndex = participants[group.participant].samples.firstIndex {
                group.start >= $0.start && group.end < $0.end
            }
            if group.txWin.sched > 0 { scheduled[group.participant] = true }
            if group.txWin.sched > 0, sampleIndex != nil, let other = intervals[1 - group.participant],
               own.contains(group), other.contains(group) {
                paired[group.participant] = true
            }
            return self.output(group, interval: own, sampleIndex: sampleIndex, relative: relative)
        }
        let reason: String
        if let problem {
            reason = problem.rawValue
        } else if intervals.contains(where: { $0 == nil }) {
            reason = VoiceCounters.Problem.incompleteTimeline.rawValue
        } else if !scheduled.allSatisfy({ $0 }) {
            reason = VoiceCounters.Problem.noSchedule.rawValue
        } else if !paired.allSatisfy({ $0 }) {
            reason = VoiceCounters.Problem.noOverlap.rawValue
        } else {
            reason = "alignedWindows"
        }
        return Report(status: reason == "alignedWindows" ? "OBSERVED" : "INCONCLUSIVE",
                      reason: reason, groups: output, tracks: tracks)
    }
}

extension VoiceAlignment {
    mutating func record(participant index: Int, observation: VoiceBindings.Observation,
                         timeline: Bool) throws(VoiceCounters.Problem) {
        if timeline {
            guard participants.indices.contains(index), let open = participants[index].open,
                  participants[index].close == nil, observation.start >= open,
                  observation.end >= observation.start else { throw .ambiguousLink }
        }
        groups.append(RadioGroup(participant: index, start: observation.start, end: observation.end,
                                 txWin: observation.txWin, reTxWin: observation.reTxWin,
                                 intervalSeconds: observation.intervalSeconds))
    }

    var groupCount: Int { groups.count }

    func bindingGroups(origin: UInt64, usPerTick: Double) -> [VoiceBindings.Group] {
        sortedGroups.compactMap { group in
            guard let interval = group.intervalSeconds else { return nil }
            return VoiceBindings.Group(participant: group.participant == 0 ? "a" : "b",
                                       startUs: relative(group.start, origin: origin, usPerTick: usPerTick),
                                       endUs: relative(group.end, origin: origin, usPerTick: usPerTick),
                                       intervalSeconds: interval, txWin: group.txWin, reTxWin: group.reTxWin,
                                       phase: nil, sampleIndex: nil)
        }
    }

    private var sortedGroups: [RadioGroup] {
        groups.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
    }

    private func relative(_ tick: UInt64, origin: UInt64, usPerTick: Double) -> Int {
        guard tick >= origin, usPerTick.isFinite, usPerTick >= 0 else { return 0 }
        let value = Double(tick - origin) * usPerTick
        guard value.isFinite, value < Double(Int.max) else { return Int.max }
        return Int(value)
    }
}
