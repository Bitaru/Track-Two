import AppKit
import ConversationCore
import Foundation

public enum ListeningSelection {
    public static var maximumDuration: Double { ListeningDuration.thirtyMinutes.rawValue }

    // Presentation only. The signed request still limits the worker's duration and endpoints.
    static let diagnosticsKey = "INTERCOM_LISTEN_DIAGNOSTICS"

    enum Feedback {
        static let reconnect = "Reconnect the selected headsets in Bluetooth and try again."
        static let ownership = "Your Mac could not switch audio to both pairs of headphones. "
            + "Pause playback on other devices. In Control Center > Sound, select one pair and try again."
        static let bluetoothPermission = "Track Two needs Bluetooth access to bring your headphones back to this Mac."
        static let microphonePermission = "Microphone access is not authorized for conversation."
        static let conversationUnavailable = "Conversation requires two pairs of AirPods."
        static let audioPermission = "Allow Track Two to record system audio in System Settings > Privacy & Security."
        static let busy = "A selected headset is busy. Pause other playback before starting again."
        static let routeUnavailable = "Track Two cannot safely route audio to both pairs. "
            + "Try again with playback paused. Resume when sharing starts."
        static let unsafe = "The headset route or audio cleanup was unsafe. "
            + "Stop playback, reconnect the headsets in Bluetooth, and restart."
        static let cleanup = "Mac audio cleanup failed. Stop playback and restart the app."
        static let formatChanged = "The Mac audio format changed. Stop playback and restart."
        static let unavailable = "Mac audio capture was unavailable. Stop playback and restart the app."
        static let stalled = "Audio stopped advancing. Pause playback and reconnect both headsets."
        static let timeout = "Audio playback timed out. Pause playback and start a new session."
        static let silent = "No Mac audio signal was detected. Start playback when Listening begins."
        static let releaseWarning = "Track Two could not confirm that it released the selected headsets."
        static let releaseRecovery = "Track Two could not confirm headset release. "
            + "Pause playback, check Mac output, and explicitly reopen the app."
        static let startTimeout = "Start was not selected within 90 seconds."
        static let startTimeoutRecovery = "Sharing didn’t start. Reopen the controls when you’re ready."
        static let invalidInput = "Mac audio input is invalid. Check the selected audio and start a new session."
        static let invalidClock = "Mac audio timing is invalid. Restart the app and start a new session."
        static let approved = [
            reconnect, ownership, bluetoothPermission, microphonePermission, conversationUnavailable, audioPermission,
            busy, routeUnavailable, unsafe,
            cleanup, formatChanged, unavailable, stalled, timeout, silent, invalidInput, invalidClock,
            Controller.listenReleaseFailure
        ]

        static func message(for limitations: [String]) -> String {
            if limitations.contains(where: { $0.hasSuffix(releaseWarning) }) { return releaseRecovery }
            if limitations.contains(startTimeout) { return startTimeoutRecovery }
            return limitations.first { approved.contains($0) }
                ?? "Listening did not complete. Check the selected audio and routes, then try again."
        }
    }

    struct Headset: Equatable {
        let name: String
        let input: Endpoint
        let output: Endpoint
    }

    static func eligible(_ devices: [Endpoint]) -> [Headset] {
        let inputs = devices.filter { $0.isBluetooth && $0.inputChannels == 1 && $0.uid.hasSuffix(":input") }
        let candidates = inputs.compactMap { input -> Headset? in
            let address = String(input.uid.dropLast(":input".count))
            guard AirPodsLink.validAddress(address), !input.name.isEmpty,
                  !input.name.replacingOccurrences(of: ":", with: "-").localizedCaseInsensitiveContains(address),
                  devices.filter({ $0.uid == input.uid }).count == 1,
                  devices.filter({ $0.deviceID == input.deviceID }).count == 1 else { return nil }
            let outputs = devices.filter { $0.uid == address + ":output" }
            guard outputs.count == 1, let output = outputs.first, output.isBluetooth,
                  output.outputChannels > 0, input.deviceID != output.deviceID,
                  devices.filter({ $0.deviceID == output.deviceID }).count == 1,
                  input.deviceID > 1, output.deviceID > 1 else { return nil }
            return Headset(name: input.name, input: input, output: output)
        }
        return candidates.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.input.uid < $1.input.uid : comparison == .orderedAscending
        }
    }

    static func selection(_ first: Headset, _ second: Headset, devices: [Endpoint]) throws -> Data {
        let selection = Selection(schemaVersion: 1,
                                  participantA: .init(inputUID: first.input.uid, outputUID: first.output.uid),
                                  participantB: .init(inputUID: second.input.uid, outputUID: second.output.uid))
        try AACPDiagnostic.validate(selection)
        _ = try SilentRoutes.validateSelection(selection.resolve(in: devices))
        return try encode(selection)
    }

    static func encode(_ selection: Selection) throws -> Data {
        // Keep the existing canonical bytes so existing pair-scoped gains still restore.
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "a": ["inputUID": selection.participantA.inputUID, "outputUID": selection.participantA.outputUID],
            "b": ["inputUID": selection.participantB.inputUID, "outputUID": selection.participantB.outputUID]
        ], options: .sortedKeys)
    }

    static func savedIndices(_ data: Data?, headsets: [Headset], devices: [Endpoint]) -> (Int, Int)? {
        guard let data, let selection = try? JSONDecoder().decode(Selection.self, from: data),
              (try? AACPDiagnostic.validate(selection)) != nil,
              let resolved = try? selection.resolve(in: devices),
              (try? SilentRoutes.validateSelection(resolved)) != nil,
              let first = headsets.firstIndex(where: {
                  $0.input.uid == selection.participantA.inputUID && $0.output.uid == selection.participantA.outputUID
              }),
              let second = headsets.firstIndex(where: {
                  $0.input.uid == selection.participantB.inputUID && $0.output.uid == selection.participantB.outputUID
              }) else { return nil }
        return (first, second)
    }

    @MainActor public static func launch() -> Int32 {
        TrackTwoApp.run()
    }
}
