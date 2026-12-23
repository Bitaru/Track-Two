import CoreAudio
import RealtimeCore
import Testing
@testable import LabControl

private func device(_ uid: String, _ id: UInt32, input: Int = 1, output: Int = 2) -> Endpoint {
    Endpoint(uid: uid, deviceID: id, name: "Same name", transport: 0,
             inputChannels: input, outputChannels: output)
}

private let selection = Selection(schemaVersion: 1,
                                  participantA: .init(inputUID: "A", outputUID: "A"),
                                  participantB: .init(inputUID: "B", outputUID: "C"))

@Test func resolvesDuplexAndSplitDevicesAfterReconnect() throws {
    let devices = [device("C", 3, input: 0), device("B", 2, output: 0), device("A", 1)]
    let result = try selection.resolve(in: devices)
    #expect(result.mapValues(\.deviceID) == ["aInput": 1, "aOutput": 1, "bInput": 2, "bOutput": 3])
    let changed = try selection.resolve(in: [device("A", 9), devices[0], devices[1]])
    #expect(changed["aInput"]?.deviceID == 9)
}

@Test func rejectsFallbackAndAmbiguity() {
    let devices = [device("B", 2), device("C", 3)]
    #expect(throws: Selection.Problem.unavailable("A")) {
        try selection.resolve(in: devices + [device("Mac", 1)])
    }
    #expect(throws: Selection.Problem.wrongDirection("A")) {
        try selection.resolve(in: devices + [device("A", 1, input: 0)])
    }
    #expect(throws: Selection.Problem.ambiguousUID("A")) {
        try selection.resolve(in: devices + [device("A", 1), device("A", 4)])
    }
    let shared = Selection(schemaVersion: 1, participantA: selection.participantA,
                           participantB: .init(inputUID: "B", outputUID: "A"))
    #expect(throws: Selection.Problem.sharedEndpoint) { try shared.resolve(in: devices) }
}

@Test func countsChannelsAcrossBuffersAndRejectsTruncation() {
    let list = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(list.unsafeMutablePointer) }
    list[0].mNumberChannels = 1
    list[1].mNumberChannels = 2
    let bytes = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
    #expect(lab_channel_count(list.unsafeMutablePointer, bytes) == 3)
    #expect(lab_channel_count(list.unsafeMutablePointer, bytes - 1) == -1)
    #expect(lab_channel_count(list.unsafeMutablePointer, 0) == -1)
}
