import Foundation
import Darwin

/// A read-only description of the local build and launch environment.
public struct DoctorSnapshot: Codable, Sendable {
    public struct Observation: Codable, Sendable {
        public let value: String?
        public let unavailable: String?

        fileprivate static func known(_ value: String) -> Self {
            Self(value: value, unavailable: nil)
        }
        fileprivate static func unknown(_ reason: String) -> Self {
            Self(value: nil, unavailable: reason)
        }
    }

    public struct CommandResult: Codable, Sendable {
        public let executable: String
        public let arguments: [String]
        public let exitStatus: Int32?
        public let timedOut: Bool
        public let stdout: String
        public let stderr: String
        public let error: String?
        public let outputTruncated: Bool
    }

    public let schemaVersion: Int
    public let osVersion: Observation
    public let osBuild: Observation
    public let model: Observation
    public let architecture: Observation
    public let swiftToolchain: Observation
    public let macOSSDK: Observation
    public let deploymentTarget: String
    public let bundlePath: Observation
    public let bundleExists: Observation
    public let bundleExecutable: Observation
    public let bundleIdentifier: Observation
    public let signature: Observation
    public let signingIdentity: Observation
    public let designatedRequirement: Observation
    public let audioInputEntitlement: Observation
    public let graphicalSession: Observation
    public let commands: [CommandResult]

    public static func collect(bundleURL: URL?) throws -> DoctorSnapshot {
        try collect(bundleURL: bundleURL, run: runCommand)
    }

    // Injection keeps failed and incomplete system observations testable without launching tools.
    static func collect(bundleURL: URL?, run: (String, [String]) throws -> CommandResult) throws -> DoctorSnapshot {
        var commands: [CommandResult] = []
        func invoke(_ executable: String, _ arguments: [String]) throws -> CommandResult {
            let result = try run(executable, arguments)
            commands.append(result)
            return result
        }
        func observation(_ result: CommandResult, output: String? = nil) -> Observation {
            if result.timedOut { return .unknown("Command timed out") }
            if let error = result.error { return .unknown(error) }
            guard result.exitStatus == 0 else {
                return .unknown("Command failed (exit \(result.exitStatus.map(String.init) ?? "unknown")): \(result.stderr)")
            }
            guard !result.outputTruncated else { return .unknown("Command output exceeded the limit") }
            let value = (output ?? result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? .unknown("Command returned no value") : .known(value)
        }
        let osVersion = try observation(invoke("/usr/bin/sw_vers", ["-productVersion"]))
        let osBuild = try observation(invoke("/usr/bin/sw_vers", ["-buildVersion"]))
        let model = try observation(invoke("/usr/sbin/sysctl", ["-n", "hw.model"]))
        let architecture = try observation(invoke("/usr/bin/uname", ["-m"]))
        let swift = try observation(invoke("/usr/bin/xcrun", ["swift", "--version"]))
        let sdk = try observation(invoke("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-version"]))
        // The domain dump can contain other apps' environment and service details.
        // Keep only the exit status, never the command output in a diagnostic.
        let sessionResult = try run("/bin/launchctl", ["print", "gui/\(getuid())"])
        let session: Observation = sessionResult.timedOut || sessionResult.error != nil || sessionResult.exitStatus != 0
            ? .unknown("GUI launch domain could not be established") : .known("available")

        var path: Observation = .unknown("No bundle path supplied")
        var exists: Observation = .unknown("No bundle path supplied")
        var executable: Observation = .unknown("No bundle path supplied")
        var identifier: Observation = .unknown("No bundle path supplied")
        var signature: Observation = .unknown("No bundle path supplied")
        var identity: Observation = .unknown("No bundle path supplied")
        var requirement: Observation = .unknown("No bundle path supplied")
        var entitlement: Observation = .unknown("No bundle path supplied")
        if let bundleURL {
            path = .known(bundleURL.path)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
                exists = .known("true")
                let infoURL = bundleURL.appendingPathComponent("Contents/Info.plist")
                let info = (try? Data(contentsOf: infoURL)).flatMap {
                    (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
                }
                if let id = info?["CFBundleIdentifier"] as? String, !id.isEmpty { identifier = .known(id) }
                else { identifier = .unknown("Bundle identifier missing or unreadable") }
                if let name = info?["CFBundleExecutable"] as? String, !name.isEmpty,
                   name == URL(fileURLWithPath: name).lastPathComponent {
                    let url = bundleURL.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
                    executable = .known(FileManager.default.isExecutableFile(atPath: url.path) ? "available" : "missing or not executable")
                } else { executable = .unknown("Bundle executable missing or unreadable") }
                let verify = try invoke("/usr/bin/codesign", ["--verify", "--strict", bundleURL.path])
                if verify.timedOut || verify.error != nil || verify.exitStatus == nil {
                    signature = .unknown("Signature verification unavailable; see command result")
                } else { signature = .known(verify.exitStatus == 0 ? "valid" : "invalid") }
                let details = try invoke("/usr/bin/codesign", ["-dvv", bundleURL.path])
                let identityLine = details.stderr.components(separatedBy: .newlines).first {
                    $0.hasPrefix("Authority=") || $0 == "Signature=adhoc"
                }
                if let identityLine {
                    identity = observation(details, output: identityLine)
                } else {
                    let result = observation(details)
                    identity = .unknown(result.unavailable ?? "Signing identity not reported")
                }
                let req = try invoke("/usr/bin/codesign", ["-dr", "-", bundleURL.path])
                let requirementOutput = req.stderr.contains("designated =>") ? req.stderr : req.stdout
                if requirementOutput.contains("designated =>") {
                    requirement = observation(req, output: requirementOutput)
                } else {
                    let result = observation(req)
                    requirement = .unknown(result.unavailable ?? "Designated requirement not reported")
                }
                let ent = try invoke("/usr/bin/codesign", ["-d", "--entitlements", ":-", bundleURL.path])
                let rawEntitlement = observation(ent)
                if let xml = rawEntitlement.value, let data = xml.data(using: .utf8),
                   let dictionary = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
                    if let enabled = dictionary["com.apple.security.device.audio-input"] as? Bool {
                        entitlement = .known(enabled ? "enabled" : "disabled")
                    } else { entitlement = .known("absent") }
                } else { entitlement = .unknown(rawEntitlement.unavailable ?? "Entitlements were not a readable property list") }
            } else {
                exists = .known("false")
                executable = .unknown("Bundle does not exist or is not a directory")
                identifier = executable; signature = executable; identity = executable
                requirement = executable; entitlement = executable
            }
        }
        return DoctorSnapshot(schemaVersion: 1, osVersion: osVersion, osBuild: osBuild, model: model,
                              architecture: architecture, swiftToolchain: swift, macOSSDK: sdk,
                              deploymentTarget: "13.0", bundlePath: path, bundleExists: exists,
                              bundleExecutable: executable, bundleIdentifier: identifier, signature: signature,
                              signingIdentity: identity, designatedRequirement: requirement,
                              audioInputEntitlement: entitlement, graphicalSession: session, commands: commands)
    }

    private static func runCommand(_ executable: String, _ arguments: [String]) throws -> CommandResult {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let outURL = directory.appendingPathComponent("stdout")
        let errURL = directory.appendingPathComponent("stderr")
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
              FileManager.default.createFile(atPath: errURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer { try? out.close(); try? err.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let statusOnly = executable == "/bin/launchctl"
        process.standardOutput = statusOnly ? FileHandle.nullDevice : out
        process.standardError = statusOnly ? FileHandle.nullDevice : err
        process.standardInput = FileHandle.nullDevice
        var launchError: String?
        var timedOut = false
        do {
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
            if process.isRunning {
                timedOut = true
                kill(process.processIdentifier, SIGKILL)
            }
        } catch { launchError = error.localizedDescription }
        // Never wait on inherited pipes or a child that has not exited.
        let status: Int32? = launchError == nil && !process.isRunning ? process.terminationStatus : nil
        func readOutput(_ url: URL) throws -> (String, Bool) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 65_537) ?? Data()
            return (String(decoding: data.prefix(65_536), as: UTF8.self), data.count > 65_536)
        }
        let (stdout, outTruncated) = try readOutput(outURL)
        let (stderr, errTruncated) = try readOutput(errURL)
        return CommandResult(executable: executable, arguments: arguments, exitStatus: status,
                             timedOut: timedOut, stdout: stdout, stderr: stderr,
                             error: launchError, outputTruncated: outTruncated || errTruncated)
    }
}
