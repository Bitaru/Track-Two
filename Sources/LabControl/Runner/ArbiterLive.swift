import AVFAudio
import ConversationCore
import Foundation
@preconcurrency import IOBluetooth

enum ArbiterLive {
    static func environment(mode: ArbiterMode) -> ArbiterEnvironment {
        makeEnvironment(mode: mode, conversation: mode != .hiddenRecovery, microphoneRequired: mode != .hiddenRecovery)
    }

    static func listening(conversation: Bool) -> ArbiterEnvironment {
        makeEnvironment(mode: .silentOutput, conversation: conversation, microphoneRequired: false)
    }

    static func connected(_ selection: Selection) -> Bool {
        guard BluetoothAccess.authorized else { return false }
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        let addresses = [selection.participantA.inputUID, selection.participantB.inputUID].map {
            String($0.dropLast(":input".count))
        }
        return addresses.allSatisfy { address in
            let matches = devices.filter { $0.isPaired() && AirPodsLink.normalize($0.addressString) == address }
            return matches.count == 1 && matches[0].isConnected()
        }
    }

    private static func makeEnvironment(
        mode: ArbiterMode, conversation: Bool, microphoneRequired: Bool
    ) -> ArbiterEnvironment {
        let arbiter = AVAudioRoutingArbiter.shared
        return ArbiterEnvironment(
            mode: mode,
            now: { ProcessInfo.processInfo.systemUptime },
            pump: { _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: $0)) },
            authorized: {
                BluetoothAccess.authorized
                    && (!microphoneRequired || (try? PermissionSnapshot.status().status) == .authorized)
            },
            connected: { connected($0) },
            sample: { RouteProbe.live.sample($0) }, defaults: { try audioDefaults() },
            begin: { callback in
                arbiter.begin(category: conversation ? .playAndRecord : .playback) { changed, error in
                    callback(changed, error != nil)
                }
            },
            leave: { arbiter.leave() },
            capture: { selection, expected, cancelled, event in
                let endpoints = try selection.resolve(in: inventory())
                let ids = ["aInput", "aOutput", "bInput", "bOutput"].compactMap { endpoints[$0]?.deviceID }
                let expectedIDs = [expected.aInput.id, expected.aOutput.id, expected.bInput.id, expected.bOutput.id]
                    .compactMap { $0 }
                guard ids.count == 4, ids == expectedIDs, Set(ids).count == 4 else {
                    throw RunContractError.invalidIdentity
                }
                let measurement = try StagedCapture.live(endpoints: endpoints, event: event, cancelled: cancelled)
                guard !measurement.synthetic else { throw RunContractError.invalidIdentity }
                return measurement
            },
            makeSink: { try HALSilentSink(deviceID: $0) })
    }
}
