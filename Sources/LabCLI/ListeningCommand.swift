import Foundation
import LabControl

enum ListeningCommand {
    #if !TRACK_TWO_BETA
    static func run(arguments: [String], usage: String) -> Never {
        if arguments == ["--help"] {
            print("Usage: intercom-lab listen --config FILE --run-dir ABS_NEW_DIR")
            exit(0)
        }
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            guard index + 1 < arguments.count,
                  ["--config", "--run-dir"].contains(arguments[index]),
                  values[arguments[index]] == nil, !arguments[index + 1].isEmpty,
                  !arguments[index + 1].hasPrefix("--") else { fail(usage, 4) }
            values[arguments[index]] = arguments[index + 1]
            index += 2
        }
        guard let config = values["--config"], let path = values["--run-dir"], path.hasPrefix("/") else {
            fail(usage, 4)
        }
        let selection: Data
        do {
            selection = try Data(contentsOf: URL(fileURLWithPath: config))
            _ = try JSONDecoder().decode(Selection.self, from: selection)
        } catch { fail("Invalid configuration.", 4) }
        do {
            let report = try Controller.run(command: "listen", directory: URL(fileURLWithPath: path),
                                            duration: ListeningSelection.maximumDuration, selectionJSON: selection)
            emit(report)
            exit(report.result.outcome.exitCode)
        } catch is Selection.Problem {
            fail("Headset routes are unavailable or invalid. Reconnect the headsets in Bluetooth and try again.", 3)
        } catch Controller.ConfigurationError.invalid {
            fail("Invalid headset selection.", 4)
        } catch HardwareLease.Problem.busy {
            fail("HARDWARE_BUSY", 6)
        } catch {
            fail("Listening could not be launched or the run directory is unavailable.", 5)
        }
    }

    #endif

    @MainActor static func launch() -> Int32 {
        ListeningSelection.launch()
    }
}
