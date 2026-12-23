import Darwin
import Foundation
import LabControl

#if !TRACK_TWO_BETA
enum AcousticCommand {
    static func run(_ args: [String]) -> Never {
        let analysis = args[0] == "acoustic-analysis"
        let allowed =
            analysis
            ? ["--recording", "--direction", "--series", "--start", "--channel", "--distances-cm"]
            : ["--direction", "--series", "--config", "--run-dir"]
        var values: [String: String] = [:]
        var index = 1
        while index < args.count {
            guard index + 1 < args.count, allowed.contains(args[index]), values[args[index]] == nil,
                !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--")
            else { fail(usage, 4) }
            values[args[index]] = args[index + 1]
            index += 2
        }
        guard let direction = values["--direction"], let series = values["--series"],
            let program = AcousticAnalysis.request(direction: direction, series: series)
        else { fail(usage, 4) }
        if analysis { analyze(values, direction: direction, series: series) }
        guard let config = values["--config"], let path = values["--run-dir"], path.hasPrefix("/") else {
            fail(usage, 4)
        }
        let selection: Data
        do {
            selection = try Data(contentsOf: URL(fileURLWithPath: config))
            _ = try JSONDecoder().decode(Selection.self, from: selection)
        } catch { fail("Invalid configuration", 4) }
        do {
            let report = try Controller.run(
                command: program.command, directory: URL(fileURLWithPath: path),
                duration: program.duration, selectionJSON: selection)
            emit(["status": report.result.outcome.exitCode == 0 ? "completed" : "not completed"])
            exit(report.result.outcome.exitCode)
        } catch Controller.ConfigurationError.invalid {
            fail("Invalid configuration", 4)
        } catch Selection.Problem.unavailable {
            fail("Connect the selected endpoints.", 3)
        } catch HardwareLease.Problem.busy {
            fail("HARDWARE_BUSY", 6)
        } catch {
            fail("Acoustic diagnostic failed", 5)
        }
    }

    private static func analyze(_ values: [String: String], direction: String, series: String) -> Never {
        let channelValue = values["--channel"] ?? "0"
        guard let path = values["--recording"], path.hasPrefix("/"),
            let raw = values["--start"], let start = Double(raw), start.isFinite, start >= 0,
            ["0", "1"].contains(channelValue), let channel = Int(channelValue)
        else { fail(usage, 4) }
        var distances: [Double]?
        if let rawDistances = values["--distances-cm"] {
            let parts = rawDistances.split(separator: ",", omittingEmptySubsequences: false)
            let parsed = parts.compactMap { Double($0) }
            guard parsed.count == 3, parts.count == 3,
                parsed.allSatisfy({ $0.isFinite && (0...500).contains($0) })
            else { fail(usage, 4) }
            distances = parsed
        }
        let request = AcousticAnalysis.Request(
            direction: direction, series: series, start: start, channel: channel, distancesCM: distances)
        do {
            let report = try AcousticAnalysis.analyze(recording: URL(fileURLWithPath: path), request: request)
            emit(report)
            exit(report.calibrated ? 0 : 3)
        } catch { fail("Invalid acoustic recording or arguments", 4) }
    }
}
#endif
