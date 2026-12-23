import Foundation

/// Counters sampled on the control thread. Silence is diagnostic, not a transport failure.
public struct InputCounters: Codable, Equatable, Sendable {
    public var generation: UInt64
    public var renders: UInt64
    public var frames: UInt64
    public var timestamp: UInt64
    public var renderFailures: UInt64
    public var maxCallbackGap: UInt64
    public var zeroFrames: UInt64
    public var peak: Double
    public var rms: Double
    public var callbacks: UInt64 = 0
    public var oversizedBuffers: UInt64 = 0
    public var malformedBuffers: UInt64 = 0
    public var sampleTime: Double = 0
    public var hasHostTime: Bool = false
    public var hasSampleTime: Bool = false
    public var propertyChanged: Bool = false
    public var lastRenderStatus: Int32 = 0

    public init(generation: UInt64, renders: UInt64, frames: UInt64, timestamp: UInt64,
                renderFailures: UInt64 = 0, maxCallbackGap: UInt64 = 0, zeroFrames: UInt64 = 0,
                peak: Double = 0, rms: Double = 0) {
        self.generation = generation
        self.renders = renders
        self.frames = frames
        self.timestamp = timestamp
        self.renderFailures = renderFailures
        self.maxCallbackGap = maxCallbackGap
        self.zeroFrames = zeroFrames
        self.peak = peak
        self.rms = rms
    }
}

public struct InputHardwareFormat: Codable, Sendable {
    public let sampleRate: Double
    public let formatID: UInt32
    public let formatFlags: UInt32
    public let bytesPerPacket: UInt32
    public let framesPerPacket: UInt32
    public let bytesPerFrame: UInt32
    public let channelsPerFrame: UInt32
    public let bitsPerChannel: UInt32
}

public struct InputHardwareSnapshot: Codable, Sendable {
    public let hardwareFormat: InputHardwareFormat
    public let clientFormat: InputHardwareFormat
    public let hardwareFormatStatus: Int32
    public let clientFormatStatus: Int32
    public let nominalRate: Double
    public let nominalRateStatus: Int32
    public let channels: UInt32
    public let channelsStatus: Int32
    public let bufferFrames: UInt32
    public let bufferFramesStatus: Int32
    public let deviceLatency: UInt32
    public let deviceLatencyStatus: Int32
    public let streamLatency: UInt32
    public let streamLatencyStatus: Int32
    public let safetyOffset: UInt32
    public let safetyOffsetStatus: Int32
}

public struct InputProbeSnapshot: Codable, Sendable {
    public let time: Double
    public let transition: String
    public let aDevice: Endpoint?
    public let bDevice: Endpoint?
    public let participantA: InputCounters?
    public let participantB: InputCounters?
    public let aHardware: InputHardwareSnapshot?
    public let bHardware: InputHardwareSnapshot?
    public let detail: String?

    private enum CodingKeys: String, CodingKey {
        case time, transition, aDevice, bDevice, aHardware, bHardware, detail
        case participantA = "a", participantB = "b"
    }

    public init(time: Double, transition: String, aDevice: Endpoint?, bDevice: Endpoint?,
                participantA: InputCounters?, participantB: InputCounters?, aHardware: InputHardwareSnapshot? = nil,
                bHardware: InputHardwareSnapshot? = nil, detail: String? = nil) {
        self.time = time
        self.transition = transition
        self.aDevice = aDevice
        self.bDevice = bDevice
        self.participantA = participantA
        self.participantB = participantB
        self.aHardware = aHardware
        self.bHardware = bHardware
        self.detail = detail
    }
}

public struct InputProbeStage: Codable, Sendable {
    public let name: String
    public let status: GateStatus
    public let reason: String
    public let overlapSeconds: Double
    public let snapshots: [InputProbeSnapshot]
}

public struct InputProbeReport: Codable, Sendable {
    public let stages: [InputProbeStage]
    public let inputTransport: GateEvidence
    public let microphoneIndependence: GateEvidence
    public let outputs: GateEvidence
    public let missingHardware: [String]
    public let firstFailingTransition: String?
}

/// Evaluates one uninterrupted dual-capture interval. Times must be monotonic seconds.
struct TransportEvaluator {
    enum Failure: String {
        case generationChanged, renderFailed, counterRegressed, stalled, clockRegressed
    }

    private let required: Double
    private let stallLimit: Double
    private let hostTicksPerSecond: Double
    private var previous: (InputCounters, InputCounters, Double)?
    private var lastA: Double?
    private var lastB: Double?
    private var freshA = false
    private var freshB = false
    private(set) var overlapStart: Double?
    private(set) var overlapSeconds: Double = 0
    private(set) var failure: Failure?

    init(required: Double, stallLimit: Double = 3, hostTicksPerSecond: Double = 1) {
        self.required = required
        self.stallLimit = stallLimit
        self.hostTicksPerSecond = hostTicksPerSecond
    }

    var passed: Bool { failure == nil && overlapSeconds >= required }

    mutating func observe(participantA: InputCounters, participantB: InputCounters, at time: Double) {
        guard failure == nil else { return }
        guard let (oldA, oldB, oldTime) = previous else {
            if participantA.propertyChanged || participantB.propertyChanged { failure = .generationChanged; return }
            if participantA.renderFailures > 0 || participantB.renderFailures > 0 || participantA.oversizedBuffers > 0 ||
                participantB.oversizedBuffers > 0 || participantA.malformedBuffers > 0 || participantB.malformedBuffers > 0 {
                failure = .renderFailed
                return
            }
            previous = (participantA, participantB, time)
            lastA = time
            lastB = time
            return
        }
        guard time >= oldTime else { failure = .clockRegressed; return }
        guard participantA.generation == oldA.generation, participantB.generation == oldB.generation,
              !participantA.propertyChanged, !participantB.propertyChanged else {
            failure = .generationChanged; return
        }
        guard participantA.renderFailures == oldA.renderFailures, participantB.renderFailures == oldB.renderFailures,
              participantA.oversizedBuffers == oldA.oversizedBuffers, participantB.oversizedBuffers == oldB.oversizedBuffers,
              participantA.malformedBuffers == oldA.malformedBuffers, participantB.malformedBuffers == oldB.malformedBuffers else {
            failure = .renderFailed; return
        }
        guard participantA.renders >= oldA.renders, participantB.renders >= oldB.renders,
              participantA.frames >= oldA.frames, participantB.frames >= oldB.frames,
              participantA.timestamp >= oldA.timestamp, participantB.timestamp >= oldB.timestamp else {
            failure = .counterRegressed; return
        }
        // Check the previous deadline before new activity can refresh it. The
        // cumulative gap also detects a stall hidden between two observations.
        guard time - (lastA ?? time) <= stallLimit, time - (lastB ?? time) <= stallLimit,
              Double(participantA.maxCallbackGap) / hostTicksPerSecond <= stallLimit,
              Double(participantB.maxCallbackGap) / hostTicksPerSecond <= stallLimit else {
            failure = .stalled; return
        }
        if participantA.renders > oldA.renders && participantA.frames > oldA.frames && participantA.timestamp > oldA.timestamp {
            freshA = true
            lastA = time
        }
        if participantB.renders > oldB.renders && participantB.frames > oldB.frames && participantB.timestamp > oldB.timestamp {
            freshB = true
            lastB = time
        }
        if freshA && freshB {
            if overlapStart == nil { overlapStart = time }
            overlapSeconds = time - (overlapStart ?? time)
        }
        previous = (participantA, participantB, time)
    }
}
