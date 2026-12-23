import AudioToolbox
import RealtimeCore
import Testing

@testable import LabControl

@Test func t40DirectRejectsZeroDeviceAtSetup() {
    do {
        _ = try HALSilentSink.direct(deviceID: 0)
        Issue.record("Expected setup failure")
    } catch let error as SilentSinkError {
        #expect(error.operation == "setup")
        #expect(error.status != 0)
        #expect(error.stopStatus == nil)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func t40DirectCheckedReleaseAfterRouteInvalidation() throws {
    let created = try #require(lab_silence_test_create(2, 4, 0))
    var sink: OpaquePointer? = created
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples: [Float] = [1, 2, 3, 4]
    var flags: UInt32 = 0
    samples.withUnsafeMutableBytes { data in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(data.count), mData: data.baseAddress)
        #expect(lab_silence_test_render(sink, list.unsafeMutablePointer,
                                       MemoryLayout<AudioBufferList>.size, 2, &flags) == 0)
    }
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) == 0)
    #expect(snapshot.callbacks == 1 && snapshot.frames == 2)
    lab_silence_test_device_changed(sink)
    #expect(lab_silence_snapshot(sink, &snapshot) != 0)
    #expect(lab_silence_stop(sink) == 0)
    #expect(lab_silence_dispose_checked(&sink) == 0)
    #expect(sink == nil)
    #expect(lab_silence_dispose_checked(&sink) == 0)
}
