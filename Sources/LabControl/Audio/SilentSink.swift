import Foundation
import RealtimeCore

protocol SilentSink: AnyObject {
    func start() throws
    func snapshot() throws -> SilentTotals
    func stop() throws
}

protocol DirectOutputSink: SilentSink {
    func dispose() throws
}

protocol VoiceOutput: AnyObject {
    func attachVoice(_ lane: VoiceLane) throws
}

struct SilentTotals: Codable, Equatable, Sendable {
    let callbacks: UInt64
    let frames: UInt64
    let rate: Double
    let channels: Int
}

struct SilentSinkError: Error, CustomStringConvertible {
    let operation: String
    let status: Int32
    let stopStatus: Int32?
    var description: String {
        let stop = stopStatus.map { "; stop: OSStatus \($0)" } ?? ""
        return "\(operation): OSStatus \(status)\(stop)"
    }
}

final class HALSilentSink: DirectOutputSink, VoiceOutput {
    private var sink: OpaquePointer?
    private let directMode: Bool
    private var previous: SilentTotals?
    private var voice: VoiceLane?

    init(deviceID: UInt32) throws {
        var status: Int32 = 0
        guard let sink = lab_silence_create(deviceID, &status) else {
            throw SilentSinkError(operation: "create silent sink", status: status, stopStatus: nil)
        }
        self.sink = sink
        directMode = false
    }

    private init(directDeviceID: UInt32) throws {
        var status: Int32 = 0
        var cleanup: Int32 = 0
        var stage = LabSilenceStageSetup
        guard let sink = lab_silence_create_direct(directDeviceID, &status, &stage, &cleanup) else {
            throw SilentSinkError(operation: Self.operation(stage), status: status,
                                  stopStatus: cleanup == 0 ? nil : cleanup)
        }
        self.sink = sink
        directMode = true
    }

    static func direct(deviceID: UInt32) throws -> any DirectOutputSink {
        try HALSilentSink(directDeviceID: deviceID)
    }

    deinit { lab_silence_destroy(sink) }

    func start() throws {
        if directMode {
            var stage = LabSilenceStageValidation
            var cleanup: Int32 = 0
            let status = lab_silence_start_direct(sink, &stage, &cleanup)
            if status != 0 {
                throw SilentSinkError(operation: Self.operation(stage), status: status,
                                      stopStatus: cleanup == 0 ? nil : cleanup)
            }
        } else {
            let status = lab_silence_start(sink)
            if status != 0 { throw SilentSinkError(operation: "start silent sink", status: status, stopStatus: nil) }
        }
    }

    func dispose() throws {
        let status = lab_silence_dispose_checked(&sink)
        if status != 0 { throw SilentSinkError(operation: "disposal", status: status, stopStatus: nil) }
        voice = nil
    }

    private static func operation(_ stage: LabSilenceStage) -> String {
        switch stage {
        case LabSilenceStageBinding: return "binding"
        case LabSilenceStageReadback: return "readback"
        case LabSilenceStageFormat: return "format"
        case LabSilenceStageCallback: return "callback setup"
        case LabSilenceStageInitialization: return "initialization"
        case LabSilenceStageValidation: return "validation"
        case LabSilenceStageStart: return "start"
        default: return "setup"
        }
    }

    func attachVoice(_ lane: VoiceLane) throws {
        let status = lab_silence_attach_voice(sink, lane.handle)
        guard status == 0 else {
            throw SilentSinkError(operation: "attach voice", status: status, stopStatus: nil)
        }
        voice = lane
    }

    func snapshot() throws -> SilentTotals {
        var raw = LabSilenceSnapshot()
        let status = lab_silence_snapshot(sink, &raw)
        guard status == 0 else { try fail("snapshot silent sink", status) }
        let totals = SilentTotals(
            callbacks: raw.callbacks, frames: raw.frames,
            rate: raw.rate, channels: Int(raw.channels))
        guard totals.rate.isFinite, totals.rate > 0, totals.channels > 0,
            previous.map({
                totals.callbacks >= $0.callbacks && totals.frames >= $0.frames && totals.rate == $0.rate
                    && totals.channels == $0.channels
            }) ?? true
        else {
            try fail("invalid silent sink totals", -50)
        }
        previous = totals
        return totals
    }

    func stop() throws {
        let status = lab_silence_stop(sink)
        if status != 0 { throw SilentSinkError(operation: "stop silent sink", status: status, stopStatus: nil) }
    }

    private func fail(_ operation: String, _ status: Int32) throws -> Never {
        let stop = lab_silence_stop(sink)
        throw SilentSinkError(operation: operation, status: status, stopStatus: stop == 0 ? nil : stop)
    }
}
