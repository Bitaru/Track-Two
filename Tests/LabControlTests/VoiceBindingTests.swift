import Foundation
import Testing
@testable import LabControl

private let bindingFirst = " HFP txWin NACK 8 ACK 2 noPkt 0 noAudio 10 badAudio 0 goodAudio 0"
    + " txNoPkt 7 txGoodAudio 3 ePA 1 sched 10 granted 8 denied 2"
private let bindingRetry = " HFP reTxWin NACK 0 ACK 6 noPkt 1 noAudio 0 badAudio 2 goodAudio 3"
    + " txNoPkt 0 txGoodAudio 6 ePA 0 sched 6 granted 6 denied 0"

private func bindingNative(_ tick: Int, _ message: String, thread: Int = 11) -> String {
    "{\"eventType\":\"logEvent\",\"messageType\":\"Debug\",\"processImagePath\":\"/usr/sbin/bluetoothd\","
        + "\"processID\":23456,\"threadID\":\(thread),\"machTimestamp\":\(900_000_000 + tick),"
        + "\"subsystem\":\"com.apple.bluetooth\",\"category\":\"Server.A2DP\","
        + "\"eventMessage\":\"\(message)\",\"extra\":\"aa:bb:cc:dd:ee:ff\"}\n"
}

private func bindingMarker(_ type: String, _ tick: Int, _ role: String, _ fields: String = "") -> String {
    "{\"eventType\":\"\(type)\",\"machTimestamp\":\(900_000_000 + tick),"
        + "\"participant\":\"\(role)\"\(fields)}\n"
}

private func bindingBase(_ type: String, _ tick: Int, _ role: String, _ handle: Int) -> String {
    bindingMarker(type, tick, role, ",\"handle\":\(handle),\"connected\":true")
}

private func bindingInterval(_ tick: Int, _ base: Int, thread: Int = 11, seconds: Int = 1) -> String {
    bindingNative(tick, "  loggingIntervalInSeconds \(seconds) handleA2DP 0x" + String(format: "%04x", base),
                  thread: thread)
}

private func bindingVoice(_ tick: Int, _ voice: Int, thread: Int = 11) -> String {
    bindingNative(tick, " HFP handle 0x" + String(format: "%04x", voice), thread: thread)
}

private func bindingGroup(_ tick: Int, base: Int, voice: Int, thread: Int = 11, seconds: Int = 1) -> String {
    bindingInterval(tick, base, thread: thread, seconds: seconds)
        + bindingVoice(tick + 1, voice, thread: thread)
        + bindingNative(tick + 2, bindingFirst, thread: thread)
        + bindingNative(tick + 3, bindingRetry, thread: thread)
}

private func bindingFooter(_ count: Int) -> String { "{\"finished\":1,\"count\":\(count)}\n" }

private func bindingReport(_ input: String, timeline: Bool = false) -> VoiceBindings.Report {
    let bytes = Array(input.utf8)
    var offset = 0
    return VoiceCounters.readBindings(usPerTick: 0.5, timeline: timeline) {
        guard offset < bytes.count else { return nil }
        let end = min(offset + 37, bytes.count)
        defer { offset = end }
        return Data(bytes[offset..<end])
    }
}

private func bindingSolo() -> String {
    bindingBase("baseStart", 0, "a", 7) + bindingGroup(10, base: 7, voice: 3)
        + bindingBase("baseEnd", 20, "a", 7) + bindingFooter(4)
}

private func bindingPair(first: String = "a") -> String {
    let second = first == "a" ? "b" : "a"
    let firstBase = first == "a" ? 7 : 3
    let secondBase = first == "a" ? 3 : 7
    return bindingBase("baseStart", 0, first, firstBase)
        + bindingBase("baseStart", 1, second, secondBase)
        + bindingInterval(10, 7, thread: 11, seconds: 0)
        + bindingInterval(11, 3, thread: 22, seconds: 255)
        + bindingVoice(12, 3, thread: 11)
        + bindingVoice(13, 7, thread: 22)
        + bindingNative(14, bindingFirst, thread: 11)
        + bindingNative(15, bindingFirst, thread: 22)
        + bindingNative(16, bindingRetry, thread: 22)
        + bindingNative(17, bindingRetry, thread: 11)
        + bindingGroup(18, base: 7, voice: 3)
        + bindingBase("baseEnd", 22, "a", 7)
        + bindingBase("baseEnd", 23, "b", 3) + bindingFooter(12)
}

private func bindingTimeline() -> String {
    bindingBase("baseStart", 0, "a", 7) + bindingBase("baseStart", 1, "b", 3)
        + bindingMarker("workerStart", 2, "a") + bindingMarker("workerStart", 3, "b")
        + bindingMarker("linkOpen", 4, "a", ",\"handle\":91")
        + bindingMarker("linkOpen", 5, "b", ",\"handle\":92")
        + bindingGroup(10, base: 7, voice: 3) + bindingGroup(14, base: 3, voice: 7, thread: 22)
        + bindingMarker("workerSample", 30, "a", ",\"frames\":9,\"nonzeroSamples\":0")
        + bindingMarker("workerSample", 31, "b", ",\"frames\":13,\"nonzeroSamples\":5")
        + bindingMarker("workerStop", 40, "a") + bindingMarker("workerStop", 41, "b")
        + bindingMarker("linkClose", 42, "a", ",\"handle\":91")
        + bindingMarker("linkClose", 43, "b", ",\"handle\":92")
        + bindingBase("baseEnd", 44, "a", 7) + bindingBase("baseEnd", 45, "b", 3) + bindingFooter(8)
}

private func bindingReject(_ input: String, timeline: Bool = false) {
    let report = bindingReport(input, timeline: timeline)
    #expect(report.status == "INCONCLUSIVE")
    #expect(report.groups.isEmpty)
    #expect(report.tracks == nil)
}

@Test func voiceCountersBindingsSoloAndPrivacy() throws {
    let report = bindingReport(bindingSolo())
    #expect(report.scope == "voiceRadioBindings" && report.synthetic)
    #expect(report.status == "OBSERVED" && report.reason == "matchedBindings")
    let group = try #require(report.groups.first)
    #expect(group.participant == "a" && group.startUs == 5 && group.endUs == 6)
    #expect(group.intervalSeconds == 1 && group.phase == nil && group.sampleIndex == nil)
    #expect(group.txWin.noAudio == 10 && group.reTxWin.goodAudio == 3)
    #expect(report.tracks == nil)
    for value in [report, bindingReport(bindingSolo().replacingOccurrences(of: bindingFooter(4), with: ""))] {
        let json = try #require(String(data: JSONEncoder().encode(value), encoding: .utf8))
        for secret in ["900000000", "23456", "aa:bb", "bluetoothd", "0x0007", "handle", "thread", "process"] {
            #expect(!json.contains(secret))
        }
    }
}

@Test func voiceCountersBindingsInterleavingAndCrossedNumbers() {
    for first in ["a", "b"] {
        let report = bindingReport(bindingPair(first: first))
        #expect(report.status == "OBSERVED" && report.reason == "matchedBindings")
        #expect(report.groups.map(\.participant) == ["a", "b", "a"])
        #expect(report.groups.map(\.intervalSeconds) == [0, 255, 1])
        #expect(report.groups.map(\.startUs) == [5, 5, 9])
        #expect(report.groups.map(\.endUs) == [8, 8, 10])
    }
}

@Test func voiceCountersBindingsIndependentTimelineAndBoundaries() throws {
    let input = bindingTimeline()
    let report = bindingReport(input, timeline: true)
    #expect(report.status == "OBSERVED" && report.reason == "alignedWindows")
    #expect(report.groups.map(\.participant) == ["a", "b"])
    #expect(report.groups.map(\.phase) == ["duringSample", "duringSample"])
    #expect(report.groups.map(\.sampleIndex) == [0, 0])
    let tracks = try #require(report.tracks)
    #expect(tracks.map(\.participant) == ["a", "b"])
    #expect(tracks[0].samples[0].nonzeroSamples == 0 && tracks[1].samples[0].nonzeroSamples == 5)
    let closeAtRetry = input.replacingOccurrences(of: bindingGroup(14, base: 3, voice: 7, thread: 22),
                                                  with: bindingMarker("linkClose", 13, "a", ",\"handle\":91")
                                                      + bindingGroup(14, base: 3, voice: 7, thread: 22))
        .replacingOccurrences(of: bindingMarker("linkClose", 42, "a", ",\"handle\":91"), with: "")
    bindingReject(closeAtRetry, timeline: true)
    let counts = ",\"frames\":9,\"nonzeroSamples\":0"
    let second = bindingGroup(14, base: 3, voice: 7, thread: 22)
    let boundary = input.replacingOccurrences(of: second, with: bindingMarker("workerSample", 13, "a", counts) + second)
        .replacingOccurrences(of: bindingMarker("workerSample", 30, "a", counts), with: "")
    let boundaryReport = bindingReport(boundary, timeline: true)
    #expect(boundaryReport.status == "INCONCLUSIVE" && boundaryReport.reason == "noOverlap")
    #expect(boundaryReport.groups.first?.phase == "boundary")
    bindingReject(input.replacingOccurrences(of: "sched 10", with: "sched 0"), timeline: true)
    bindingReject(bindingSolo(), timeline: true)
    bindingReject(input, timeline: false)
}

@Test func voiceCountersBindingsKeepTiedIntervalsWithTheirOwnSamples() throws {
    let sequential = bindingGroup(10, base: 7, voice: 3) + bindingGroup(14, base: 3, voice: 7, thread: 22)
    let otherFirst = bindingFirst.replacingOccurrences(of: "noAudio 10", with: "noAudio 0")
        .replacingOccurrences(of: "goodAudio 0", with: "goodAudio 10")
    let interleaved = bindingInterval(10, 7, seconds: 5)
        + bindingInterval(10, 3, thread: 22, seconds: 17)
        + bindingVoice(11, 3) + bindingVoice(12, 7, thread: 22)
        + bindingNative(13, bindingFirst) + bindingNative(14, otherFirst, thread: 22)
        + bindingNative(15, bindingRetry, thread: 22) + bindingNative(16, bindingRetry)
    let input = bindingTimeline().replacingOccurrences(of: sequential, with: interleaved)
    let report = bindingReport(input, timeline: true)
    #expect(report.status == "OBSERVED")
    let first = try #require(report.groups.first { $0.participant == "a" })
    let second = try #require(report.groups.first { $0.participant == "b" })
    #expect(first.startUs == second.startUs && first.endUs > second.endUs)
    #expect(first.intervalSeconds == 5 && first.txWin.noAudio == 10 && first.phase == "duringSample")
    #expect(second.intervalSeconds == 17 && second.txWin.goodAudio == 10 && second.phase == "duringSample")
}

@Test func voiceCountersBindingsInvalidateEarlierReportsOnLaterConflicts() {
    let pair = bindingTimeline()
    let second = bindingGroup(14, base: 3, voice: 7, thread: 22)
    bindingReject(pair.replacingOccurrences(of: second, with: bindingGroup(14, base: 3, voice: 3)), timeline: true)
    let delayed = bindingBase("baseStart", 0, "a", 7) + bindingGroup(2, base: 7, voice: 3)
        + bindingBase("baseEnd", 6, "a", 7) + bindingBase("baseStart", 7, "b", 7)
        + bindingGroup(10, base: 7, voice: 3) + bindingBase("baseEnd", 20, "b", 7) + bindingFooter(8)
    bindingReject(delayed)
    let changed = bindingBase("baseEnd", 45, "b", 3)
    bindingReject(pair.replacingOccurrences(of: changed, with: bindingBase("baseEnd", 45, "b", 8)), timeline: true)
}

@Test func voiceCountersBindingsRejectInvalidMarkersAndReconnects() {
    let input = bindingSolo()
    let start = bindingBase("baseStart", 0, "a", 7)
    let end = bindingBase("baseEnd", 20, "a", 7)
    let changes: [(String, String)] = [
        (start, ""), (end, ""), (start, start + start), (end, end + end),
        (end, bindingBase("baseEnd", 20, "a", 8)),
        (start, start.replacingOccurrences(of: "true", with: "false")),
        (start, start.replacingOccurrences(of: "true", with: "1")),
        (start, start.replacingOccurrences(of: "\"handle\":7", with: "\"handle\":3840")),
        (start, start.replacingOccurrences(of: "\"participant\":\"a\"", with: "\"participant\":\"c\"")),
        (start, start.replacingOccurrences(of: "\"connected\":true", with: "\"connected\":true,\"extra\":1")),
        (end, bindingBase("baseEnd", 13, "a", 7)),
        (end, end + bindingBase("baseStart", 21, "a", 7)),
        (start, start + bindingBase("baseStart", 1, "b", 7)),
        (end, bindingBase("baseEnd", 20, "a", 7) + bindingBase("baseEnd", 21, "b", 7))
    ]
    for (old, new) in changes { bindingReject(input.replacingOccurrences(of: old, with: new)) }
    bindingReject(input.replacingOccurrences(of: bindingVoice(11, 3),
                                             with: bindingBase("baseEnd", 11, "a", 7) + bindingVoice(11, 3)))
}

@Test func voiceCountersBindingsRejectHeaderGrammarAndContention() {
    let input = bindingSolo()
    let header = "  loggingIntervalInSeconds 1 handleA2DP 0x0007"
    for bad in [" loggingIntervalInSeconds 1 handleA2DP 0x0007", "  loggingIntervalInSeconds 01 handleA2DP 0x0007",
                "  loggingIntervalInSeconds 256 handleA2DP 0x0007", "  loggingIntervalInSeconds 1 handleA2DP 0X0007",
                "  loggingIntervalInSeconds 1 handleA2DP 0x007", "  loggingIntervalInSeconds 1 handleA2DP 0x0f00",
                "  loggingIntervalInSeconds 1 handleA2DP 0x0007 extra"] {
        bindingReject(input.replacingOccurrences(of: header, with: bad))
    }
    let pair = bindingPair()
    bindingReject(pair.replacingOccurrences(of: bindingInterval(11, 3, thread: 22, seconds: 255),
                                            with: bindingInterval(11, 3, thread: 11, seconds: 255)))
    bindingReject(pair.replacingOccurrences(of: bindingInterval(11, 3, thread: 22, seconds: 255),
                                            with: bindingInterval(11, 7, thread: 22, seconds: 255)))
    bindingReject(pair.replacingOccurrences(of: bindingVoice(13, 7, thread: 22),
                                            with: bindingVoice(13, 3, thread: 22)))
    bindingReject(pair.replacingOccurrences(of: bindingGroup(18, base: 7, voice: 3),
                                            with: bindingGroup(18, base: 7, voice: 4)))
}

@Test func voiceCountersBindingsReportAndDurationLimits() {
    func reports(_ count: Int) -> String {
        var input = bindingBase("baseStart", 0, "a", 7)
        for index in 0..<count {
            input += bindingGroup(10 + index * 4, base: 7, voice: 3)
        }
        return input + bindingBase("baseEnd", 11 + count * 4, "a", 7) + bindingFooter(count * 4)
    }
    #expect(bindingReport(reports(128)).status == "OBSERVED")
    bindingReject(reports(129))
    let tooLong = bindingSolo().replacingOccurrences(of: bindingBase("baseEnd", 20, "a", 7),
                                                     with: bindingBase("baseEnd", 60_000_001, "a", 7))
    bindingReject(tooLong)
    let delayed = bindingBase("baseStart", 0, "a", 7) + bindingInterval(1, 7)
        + bindingVoice(2, 3) + bindingNative(3, bindingFirst)
        + bindingNative(100_002, bindingRetry) + bindingBase("baseEnd", 100_003, "a", 7) + bindingFooter(4)
    bindingReject(delayed)
}

@Test func voiceCountersBindingsRejectDamagedStreams() {
    let input = bindingSolo()
    let footer = bindingFooter(4)
    for ending in ["", bindingFooter(3), bindingFooter(5), footer + footer,
                   "{\"finished\":1,\"count\":4,\"lossCount\":1}\n", footer + bindingGroup(21, base: 7, voice: 3)] {
        bindingReject(input.replacingOccurrences(of: footer, with: ending))
    }
    bindingReject(input.replacingOccurrences(of: bindingNative(13, bindingRetry), with: ""))
    bindingReject(input.replacingOccurrences(of: bindingInterval(10, 7), with: ""))
    bindingReject(input.replacingOccurrences(of: "com.apple.bluetooth", with: "other.subsystem"))
    bindingReject(input.replacingOccurrences(of: bindingNative(13, bindingRetry),
                                             with: bindingNative(100_014, bindingRetry)))
    bindingReject(input.replacingOccurrences(of: bindingNative(13, bindingRetry),
                                             with: bindingNative(9, bindingRetry)))
    let retry = bindingNative(13, bindingRetry)
    for event in ["loss", "restart"] {
        let marker = "{\"eventType\":\"\(event)\",\"machTimestamp\":900000014}\n"
        bindingReject(input.replacingOccurrences(of: retry, with: retry + marker))
    }
    let hybrid = retry.replacingOccurrences(of: "\"extra\":", with: "\"connected\":false,\"extra\":")
    bindingReject(input.replacingOccurrences(of: retry, with: hybrid))
    bindingReject(input.replacingOccurrences(of: "aa:bb:cc:dd:ee:ff", with: String(repeating: "x", count: 16_384)))
}
