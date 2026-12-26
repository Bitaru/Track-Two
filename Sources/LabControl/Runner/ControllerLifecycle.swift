import AppKit
import Foundation

extension Controller {
    #if TRACK_TWO_LOCAL
    public static let expectedBundleIdentifier = "local.tracktwo.app"
    #elseif TRACK_TWO_BETA
    public static let expectedBundleIdentifier = "com.bitaru.tracktwo"
    #else
    public static let expectedBundleIdentifier = "local.intercom.lab"
    #endif

    enum Client {
        case laboratory
        case trackTwo(TrackTwoCancellation)

        var cancellation: TrackTwoCancellation? {
            if case .trackTwo(let cancellation) = self { return cancellation }
            return nil
        }

        func workerConfiguration(for store: RunStore) -> NSWorkspace.OpenConfiguration {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.arguments = ["--worker", store.directory.appendingPathComponent("request.json").path]
            if store.request.command == "listen" {
                let diagnostics = switch self {
                case .laboratory: "1"
                case .trackTwo: "0"
                }
                config.activates = diagnostics == "1"
                config.environment = [ListeningSelection.diagnosticsKey: diagnostics]
            } else if store.request.command == "bluetooth-authorize", case .trackTwo = self {
                config.environment = [ListeningSelection.diagnosticsKey: "0"]
            }
            return config
        }
    }
    static func validatedExecutable(bundle: URL, identifier: String?, executable: URL?) throws -> URL {
        let canonicalBundle = bundle.standardizedFileURL.resolvingSymlinksInPath()
        let expected = canonicalBundle.appendingPathComponent("Contents/MacOS/intercom-lab")
            .standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalBundle.pathExtension.lowercased() == "app",
              identifier == expectedBundleIdentifier,
              let metadata = Bundle(url: canonicalBundle),
              metadata.bundleIdentifier == expectedBundleIdentifier,
              metadata.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "intercom-lab",
              expected.path == canonicalBundle.path + "/Contents/MacOS/intercom-lab",
              executable?.standardizedFileURL.resolvingSymlinksInPath().path == expected.path,
              (try? FileManager.default.attributesOfItem(atPath: expected.path)[.type] as? FileAttributeType)
                  == .typeRegular,
              FileManager.default.isExecutableFile(atPath: expected.path)
        else { throw RunContractError.invalidIdentity }
        return expected
    }

    static func bundleURL(mainBundle: URL, identifier: String?, executable: URL?, argument: String) throws -> URL {
        let bundle = mainBundle.standardizedFileURL.resolvingSymlinksInPath()
        let executableURL = executable?.standardizedFileURL.resolvingSymlinksInPath()
        let argumentURL = URL(fileURLWithPath: argument).standardizedFileURL.resolvingSymlinksInPath()
        if bundle.pathExtension.lowercased() == "app" || containingApp(argumentURL) != nil
            || executableURL.flatMap(containingApp) != nil {
            let expected = try validatedExecutable(bundle: mainBundle, identifier: identifier, executable: executable)
            guard argumentURL.path == expected.path else { throw RunContractError.invalidIdentity }
            return bundle
        }
        var directory = argumentURL
        directory.deleteLastPathComponent()
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory.appendingPathComponent(".local/IntercomLab.app")
            }
            directory.deleteLastPathComponent()
        }
        throw RunContractError.invalidPath
    }

    private static func containingApp(_ url: URL) -> URL? {
        var directory = url
        while directory.path != "/" {
            if directory.pathExtension.lowercased() == "app" { return directory }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    static let listenReleaseFailure = "Listening stopped unexpectedly. Track Two could not confirm headset release. "
        + "Pause playback, check Mac output, and explicitly reopen the app."

    static func missingResult(store: RunStore, outcome: RunOutcome) -> RunResult {
        let listening = store.request.command == "listen"
        return RunResult(request: store.request, requestHash: store.manifest.requestHash,
                         complete: true, outcome: listening ? .error : outcome,
                         limitations: [listening ? listenReleaseFailure
                                       : "Worker did not publish a final result before shutdown"])
    }

    static func finalOutcome(_ result: RunResult, stopOutcome: RunOutcome?, deadlineExpired: Bool,
                             listening: Bool) -> RunOutcome {
        if listening && result.limitations.contains(where: {
            $0.hasSuffix(ListeningSelection.Feedback.releaseWarning)
        }) && result.outcome != .failed && result.outcome != .error {
            return .error
        }
        let timedOut = stopOutcome == .timedOut
            || (stopOutcome == nil && result.outcome == .cancelled && deadlineExpired)
        guard timedOut, result.outcome != .failed, result.outcome != .error else { return result.outcome }
        return .timedOut
    }

    static func classifiedResult(_ result: RunResult, store: RunStore, stopOutcome: RunOutcome?,
                                 deadlineExpired: Bool) -> RunResult {
        let outcome = finalOutcome(result, stopOutcome: stopOutcome, deadlineExpired: deadlineExpired,
                                   listening: store.request.command == "listen")
        guard outcome != result.outcome else { return result }
        var limitations = result.limitations
        if outcome == .timedOut {
            limitations.append(store.request.command == "listen"
                               ? ListeningSelection.Feedback.timeout : "Controller deadline expired")
        }
        return RunResult(request: store.request, requestHash: store.manifest.requestHash,
                         complete: result.complete, outcome: outcome, gates: result.gates, limitations: limitations)
    }

    enum LaunchIdentity {
        case matching
        case unavailable
        case mismatch
    }

    static func launchIdentity(bundle: URL, applicationBundle: URL?, executable: URL?) -> LaunchIdentity {
        let expectedBundle = bundle.standardizedFileURL.resolvingSymlinksInPath().path
        let expectedExecutable = bundle.appendingPathComponent("Contents/MacOS/intercom-lab")
            .standardizedFileURL.resolvingSymlinksInPath().path
        let actualBundle = applicationBundle?.standardizedFileURL.resolvingSymlinksInPath().path
        let actualExecutable = executable?.standardizedFileURL.resolvingSymlinksInPath().path
        if let actualBundle, actualBundle != expectedBundle { return .mismatch }
        if let actualExecutable, actualExecutable != expectedExecutable { return .mismatch }
        return actualBundle == nil || actualExecutable == nil ? .unavailable : .matching
    }

    static func acceptsWorker(heartbeatPID: pid_t, candidatePID: pid_t, callbackPID: pid_t?,
                              identity: LaunchIdentity, state: (terminated: Bool, completed: Bool)) -> Bool {
        guard heartbeatPID == candidatePID, callbackPID == nil || callbackPID == candidatePID,
              !state.terminated || state.completed else { return false }
        switch identity {
        case .matching: return true
        case .mismatch: return false
        case .unavailable:
            return state.terminated && state.completed && callbackPID == candidatePID
        }
    }

    static func matchesLaunch(bundle: URL, applicationBundle: URL?, executable: URL?,
                              completedAndTerminated: Bool = false) -> Bool {
        switch launchIdentity(bundle: bundle, applicationBundle: applicationBundle, executable: executable) {
        case .matching: return true
        case .unavailable: return completedAndTerminated
        case .mismatch: return false
        }
    }
}
