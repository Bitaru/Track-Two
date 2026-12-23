import ConversationCore
import Foundation
import Testing

@testable import LabControl

private struct AnalysisFixture {
    let rate = 8_000
    var mutedReturns: Set<Int> = []
    var missing: Set<Int> = []
    var missingReturns: Set<Int> = []
    var clipped: Set<Int> = []
    var reflected: Set<Int> = []
    var normalDelay = 350
    var shiftedDelay = 450
    var truncateAfter: Int?

    func recording(_ program: AcousticProgram) -> AcousticRecording {
        let count = (truncateAfter ?? (program.total * 3 + 4)) * rate
        var samples = [Float](repeating: 0, count: count)
        for index in 0..<program.total where !missing.contains(index) {
            let start = (1 + index * 3) * rate
            guard start + rate < samples.count else { continue }
            let burst = waveform(seed: UInt64(index + 41))
            add(burst, to: &samples, start: start, gain: clipped.contains(index) ? 5 : 1)
            let block = program.block(at: index)!
            if !missingReturns.contains(index) && (block != .muted || mutedReturns.contains(index)) {
                let delay = block == .shifted ? shiftedDelay : normalDelay
                add(burst, to: &samples, start: start + rate * delay / 1_000, gain: 0.4)
                if reflected.contains(index) {
                    add(burst, to: &samples, start: start + rate * (delay + 190) / 1_000, gain: 0.35)
                }
            }
        }
        return AcousticRecording(samples: samples, sampleRateHz: rate)
    }

    private func waveform(seed: UInt64) -> [Float] {
        var state = seed
        var filtered = 0.0
        return (0..<(rate * 12 / 100)).map { index in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Double(Int((state >> 32) & 0xffff)) / 32_768 - 1
            filtered = 0.55 * filtered + 0.45 * noise
            let time = Double(index) / Double(rate)
            let envelope =
                min(1, time / 0.01) * min(1, (0.12 - time) / 0.025)
                * (0.7 + 0.3 * sin(time * 90))
            return Float(filtered * envelope * 0.8)
        }
    }

    private func add(_ burst: [Float], to samples: inout [Float], start: Int, gain: Float) {
        for index in burst.indices where start + index < samples.count {
            samples[start + index] += burst[index] * gain
        }
    }
}

private func analysisRequest(_ program: AcousticProgram, distances: [Double]? = nil) -> AcousticAnalysis.Request {
    AcousticAnalysis.Request(
        direction: program.direction == .aToB ? "ab" : "ba", series: program.series.rawValue,
        start: 1, channel: 0, distancesCM: distances)
}

private func analyzeFixture(
    _ fixture: AnalysisFixture, program: AcousticProgram, distances: [Double]? = nil
) throws -> AcousticReport {
    try AcousticAnalysis.analyze(
        recording: fixture.recording(program), program: program,
        request: analysisRequest(program, distances: distances), synthetic: true)
}

@Test func t50AcousticAnalysisCalibratesBothDirectionsAndSeries() throws {
    for direction in ["ab", "ba"] {
        for series in ["pilot", "measure"] {
            let program = try #require(AcousticProgram(direction: direction, series: series))
            let report = try analyzeFixture(AnalysisFixture(), program: program)
            #expect(report.calibrated)
            #expect(report.attempts.count == program.total)
            #expect(report.blocks.map(\.total) == [4, program.count(.normal), 4])
            #expect(report.blocks[0].cleanMuted == 4)
            #expect(report.blocks[0].excluded == 0)
            #expect(report.blocks[1].cleanMuted == 0)
            #expect(report.blocks[2].cleanMuted == 0)
            let estimates = try #require(report.estimates)
            #expect(abs(estimates.normalMedianMilliseconds - 350) < 3)
            #expect(abs(estimates.shiftMilliseconds - 100) < 3)
            #expect((estimates.p95Milliseconds != nil) == (series == "measure"))
            #expect(estimates.correctedMedianMilliseconds == nil)
            let request = try #require(AcousticAnalysis.request(direction: direction, series: series))
            #expect(request.command == program.command)
            #expect(request.duration == program.duration)
        }
    }
}

@Test func t50AcousticAnalysisThresholdsAndMutedVeto() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "measure"))
    var fixture = AnalysisFixture()
    fixture.missing = Set(4..<10)
    let threshold = try analyzeFixture(fixture, program: program)
    #expect(threshold.calibrated)
    #expect(threshold.blocks[1].validReturns == 30)
    fixture.missing.insert(10)
    let insufficient = try analyzeFixture(fixture, program: program)
    #expect(!insufficient.calibrated)
    #expect(insufficient.failures.contains("insufficientNormal"))
    #expect(insufficient.estimates == nil)
    fixture.missing = []
    fixture.mutedReturns = [0]
    let veto = try analyzeFixture(fixture, program: program)
    #expect(!veto.calibrated)
    #expect(veto.failures.contains("mutedReturn"))
    #expect(veto.blocks[0].cleanMuted == 3)
    #expect(veto.blocks[0].validReturns == 1)
    #expect(veto.blocks[0].excluded == 1)
    #expect(veto.estimates == nil)
}

@Test func t50AcousticAnalysisPilotAndShiftedMinimums() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    var fixture = AnalysisFixture()
    fixture.missing = [4, 8]
    let enough = try analyzeFixture(fixture, program: program)
    #expect(enough.calibrated)
    #expect(enough.blocks[1].validReturns == 3)
    #expect(enough.blocks[2].validReturns == 3)
    fixture.missing = []
    fixture.missingReturns = [4, 8]
    let absentReturns = try analyzeFixture(fixture, program: program)
    #expect(absentReturns.calibrated)
    #expect(absentReturns.attempts[4].exclusion == "missingReturn")
    #expect(absentReturns.attempts[8].exclusion == "missingReturn")
    #expect(absentReturns.blocks[1].cleanMuted == 0)
    #expect(absentReturns.blocks[2].cleanMuted == 0)
    #expect(absentReturns.blocks[1].excluded == 1)
    #expect(absentReturns.blocks[2].excluded == 1)
    fixture.missingReturns = []
    fixture.missing = [4, 5, 8]
    let tooFewNormal = try analyzeFixture(fixture, program: program)
    #expect(tooFewNormal.failures.contains("insufficientNormal"))
    fixture.missing = [8, 9]
    let tooFewShifted = try analyzeFixture(fixture, program: program)
    #expect(tooFewShifted.failures.contains("insufficientShifted"))
    #expect(tooFewShifted.estimates == nil)
}

@Test func t50AcousticAnalysisUnclearControlsAndWrongShift() throws {
    let program = try #require(AcousticProgram(direction: "ba", series: "pilot"))
    var fixture = AnalysisFixture()
    fixture.missing = [0]
    let silent = try analyzeFixture(fixture, program: program)
    #expect(silent.calibrated)
    #expect(silent.attempts[0].exclusion == "missingSource")
    #expect(silent.blocks[0].cleanMuted == 3)
    #expect(silent.blocks[0].excluded == 1)
    fixture.missing = [0, 1]
    let insufficient = try analyzeFixture(fixture, program: program)
    #expect(!insufficient.calibrated)
    #expect(insufficient.failures.contains("insufficientCleanMuted"))
    #expect(insufficient.blocks[0].cleanMuted == 2)
    #expect(insufficient.blocks[0].excluded == 2)
    fixture.missing = []
    fixture.clipped = [0]
    let clipped = try analyzeFixture(fixture, program: program)
    #expect(!clipped.calibrated)
    #expect(clipped.attempts[0].exclusion == "clipped")
    #expect(clipped.failures.contains("unclearMuted"))
    fixture.clipped = []
    fixture.reflected = [0]
    fixture.mutedReturns = [0]
    let reflection = try analyzeFixture(fixture, program: program)
    #expect(!reflection.calibrated)
    #expect(reflection.attempts[0].exclusion == "ambiguous")
    #expect(reflection.failures.contains("unclearMuted"))
    fixture.reflected = []
    fixture.mutedReturns = []
    fixture.shiftedDelay = 350
    let wrong = try analyzeFixture(fixture, program: program)
    #expect(!wrong.calibrated)
    #expect(wrong.failures.contains("incorrectShift"))
    fixture.shiftedDelay = 250
    #expect(try !analyzeFixture(fixture, program: program).calibrated)
    fixture.shiftedDelay = 469
    #expect(try analyzeFixture(fixture, program: program).calibrated)
    fixture.shiftedDelay = 472
    #expect(try !analyzeFixture(fixture, program: program).calibrated)
}

@Test func t50AcousticAnalysisTruncationAndGeometry() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    var fixture = AnalysisFixture()
    fixture.truncateAfter = 23
    let cropped = try analyzeFixture(fixture, program: program)
    #expect(!cropped.calibrated)
    #expect(cropped.attempts.count == program.total)
    #expect(cropped.attempts.last?.exclusion == "truncated")
    fixture.truncateAfter = nil
    let report = try analyzeFixture(fixture, program: program, distances: [100, 20, 30])
    let estimates = try #require(report.estimates)
    let corrected = try #require(estimates.correctedMedianMilliseconds)
    #expect(abs(corrected - estimates.normalMedianMilliseconds - 500 / 343) < 0.001)
    for distances in [[1.0, 2], [1, 2, 501], [1, .nan, 2], [-1, 2, 3]] {
        #expect(throws: AcousticAnalysis.Problem.self) {
            try analyzeFixture(fixture, program: program, distances: distances)
        }
    }
}

private func appendWaveInteger(_ value: UInt32, bytes: Int, data: inout Data) {
    for index in 0..<bytes {
        data.append(UInt8(truncatingIfNeeded: value >> (index * 8)))
    }
}

private func writeAnalysisWave(_ recording: AcousticRecording, to url: URL) throws {
    let size = UInt32(recording.samples.count * 2)
    var data = Data("RIFF".utf8)
    appendWaveInteger(size + 36, bytes: 4, data: &data)
    data.append(contentsOf: "WAVEfmt ".utf8)
    appendWaveInteger(16, bytes: 4, data: &data)
    appendWaveInteger(1, bytes: 2, data: &data)
    appendWaveInteger(1, bytes: 2, data: &data)
    appendWaveInteger(UInt32(recording.sampleRateHz), bytes: 4, data: &data)
    appendWaveInteger(UInt32(recording.sampleRateHz * 2), bytes: 4, data: &data)
    appendWaveInteger(2, bytes: 2, data: &data)
    appendWaveInteger(16, bytes: 2, data: &data)
    data.append(contentsOf: "data".utf8)
    appendWaveInteger(size, bytes: 4, data: &data)
    for sample in recording.samples {
        let value = Int16(max(-32_768, min(32_767, Int(sample * 32_767))))
        appendWaveInteger(UInt32(UInt16(bitPattern: value)), bytes: 2, data: &data)
    }
    try data.write(to: url)
}

@Test func t50AcousticAnalysisImportedRecording() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try writeAnalysisWave(AnalysisFixture().recording(program), to: url)
    let report = try AcousticAnalysis.analyze(recording: url, request: analysisRequest(program))
    #expect(report.calibrated)
    #expect(report.provenance == "unverified")
    #expect(report.channel == 0)
    #expect(report.sampleRateHz == 8_000)
}

@Test func t50AcousticAnalysisBoundsAndJSON() throws {
    let program = try #require(AcousticProgram(direction: "ba", series: "pilot"))
    let recording = AnalysisFixture().recording(program)
    for start in [-1.0, .nan, .infinity, Double(recording.samples.count)] {
        let request = AcousticAnalysis.Request(
            direction: "ba", series: "pilot", start: start,
            channel: 0, distancesCM: nil)
        #expect(throws: AcousticAnalysis.Problem.self) {
            try AcousticAnalysis.analyze(recording: recording, program: program, request: request, synthetic: true)
        }
    }
    #expect(AcousticAnalysis.request(direction: "AB", series: "pilot") == nil)
    let report = try analyzeFixture(AnalysisFixture(), program: program)
    let data = try JSONEncoder().encode(report)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["calibrated"] as? Bool == true)
    #expect(json["provenance"] as? String == "synthetic")
    #expect(json["h4"] as? String == "NOT_TESTED")
    #expect(json["latency"] as? String == "NOT_TESTED")
    #expect(json["samples"] == nil)
    #expect(json["path"] == nil)
}
