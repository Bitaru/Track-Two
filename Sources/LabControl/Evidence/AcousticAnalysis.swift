import ConversationCore
import Foundation

public struct AcousticReport: Encodable, Sendable {
    public struct Attempt: Encodable, Sendable {
        public let index: Int
        public let block: AcousticProgram.Block
        public let sourceFrame: Int?
        public let returnFrame: Int?
        public let observedMilliseconds: Double?
        public let score: Double?
        public let exclusion: String?
    }

    public struct BlockCount: Encodable, Sendable {
        public let block: AcousticProgram.Block
        public let total: Int
        public let validReturns: Int
        public let cleanMuted: Int
        public let excluded: Int
    }

    public struct Estimates: Encodable, Sendable {
        public let normalMedianMilliseconds: Double
        public let shiftedMedianMilliseconds: Double
        public let shiftMilliseconds: Double
        public let p95Milliseconds: Double?
        public let correctedMedianMilliseconds: Double?
        public let correctedP95Milliseconds: Double?
    }

    public let calibrated: Bool
    public let direction: String
    public let series: AcousticProgram.Series
    public let sampleRateHz: Int
    public let channel: Int?
    public let provenance: String
    public let attempts: [Attempt]
    public let blocks: [BlockCount]
    public let failures: [String]
    public let estimates: Estimates?
    public let measurementRangeMilliseconds: [Int] = [45, 1_400]
    public let limitations: [String] = [
        "Phone processing and room reflections are uncontrolled.",
        "Geometry correction changes by approximately 0.029 milliseconds per centimeter.",
        "Missing, clipped, ambiguous, or truncated observations can bias estimates.",
        "This is a one-person transport experiment, not a comfort or physical verdict."
    ]
    public let latency: GateStatus = .notTested
    public let conversationGate: GateStatus = .notTested

    private enum CodingKeys: String, CodingKey {
        case calibrated, direction, series, sampleRateHz, channel, provenance, attempts, blocks, failures, estimates
        case measurementRangeMilliseconds, limitations, latency
        case conversationGate = "h4"
    }
}

public enum AcousticAnalysis {
    public enum Problem: Error { case invalidArguments }

    public struct Request: Sendable {
        public let direction: String
        public let series: String
        public let start: Double
        public let channel: Int
        public let distancesCM: [Double]?

        public init(direction: String, series: String, start: Double, channel: Int, distancesCM: [Double]?) {
            self.direction = direction
            self.series = series
            self.start = start
            self.channel = channel
            self.distancesCM = distancesCM
        }
    }

    public static func request(direction: String, series: String) -> (command: String, duration: Double)? {
        guard let program = AcousticProgram(direction: direction, series: series) else { return nil }
        return (program.command, program.duration)
    }

    public static func analyze(recording: URL, request: Request) throws -> AcousticReport {
        guard let program = AcousticProgram(direction: request.direction, series: request.series),
            (0...1).contains(request.channel)
        else { throw Problem.invalidArguments }
        try validateDistances(request.distancesCM)
        let audio = try AcousticRecording.read(recording, channel: request.channel)
        return try analyze(recording: audio, program: program, request: request, synthetic: false)
    }

    static func analyze(
        recording: AcousticRecording, program: AcousticProgram, request: Request, synthetic: Bool
    ) throws -> AcousticReport {
        try validateDistances(request.distancesCM)
        guard (8_000...96_000).contains(recording.sampleRateHz), !recording.samples.isEmpty,
            (0...1).contains(request.channel), request.start.isFinite, request.start >= 0,
            request.start < Double(recording.samples.count) / Double(recording.sampleRateHz),
            AcousticProgram(direction: request.direction, series: request.series) == program
        else { throw Problem.invalidArguments }
        let attempts = observations(recording, program: program, start: request.start)
        let blocks = AcousticProgram.Block.allCases.map { count($0, attempts: attempts) }
        let normal = delays(.normal, attempts: attempts)
        let shifted = delays(.shifted, attempts: attempts)
        let failures = calibrationFailures(
            blocks, attempts: attempts, normal: normal, shifted: shifted, series: program.series)
        let estimates =
            failures.isEmpty
            ? estimates(
                normal: normal, shifted: shifted, distances: request.distancesCM,
                series: program.series) : nil
        return AcousticReport(
            calibrated: failures.isEmpty, direction: request.direction, series: program.series,
            sampleRateHz: recording.sampleRateHz, channel: synthetic ? nil : request.channel,
            provenance: synthetic ? "synthetic" : "unverified", attempts: attempts,
            blocks: blocks, failures: failures, estimates: estimates)
    }

    private static func validateDistances(_ distances: [Double]?) throws {
        guard let distances else { return }
        guard distances.count == 3, distances.allSatisfy({ $0.isFinite && (0...500).contains($0) }) else {
            throw Problem.invalidArguments
        }
    }

    private static func observations(
        _ recording: AcousticRecording, program: AcousticProgram, start: Double
    ) -> [AcousticReport.Attempt] {
        (0..<program.total).map { index in
            let expected = (start + Double(index) * AcousticProgram.interval) * Double(recording.sampleRateHz)
            let block = program.block(at: index)!
            guard expected < Double(recording.samples.count) else {
                return AcousticReport.Attempt(
                    index: index, block: block, sourceFrame: nil, returnFrame: nil,
                    observedMilliseconds: nil, score: nil, exclusion: "truncated")
            }
            let match = AcousticMatcher.match(
                samples: recording.samples, sampleRateHz: recording.sampleRateHz, expectedFrame: Int(expected))
            let lag: Double?
            if let source = match.sourceFrame, let received = match.receivedFrame, match.exclusion == nil {
                lag = Double(received - source) * 1_000 / Double(recording.sampleRateHz)
            } else {
                lag = nil
            }
            return AcousticReport.Attempt(
                index: index, block: block, sourceFrame: match.sourceFrame,
                returnFrame: match.receivedFrame, observedMilliseconds: lag,
                score: match.score, exclusion: match.exclusion)
        }
    }

    private static func count(
        _ block: AcousticProgram.Block, attempts: [AcousticReport.Attempt]
    ) -> AcousticReport.BlockCount {
        let rows = attempts.filter { $0.block == block }
        let valid = rows.filter { $0.observedMilliseconds != nil }.count
        let clean =
            block == .muted
            ? rows.filter { $0.sourceFrame != nil && $0.exclusion == "missingReturn" }.count : 0
        let excluded = rows.count - (block == .muted ? clean : valid)
        return AcousticReport.BlockCount(
            block: block, total: rows.count, validReturns: valid,
            cleanMuted: clean, excluded: excluded)
    }

    private static func delays(_ block: AcousticProgram.Block, attempts: [AcousticReport.Attempt]) -> [Double] {
        attempts.filter { $0.block == block }.compactMap(\.observedMilliseconds).sorted()
    }

    private static func calibrationFailures(
        _ blocks: [AcousticReport.BlockCount], attempts: [AcousticReport.Attempt],
        normal: [Double], shifted: [Double], series: AcousticProgram.Series
    ) -> [String] {
        let muted = blocks[0]
        var failures: [String] = []
        if muted.cleanMuted < 3 { failures.append("insufficientCleanMuted") }
        if muted.validReturns > 0 { failures.append("mutedReturn") }
        let unclear = attempts.contains {
            $0.block == .muted && $0.exclusion != nil
                && $0.exclusion != "missingReturn" && $0.exclusion != "missingSource"
        }
        if unclear { failures.append("unclearMuted") }
        if normal.count < (series == .pilot ? 3 : 30) { failures.append("insufficientNormal") }
        if shifted.count < 3 { failures.append("insufficientShifted") }
        let shift = Double(AcousticProgram.shiftMilliseconds)
        if !normal.isEmpty && !shifted.isEmpty && abs(median(shifted) - median(normal) - shift) > 20 {
            failures.append("incorrectShift")
        }
        return failures
    }

    private static func median(_ sorted: [Double]) -> Double {
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func estimates(
        normal: [Double], shifted: [Double], distances: [Double]?, series: AcousticProgram.Series
    ) -> AcousticReport.Estimates {
        let normalMedian = median(normal)
        let shiftedMedian = median(shifted)
        let p95 = series == .measure && normal.count >= 30 ? normal[(normal.count * 95 + 99) / 100 - 1] : nil
        let correction = distances.map { ($0[0] - $0[1] - $0[2]) * 10 / 343 }
        return AcousticReport.Estimates(
            normalMedianMilliseconds: normalMedian, shiftedMedianMilliseconds: shiftedMedian,
            shiftMilliseconds: shiftedMedian - normalMedian, p95Milliseconds: p95,
            correctedMedianMilliseconds: correction.map { normalMedian + $0 },
            correctedP95Milliseconds: correction.flatMap { value in p95.map { $0 + value } })
    }
}
