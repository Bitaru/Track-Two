import Foundation

enum BluetoothConsent {
    static let confirmations = [
        "connect-b": "--confirm-connect-b",
        "arbitrate-audio": "--confirm-arbitration",
        "arbitrate-output": "--confirm-arbitration-output",
        "arbitrate-hidden": "--confirm-arbitration-hidden",
        "direct-hidden": "--confirm-direct-hidden"
    ]

    static func warn(for command: String) {
        let warning: String
        switch command {
        case "arbitrate-hidden", "direct-hidden":
            warning = "Warning: silence may play and macOS may switch defaults; no microphone access.\n"
        case "arbitrate-output":
            warning = "Warning: silent playback will be requested; macOS may switch default audio devices, "
                + "and microphone capture may begin.\n"
        case "arbitrate-audio":
            warning = "Warning: macOS may switch default audio devices, and microphone capture may begin.\n"
        case "aacp-channel", "connect-b":
            warning = "Warning: macOS may change default audio devices on connection.\n"
        case "aacp-connected":
            warning = "Warning: both selected headsets must be connected and idle.\n"
        default:
            return
        }
        FileHandle.standardError.write(Data(warning.utf8))
    }
}
