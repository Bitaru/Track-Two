import Foundation
import Testing
@testable import LabControl

private let link = " HFP handle 0x0cfe"
private let first = " HFP txWin NACK 8 ACK 2 noPkt 0 noAudio 10 badAudio 0 goodAudio 0"
    + " txNoPkt 7 txGoodAudio 3 ePA 1 sched 10 granted 8 denied 2"
private let retry = " HFP reTxWin NACK 0 ACK 6 noPkt 1 noAudio 0 badAudio 2 goodAudio 3"
    + " txNoPkt 0 txGoodAudio 6 ePA 0 sched 6 granted 6 denied 0"

private func record(_ time: Int, _ message: String, thread: Int = 54321, pid: Int = 23456) -> String {
    """
    {"eventType":"logEvent","messageType":"Debug","processImagePath":"/usr/sbin/bluetoothd",\
    "processID":\(pid),"threadID":\(thread),"machTimestamp":\(900000000 + time),\
    "subsystem":"com.apple.bluetooth","category":"Server.A2DP",\
    "eventMessage":"\(message)","extra":"aa:bb:cc:dd:ee:ff"}
    """ + "\n"
}

private func counters(_ chunks: String...) -> VoiceCounters.Report {
    var input = chunks.makeIterator()
    return VoiceCounters.read(usPerTick: 0.5) { input.next().map { Data($0.utf8) } }
}

private let complete = record(0, link) + record(2, first) + record(4, retry)
private let footer = "{\"finished\":1,\"count\":3}\n"

@Test func voiceCountersCheckNativeCompletionAndRecordCount() {
    let empty = counters("{\"count\":0,\"finished\":1}\n")
    #expect(empty.status == "INCONCLUSIVE" && empty.reason == "noReports")
    for ending in ["", "{\"finished\":1,\"count\":6}\n", "{\"finished\":0,\"count\":3}\n",
                   "{\"finished\":1,\"count\":3,\"lossCount\":1}\n", footer + footer, footer + complete] {
        let report = counters(complete, ending)
        #expect(report.status == "INCONCLUSIVE" && report.groups.count == 1)
    }
}

@Test func voiceCountersSeparateEmptyAudioFromDamageAndRetry() throws {
    let report = counters(String(complete.prefix(15)), String(complete.dropFirst(15).dropLast()), "\n" + footer)
    #expect(report.status == "OBSERVED")
    let group = try #require(report.groups.first)
    #expect(group.startUs == 0)
    #expect(group.txWin.noAudio == 10 && group.txWin.badAudio == 0 && group.txWin.goodAudio == 0)
    #expect(group.txWin.nack == 8 && group.txWin.txNoPkt == 7 && group.txWin.denied == 2)
    #expect(group.txWin.ack == 2 && group.txWin.txGoodAudio == 3 && group.txWin.ePA == 1)
    #expect(group.txWin.granted == 8 && group.txWin.sched == 10)
    #expect(group.reTxWin.noPkt == 1 && group.reTxWin.badAudio == 2 && group.reTxWin.goodAudio == 3)
    let json = try #require(String(data: JSONEncoder().encode(report), encoding: .utf8))
    for secret in ["aa:bb", "0cfe", "3326", "23456", "54321", "900000000", "bluetoothd", "HFP"] {
        #expect(!json.contains(secret))
    }
}

@Test func voiceCountersKeepReusedNumbersSeparateAndRejectOtherLinks() {
    let next = record(2_000_000, link, thread: 22) + record(2_000_002, first, thread: 22)
    let report = counters(complete, next, record(2_000_004, retry, thread: 22), "{\"count\":6,\"finished\":1}\n")
    #expect(report.status == "OBSERVED")
    #expect(report.groups.map(\.label) == ["group-1", "group-2"])
    #expect(report.groups.map(\.startUs) == [0, 1_000_000])
    let switched = counters(complete, record(6, " HFP handle 0x0003"), record(7, first), record(8, retry))
    #expect(switched.status == "INCONCLUSIVE" && switched.reason == "ambiguousLink")
    #expect(switched.groups.map(\.label) == ["group-1"])
    let restarted = counters(complete, record(6, link, pid: 73))
    #expect(restarted.reason == "interruptedStream")
}

@Test func voiceCountersNeverCompleteAcrossInterleavingLossOrGaps() {
    let head = record(0, link)
    let partial = head + record(1, first)
    for trace in [partial, record(1, first) + record(2, retry), head + record(1, retry) + record(2, first),
                  partial + record(2, link) + record(3, retry), partial + record(2, retry, thread: 42),
                  partial + record(2, retry, pid: 42), head + record(1, first, thread: 42) + record(2, retry),
                  partial + record(0, retry), partial + record(100_001, retry),
                  partial + "{\"eventType\":\"lossEvent\"}\n" + record(2, retry),
                  head + record(1, " HFP handle 0x0002", thread: 33) + record(2, first) + record(3, retry)] {
        let report = counters(trace)
        #expect(report.status == "INCONCLUSIVE" && report.groups.isEmpty)
    }
    let trailing = counters(complete, record(6, link), record(7, first))
    #expect(trailing.reason == "incompleteGroup" && trailing.groups.count == 1)
}

@Test func voiceCountersDoNotRateZeroSchedulesOrMissingData() {
    let unscheduled = first.replacingOccurrences(of: "sched 10", with: "sched 0")
    let report = counters(record(0, link), record(2, unscheduled), record(4, retry), footer)
    #expect(report.status == "INCONCLUSIVE" && report.reason == "noSchedule")
    #expect(report.groups.first?.txWin.sched == 0)
    #expect(counters().reason == "noReports")
    #expect(counters(complete, "{").reason == "truncatedRecord")
    #expect(counters(String(repeating: "a", count: 16_384), "b\n").reason == "inputLimit")
    #expect(counters(complete, record(60_000_001, link)).reason == "inputLimit")
}

@Test func voiceCountersRejectRedactionMalformedValuesAndWrongSources() throws {
    for (field, invalid) in [("0x0cfe", "<private>"), ("0x0cfe", "0x+123"), ("0x0cfe", "0xffff"),
                             ("noPkt 0", "noPkt 65536"), ("noPkt 0", "noPkt -1"), ("ACK 2", "ACK <private>"),
                             ("goodAudio 0", "noAudio 0"), ("denied 2", "denied 2 extra private-note"),
                             ("Debug", "Info"), ("Server.A2DP", "Server.Audio"), ("bluetoothd", "other")] {
        let report = counters(complete.replacingOccurrences(of: field, with: invalid))
        #expect(report.status == "INCONCLUSIVE" && report.groups.isEmpty)
        let json = try #require(String(data: JSONEncoder().encode(report), encoding: .utf8))
        #expect(!json.contains("private"))
    }
}
