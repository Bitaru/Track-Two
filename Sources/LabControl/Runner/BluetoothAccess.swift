@preconcurrency import CoreBluetooth
import Foundation

enum BluetoothAccess {
    static var authorized: Bool { CBManager.authorization == .allowedAlways }

    static func authorize(deadline: TimeInterval, cancelled: () -> Bool,
                          pulse: () throws -> Void) throws -> (RunOutcome, String) {
        if cancelled() { return (.cancelled, "Bluetooth authorization was cancelled.") }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            return (.timedOut, "Bluetooth authorization timed out.")
        }
        if CBManager.authorization == .notDetermined {
            let observer = AuthorizationObserver()
            let manager = CBCentralManager(delegate: observer, queue: nil,
                                           options: [CBCentralManagerOptionShowPowerAlertKey: false])
            let interrupted = try withExtendedLifetime((manager, observer)) {
                try waitForAuthorization(deadline: deadline, cancelled: cancelled, pulse: pulse)
            }
            if let interrupted { return interrupted }
        }
        switch CBManager.authorization {
        case .allowedAlways: return (.passed, "Bluetooth access is authorized.")
        case .denied: return (.failed, "Bluetooth access is denied in Privacy & Security settings.")
        case .restricted: return (.failed, "Bluetooth access is restricted.")
        case .notDetermined: return (.pending, "Bluetooth authorization is not determined.")
        @unknown default: return (.failed, "Bluetooth authorization is unknown.")
        }
    }

    private static func waitForAuthorization(deadline: TimeInterval, cancelled: () -> Bool,
                                             pulse: () throws -> Void) throws -> (RunOutcome, String)? {
        while CBManager.authorization == .notDetermined {
            if cancelled() { return (.cancelled, "Bluetooth authorization was cancelled.") }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return (.timedOut, "Bluetooth authorization timed out.") }
            try pulse()
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: min(remaining, 0.1)))
        }
        return nil
    }
}

private final class AuthorizationObserver: NSObject, CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {}
}
