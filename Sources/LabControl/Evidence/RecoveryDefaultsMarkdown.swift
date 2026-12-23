import ConversationCore
import Foundation

extension ReportRenderer {
    static func recoveryDefaultsMarkdown(_ value: RecoveryMeasurement) -> [String] {
        var lines: [String] = []
        if let roles = value.defaultsBeforeSleep {
            lines.append(recoveryRoleLine(roles, label: "Defaults before sleep"))
        }
        if let roles = value.defaultsAfterWake {
            lines.append(recoveryRoleLine(roles, label: "Defaults after wake"))
        }
        if let policy = value.wakePolicy { lines.append(recoveryPolicyLine(policy, before: value.defaultsBeforeSleep)) }
        return lines
    }

    private static func recoveryRoleLine(_ roles: RecoveryDefaultRoles, label: String) -> String {
        "\(label): microphone \(roles.microphone.rawValue); playback \(roles.playback.rawValue); "
            + "alerts \(roles.alerts.rawValue)."
    }

    private static func recoveryPolicyLine(
        _ policy: RecoveryWakePolicy, before: RecoveryDefaultRoles?
    ) -> String {
        switch policy {
        case .original:
            "Wake defaults policy: original defaults accepted."
        case .allToB:
            "Wake defaults policy: microphone, playback, and alerts switched from A to B."
        case .splitAlerts:
            "Wake defaults policy: microphone and playback switched pairs; alerts moved to built-in output."
        case .alertFallback:
            before?.microphone == .pairB
                ? "Wake defaults policy: microphone and playback remained on B; alerts moved from A to built-in output."
                : "Wake defaults policy: microphone and playback remained on A; alerts moved from B to built-in output."
        }
    }
}
