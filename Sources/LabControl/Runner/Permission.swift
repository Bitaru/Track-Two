import AVFoundation
import Foundation

public struct PermissionSnapshot: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case notDetermined, denied, restricted, authorized, unknown
    }

    public let status: Status
    public let nextAction: String

    enum AuthorizationState {
        case notDetermined, denied, restricted, authorized, unknown
    }

    static func map(_ state: AuthorizationState) -> PermissionSnapshot {
        switch state {
        case .notDetermined:
            return .init(status: .notDetermined, nextAction: "Run authorize to request microphone access.")
        case .denied:
            return .init(status: .denied,
                         nextAction: "Allow Track Two microphone access in System Settings > "
                            + "Privacy & Security > Microphone.")
        case .restricted:
            return .init(status: .restricted, nextAction: "Ask your administrator to allow microphone access.")
        case .authorized:
            return .init(status: .authorized, nextAction: "Microphone access is authorized.")
        case .unknown:
            return .init(status: .unknown, nextAction: "Check microphone access in System Settings and try again.")
        }
    }

    private static func current() -> PermissionSnapshot {
        let state: AuthorizationState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: state = .notDetermined
        case .denied: state = .denied
        case .restricted: state = .restricted
        case .authorized: state = .authorized
        @unknown default: state = .unknown
        }
        return map(state)
    }

    private static func validateIdentity() throws {
        _ = try Controller.validatedExecutable(
            bundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier,
            executable: Bundle.main.executableURL)
    }

    public enum RequestError: Error, Sendable {
        case missingMicrophoneUsageDescription
    }

    public static func status() throws -> PermissionSnapshot {
        try validateIdentity()
        return current()
    }

    public static func request() async throws -> PermissionSnapshot {
        try validateIdentity()
        let snapshot = current()
        guard snapshot.status == .notDetermined else { return snapshot }
        guard let description = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RequestError.missingMicrophoneUsageDescription
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                continuation.resume()
            }
        }
        return current()
    }
}
