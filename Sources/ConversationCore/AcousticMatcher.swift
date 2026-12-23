import Foundation

/// Offline, single-channel matching. The direct burst must be the first prominent
/// broadband event near the cue, and its return must retain recognizable waveform
/// detail, be quieter, and not overlap another comparable return. This is not a
/// voice recognizer and cannot establish that a detected path is a human listener.
/// For a return before 120 ms, both its attack and its less-masked 80–110 ms
/// tail must correlate; a short burst without that tail is deliberately censored.
public enum AcousticMatcher {
    public struct Match: Sendable {
        public let sourceFrame: Int?
        public let receivedFrame: Int?
        public let score: Double?
        public let exclusion: String?
    }

    private struct Peak {
        let position: Int
        let score: Double
        let overlap: Bool
    }

    private struct Search {
        let source: Int
        let sourceFrame: Int
        let stride: Int
        let rate: Double
        let count: Int
        let energy: Double
    }

    private struct Reduced {
        let values: [Double]
        let clipped: Bool
    }

    private struct Segment {
        let source: Int
        let candidate: Int
        let count: Int
        let energy: Double
    }

    public static func match(samples: [Float], sampleRateHz: Int, expectedFrame: Int) -> Match {
        guard (8_000...96_000).contains(sampleRateHz), expectedFrame >= 0,
            expectedFrame < samples.count
        else { return result("invalid") }
        let radius = sampleRateHz * 65 / 100
        let start = max(0, expectedFrame - radius)
        let window = radius + sampleRateHz * 152 / 100
        let end = expectedFrame + min(samples.count - expectedFrame, window)
        let stride = max(1, sampleRateHz / 4_000)
        guard let input = reduce(samples, start: start, end: end, stride: stride) else {
            return result("invalid")
        }
        if input.clipped { return result("clipped") }
        let reduced = input.values
        let rate = Double(sampleRateHz) / Double(stride)
        let bin = max(1, Int(rate * 0.01))
        let sourceEnd = min(reduced.count, (expectedFrame - start + radius) / stride)
        guard sourceEnd >= bin else { return result("truncated") }
        guard let source = findSource(reduced, end: sourceEnd, bin: bin) else {
            return result(expectedFrame < radius ? "truncated" : "missingSource")
        }
        let sourceFrame = start + source * stride
        guard start != 0 || source >= bin else { return result("truncated") }
        return analyzeSource(reduced, source: source, sourceFrame: sourceFrame, stride: stride, rate: rate)
    }

    private static func findSource(_ values: [Double], end: Int, bin: Int) -> Int? {
        var energies = [Double]()
        var offset = 0
        while offset + bin <= end {
            energies.append(energy(values, offset, bin) / Double(bin))
            offset += bin
        }
        guard let maximum = energies.max(), maximum >= 0.000_001,
            let prominentBin = energies.firstIndex(where: { $0 >= maximum * 0.12 })
        else { return nil }
        let floor = energies.sorted()[energies.count / 2]
        let onsetThreshold = max(maximum * 0.015, floor * 4)
        var sourceBin = prominentBin
        while sourceBin > 0, energies[sourceBin - 1] >= onsetThreshold {
            sourceBin -= 1
        }
        return sourceBin * bin
    }

    private static func analyzeSource(
        _ values: [Double], source: Int, sourceFrame: Int,
        stride: Int, rate: Double
    ) -> Match {
        let count = Int(rate * 0.07)
        guard source + Int(rate * 1.4) + Int(rate * 0.12) <= values.count else {
            return result("truncated", source: sourceFrame)
        }
        let sourceEnergy = energy(values, source, count)
        guard sourceEnergy / Double(count) >= 0.000_001 else { return result("missingSource") }
        if periodic(values, source, count, rate, sourceEnergy) {
            return result("ambiguous", source: sourceFrame)
        }
        return findReturn(
            values,
            Search(
                source: source, sourceFrame: sourceFrame, stride: stride,
                rate: rate, count: count, energy: sourceEnergy))
    }

    private static func reduce(_ samples: [Float], start: Int, end: Int, stride: Int) -> Reduced? {
        var values = [Double]()
        values.reserveCapacity((end - start) / stride + 1)
        var clipped = false
        var position = start
        while position + stride <= end {
            var sum = 0.0
            for index in position..<(position + stride) {
                let value = samples[index]
                guard value.isFinite else { return nil }
                if abs(value) >= 0.999 { clipped = true }
                sum += Double(value)
            }
            values.append(sum / Double(stride))
            position += stride
        }
        return Reduced(values: values, clipped: clipped)
    }

    private static func findReturn(_ values: [Double], _ search: Search) -> Match {
        let source = search.source
        let sourceFrame = search.sourceFrame
        let stride = search.stride
        let rate = search.rate
        let count = search.count
        let templateEnergy = search.energy
        let last = Int(rate * 1.4)
        var prefix = [Double](repeating: 0, count: values.count + 1)
        for index in values.indices { prefix[index + 1] = prefix[index] + values[index] * values[index] }
        let peaks = findPeaks(values, prefix, search)
        let tailOffset = Int(rate * 0.08)
        let tailCount = Int(rate * 0.03)
        let tailEnergy = energy(values, source + tailOffset, tailCount)
        guard let best = peaks.max(by: { $0.score < $1.score }) else {
            let quietStart = source + Int(rate * 0.15)
            let quietEnd = min(values.count, source + last + count)
            let unexplained = prefix[quietEnd] - prefix[quietStart]
            return result(unexplained > templateEnergy * 0.03 ? "ambiguous" : "missingReturn", source: sourceFrame)
        }
        let separation = Int(rate * 0.025)
        if peaks.contains(where: { abs($0.position - best.position) > separation && $0.score >= best.score * 0.8 }) {
            return result("ambiguous", source: sourceFrame)
        }
        let received = source + best.position
        let energyOffset = best.overlap ? tailOffset : 0
        let energyCount = best.overlap ? tailCount : count
        let referenceEnergy = best.overlap ? tailEnergy : templateEnergy
        let receivedEnergy = prefix[received + energyOffset + energyCount] - prefix[received + energyOffset]
        guard receivedEnergy < referenceEnergy * 0.81 else {
            return result("ambiguous", source: sourceFrame)
        }
        return Match(
            sourceFrame: sourceFrame, receivedFrame: sourceFrame + best.position * stride,
            score: best.score, exclusion: nil)
    }

    private static func findPeaks(_ values: [Double], _ prefix: [Double], _ search: Search) -> [Peak] {
        let rate = search.rate
        let source = search.source
        let earlyCount = Int(rate * 0.04)
        let attackCount = Int(rate * 0.028)
        let tailOffset = Int(rate * 0.08)
        let tailCount = Int(rate * 0.03)
        let earlyEnergy = energy(values, source, earlyCount)
        let attackEnergy = energy(values, source, attackCount)
        let tailEnergy = energy(values, source + tailOffset, tailCount)
        var peaks = [Peak]()
        for lag in Int((rate * 0.045).rounded(.up))...Int(rate * 1.4) {
            let candidate = source + lag
            if lag < Int(rate * 0.12) {
                guard earlyEnergy > 0, tailEnergy > search.energy * 0.01 else { continue }
                let early = correlation(
                    values, prefix,
                    Segment(
                        source: source, candidate: candidate, count: earlyCount, energy: earlyEnergy
                    ))
                guard early >= 0.26 else { continue }
                let tailStart = candidate + tailOffset
                guard prefix[tailStart + tailCount] - prefix[tailStart] >= tailEnergy * 0.01 else { continue }
                let tail = correlation(
                    values, prefix,
                    Segment(
                        source: source + tailOffset, candidate: tailStart, count: tailCount, energy: tailEnergy
                    ))
                if tail >= 0.3 {
                    peaks.append(Peak(position: lag, score: min(early, tail), overlap: true))
                }
            } else {
                let score = correlation(
                    values, prefix,
                    Segment(
                        source: source, candidate: candidate, count: search.count, energy: search.energy
                    ))
                guard score >= 0.52, attackEnergy > 0 else { continue }
                let attack = correlation(
                    values, prefix,
                    Segment(
                        source: source, candidate: candidate, count: attackCount, energy: attackEnergy
                    ))
                if attack >= 0.5 {
                    peaks.append(Peak(position: lag, score: min(score, attack), overlap: false))
                }
            }
        }
        return peaks
    }

    private static func correlation(_ values: [Double], _ prefix: [Double], _ segment: Segment) -> Double {
        let candidateEnergy = prefix[segment.candidate + segment.count] - prefix[segment.candidate]
        guard candidateEnergy > segment.energy * 0.0004 else { return 0 }
        var dot = 0.0
        for index in 0..<segment.count {
            dot += values[segment.source + index] * values[segment.candidate + index]
        }
        return abs(dot) / sqrt(segment.energy * candidateEnergy)
    }

    private static func periodic(
        _ values: [Double], _ source: Int, _ count: Int,
        _ rate: Double, _ sourceEnergy: Double
    ) -> Bool {
        let limit = min(Int(rate * 0.02), count / 2)
        guard limit >= 2 else { return false }
        for lag in 2...limit {
            let length = count - lag
            let firstEnergy = energy(values, source, length)
            let secondEnergy = energy(values, source + lag, length)
            guard firstEnergy > sourceEnergy * 0.1, secondEnergy > sourceEnergy * 0.1 else { continue }
            var dot = 0.0
            for index in 0..<length { dot += values[source + index] * values[source + lag + index] }
            guard abs(dot) / sqrt(firstEnergy * secondEnergy) > 0.85 else { continue }
            let attackLength = min(count, Int(rate * 0.028)) - lag
            guard attackLength > 0 else { continue }
            let attackFirst = energy(values, source, attackLength)
            let attackSecond = energy(values, source + lag, attackLength)
            guard attackFirst > 0, attackSecond > 0 else { continue }
            var attackDot = 0.0
            for index in 0..<attackLength {
                attackDot += values[source + index] * values[source + lag + index]
            }
            if abs(attackDot) / sqrt(attackFirst * attackSecond) > 0.85 { return true }
        }
        return false
    }

    private static func energy(_ values: [Double], _ start: Int, _ count: Int) -> Double {
        var sum = 0.0
        for index in start..<(start + count) { sum += values[index] * values[index] }
        return sum
    }

    private static func result(_ exclusion: String, source: Int? = nil) -> Match {
        Match(sourceFrame: source, receivedFrame: nil, score: nil, exclusion: exclusion)
    }
}
