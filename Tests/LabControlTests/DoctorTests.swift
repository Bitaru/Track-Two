import Foundation
import Testing
@testable import LabControl

private func doctorResult(_ executable: String, _ arguments: [String], status: Int32? = 0,
                          timedOut: Bool = false, stdout: String = "value",
                          stderr: String = "", error: String? = nil,
                          truncated: Bool = false) -> DoctorSnapshot.CommandResult {
    .init(executable: executable, arguments: arguments, exitStatus: status, timedOut: timedOut,
          stdout: stdout, stderr: stderr, error: error, outputTruncated: truncated)
}

@Test func doctorPreservesFailedTimedOutAndMissingObservations() throws {
    let snapshot = try DoctorSnapshot.collect(bundleURL: nil) { executable, arguments in
        if arguments == ["-buildVersion"] {
            return doctorResult(executable, arguments, status: 1, stdout: "", stderr: "failed")
        }
        if arguments == ["swift", "--version"] {
            return doctorResult(executable, arguments, status: nil, timedOut: true, stdout: "partial")
        }
        if arguments == ["-n", "hw.model"] {
            return doctorResult(executable, arguments, stdout: " \n")
        }
        return doctorResult(executable, arguments)
    }
    #expect(snapshot.osBuild.value == nil)
    #expect(snapshot.osBuild.unavailable?.contains("exit 1") == true)
    #expect(snapshot.swiftToolchain.value == nil)
    #expect(snapshot.swiftToolchain.unavailable == "Command timed out")
    #expect(snapshot.model.value == nil)
    #expect(snapshot.model.unavailable != nil)
    #expect(snapshot.bundleExists.value == nil)
    #expect(snapshot.commands.contains { $0.timedOut })
    let decoded = try JSONDecoder().decode(DoctorSnapshot.self, from: JSONEncoder().encode(snapshot))
    #expect(decoded.osBuild.unavailable == snapshot.osBuild.unavailable)
    #expect(decoded.deploymentTarget == "13.0")
}

@Test func doctorDoesNotTreatFailedSignatureOrUnknownEntitlementsAsSuccess() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let snapshot = try DoctorSnapshot.collect(bundleURL: directory) { executable, arguments in
        if arguments.first == "--verify" {
            return doctorResult(executable, arguments, status: 1, stderr: "not signed")
        }
        if arguments.contains("--entitlements") {
            return doctorResult(executable, arguments, stdout: "not a plist")
        }
        if arguments.first == "-dr" {
            return doctorResult(executable, arguments, status: nil, error: "cannot launch")
        }
        return doctorResult(executable, arguments)
    }
    #expect(snapshot.bundleExists.value == "true")
    #expect(snapshot.bundleExecutable.value == nil)
    #expect(snapshot.signature.value == "invalid")
    #expect(snapshot.audioInputEntitlement.value == nil)
    #expect(snapshot.audioInputEntitlement.unavailable != nil)
    #expect(snapshot.designatedRequirement.value == nil)
    #expect(snapshot.designatedRequirement.unavailable == "cannot launch")
}

@Test func doctorOmitsLoginSessionContentsEvenOnFailure() throws {
    for status in [Int32(0), 1] {
        let snapshot = try DoctorSnapshot.collect(bundleURL: nil) { executable, arguments in
            if executable == "/bin/launchctl" {
                return doctorResult(executable, arguments, status: status,
                                    stdout: "private-service-environment", stderr: "private-service-error")
            }
            return doctorResult(executable, arguments)
        }
        #expect((snapshot.graphicalSession.value == "available") == (status == 0))
        let report = try #require(String(data: JSONEncoder().encode(snapshot), encoding: .utf8))
        #expect(!report.contains("private-service-"))
    }
}

@Test func doctorRejectsTruncatedCommandOutput() throws {
    let snapshot = try DoctorSnapshot.collect(bundleURL: nil) { executable, arguments in
        doctorResult(executable, arguments, truncated: arguments == ["-m"])
    }
    #expect(snapshot.architecture.value == nil)
    #expect(snapshot.architecture.unavailable == "Command output exceeded the limit")
}
