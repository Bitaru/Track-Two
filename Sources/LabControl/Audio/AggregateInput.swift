import Foundation
import RealtimeCore

struct AggregateEnvironment: Codable, Equatable, Sendable {
    let deviceUIDs: [String]
    let defaultInput: UInt32
    let defaultOutput: UInt32
    let systemOutput: UInt32
}

// Entries share the read-back stream order, not necessarily the order in a discovery list.
struct AggregateLayout: Codable, Equatable, Sendable {
    let deviceID: UInt32
    let activeUIDs: [String]
    let mainUID: String
    let driftCompensation: [Bool?]
    let inputChannels: [Int]
    let inputRates: [Double]
    let nominalRate: Double
}

protocol AggregateHardware {
    func environment() throws -> AggregateEnvironment
    func create(uid: String, first: Endpoint, second: Endpoint) throws -> UInt32
    func layout(deviceID: UInt32) throws -> AggregateLayout
    func destroy(deviceID: UInt32) throws
}

struct AggregateDiagnostics: Codable, Sendable {
    var aggregateUID: String?
    var before: AggregateEnvironment?
    var prepared: AggregateLayout?
    var running: AggregateLayout?
    var last: AggregateLayout?
    var after: AggregateEnvironment?
    var destroyed = false
}

public struct AggregateReport: Codable, Sendable {
    public let outcome: RunOutcome
    public let synthetic: Bool
    public let limitations: [String]
    public let firstUID: String
    public let secondUID: String
    public let finding: String
    public let microphoneIndependence: GateStatus
    public let windows: [DualCaptureWindow]
    public let cleanupVerified: Bool
    let diagnostics: AggregateDiagnostics
}

struct AggregateIssue: Error, CustomStringConvertible {
    let description: String
    init(_ operation: String, status: Int32? = nil) {
        description = status.map { "\(operation): OSStatus \($0)" } ?? operation
    }
}

protocol AggregateInput {
    func start(rate: Double) throws
    func snapshot() throws -> LabCapturePairSnapshot
    func close() throws
}

protocol AggregateIO {
    func open(deviceID: UInt32) throws -> any AggregateInput
    func now() -> Double
    func sleep(_ seconds: Double)
}

struct LiveAggregateIO: AggregateIO {
    func open(deviceID: UInt32) throws -> any AggregateInput { try AggregateUnit(deviceID: deviceID) }
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func sleep(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}

// Release the AUHAL and its listeners before destroying the device it references.
private final class AggregateUnit: AggregateInput {
    private var handle: OpaquePointer?

    init(deviceID: UInt32) throws {
        var status: Int32 = 0
        guard let unit = lab_capture_create(deviceID, &status) else {
            throw AggregateIssue(String(cString: lab_capture_last_create_operation()), status: status)
        }
        handle = unit
    }

    deinit { if let handle { lab_capture_destroy(handle) } }

    func start(rate: Double) throws {
        let status = lab_capture_start(handle)
        guard status == 0 else { throw AggregateIssue("Start aggregate input", status: status) }
        let format = lab_capture_hardware_snapshot(handle)
        guard format.hardware_format_status == 0, format.client_format_status == 0,
              format.hardware_format.mChannelsPerFrame == 2, format.client_format.mChannelsPerFrame == 2,
              format.hardware_format.mSampleRate == rate, format.client_format.mSampleRate == rate else {
            throw AggregateIssue("Aggregate capture did not negotiate two channels at the observed rate")
        }
    }

    func snapshot() throws -> LabCapturePairSnapshot {
        let state = lab_capture_snapshot(handle)
        guard state.property_changed == 0 else { throw AggregateIssue("Aggregate device or format changed") }
        guard state.render_errors == 0, state.malformed_buffers == 0, state.oversized_buffers == 0 else {
            throw AggregateIssue("Aggregate input render failed", status: state.last_render_status)
        }
        let pair = lab_capture_pair_snapshot(handle)
        guard pair.valid != 0 else { throw AggregateIssue("Inconsistent aggregate channel counters") }
        return pair
    }

    func close() throws {
        guard let handle else { return }
        let status = lab_capture_stop(handle)
        defer { lab_capture_destroy(handle); self.handle = nil }
        guard status == 0 else { throw AggregateIssue("Stop aggregate input", status: status) }
        _ = try snapshot()
    }
}
