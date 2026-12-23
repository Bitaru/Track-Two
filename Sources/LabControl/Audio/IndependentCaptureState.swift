import AVFoundation
import AudioToolbox
import CoreMedia
import Darwin
import Foundation

func voiceCaptureHostTime(_ timestamp: CMTime, clock: CMClock?) -> UInt64 {
    guard let clock, timestamp.isNumeric, timestamp.epoch == 0 else { return 0 }
    let host = clock.convertTime(timestamp, to: CMClockGetHostTimeClock())
    guard host.isNumeric, host.epoch == 0, host.value >= 0 else { return 0 }
    return CMClockConvertHostTimeToSystemUnits(host)
}

final class IndependentCaptureState: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var tap = VoiceInputTap()
    private var failure: IndependentCapture.Problem?
    private var callbackFormatIssue: CaptureFormatIssue?
    private let input: AVCaptureDeviceInput
    private weak var session: AVCaptureSession?
    private let binding: VoiceInputBinding<AVCaptureDevice, AVCaptureInput.Port, AVCaptureConnection>

    init(
        input: AVCaptureDeviceInput, device: AVCaptureDevice, port: AVCaptureInput.Port,
        connection: AVCaptureConnection, session: AVCaptureSession? = nil
    ) {
        self.input = input
        self.session = session
        self.binding = VoiceInputBinding(device: device, port: port, connection: connection)
    }

    func fail(_ error: IndependentCapture.Problem, formatIssue: CaptureFormatIssue? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !tap.closed else { return }
        if failure == nil {
            failure = error
            callbackFormatIssue = formatIssue
        }
        tap.invalidate()
    }
    var formatIssue: CaptureFormatIssue? {
        lock.lock()
        defer { lock.unlock() }
        return callbackFormatIssue ?? tap.accumulator.formatIssue
    }
    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        tap.invalidate()
    }
    func attachVoice(_ lane: VoiceLane) throws {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        try tap.attach(lane)
    }
    func snapshot() -> (IndependentAccumulator, IndependentCapture.Problem?) {
        lock.lock()
        defer { lock.unlock() }
        return (tap.accumulator, failure)
    }
    func beginIdentityStartup() {
        lock.lock()
        defer { lock.unlock() }
        tap.beginStartup()
    }
    func pollStartup(due: Bool) throws -> (IndependentAccumulator, Bool) {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        let frozen = tap.pollStartup(due: due)
        return (tap.accumulator, frozen)
    }
    func freezeIdentityStartup() throws -> IndependentAccumulator {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        return try tap.freezeStartup()
    }
    private func admit(
        _ list: UnsafeMutablePointer<AudioBufferList>, description: AudioStreamBasicDescription,
        matches: Bool, sampleBuffer: CMSampleBuffer, delivery: UInt64
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil, !tap.closed else { return }
        guard tap.validateBinding(matches) else {
            failure = .unavailable("Selected audio input binding changed")
            return
        }
        do {
            let capture = tap.hasVoice
                ? voiceCaptureHostTime(
                    CMSampleBufferGetPresentationTimeStamp(sampleBuffer), clock: session?.synchronizationClock)
                : 0
            try tap.ingest(
                UnsafeMutableAudioBufferListPointer(list), frames: CMSampleBufferGetNumSamples(sampleBuffer),
                description: description,
                capture: capture, delivery: delivery)
        } catch let problem as IndependentCapture.Problem {
            failure = problem
            tap.invalidate()
        } catch {
            failure = .unsupportedFormat(String(describing: error))
            callbackFormatIssue = .capture
            tap.invalidate()
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let delivery = mach_absolute_time()
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else {
            fail(.unsupportedFormat("Missing audio format description"), formatIssue: .missingDescription)
            return
        }
        var needed = 0
        var block: CMBlockBuffer?
        let flags = UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment)
        let sizing = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &needed, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: flags, blockBufferOut: nil)
        guard sizing == noErr, needed >= MemoryLayout<AudioBufferList>.size else {
            fail(.unsupportedFormat("Cannot size audio buffer list: \(sizing)"), formatIssue: .bufferSizing)
            return
        }
        func process(_ list: UnsafeMutablePointer<AudioBufferList>, size: Int) {
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list,
                bufferListSize: size, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: flags, blockBufferOut: &block)
            guard status == noErr else {
                fail(.unsupportedFormat("Cannot read audio buffer list: \(status)"), formatIssue: .bufferRead)
                return
            }
            let matches = binding.matches(
                device: input.device, connected: binding.device.isConnected, inputPorts: input.ports,
                connection: connection, connectionPorts: connection.inputPorts)
            admit(
                list, description: stream.pointee, matches: matches, sampleBuffer: sampleBuffer, delivery: delivery)
            withExtendedLifetime(block) {}
        }
        if stream.pointee.mChannelsPerFrame == 1 && needed <= MemoryLayout<AudioBufferList>.size {
            var list = AudioBufferList()
            withUnsafeMutablePointer(to: &list) { process($0, size: MemoryLayout<AudioBufferList>.size) }
        } else {
            let storage = UnsafeMutableRawPointer.allocate(
                byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { storage.deallocate() }
            process(storage.bindMemory(to: AudioBufferList.self, capacity: 1), size: needed)
        }
    }
}
