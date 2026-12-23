import Foundation
@preconcurrency import IOBluetooth

enum ConnectBCompletion: Equatable {
    case waiting, success
    case failure(Int32)
    case invalid
}

final class ConnectBCallbackState {
    private let lock = NSLock()
    private var submitted: Int32?
    private var completion: ConnectBCompletion = .waiting
    private var callbackCount = 0

    func submit(_ status: Int32) {
        lock.withLock { submitted = status }
    }

    func complete(matches: Bool, status: Int32) {
        lock.withLock {
            callbackCount += 1
            guard callbackCount == 1, matches else {
                completion = .invalid
                return
            }
            completion = status == 0 ? .success : .failure(status)
        }
    }

    var state: ConnectBCompletion {
        lock.withLock {
            guard let submitted else { return .waiting }
            guard submitted == 0 else { return .failure(submitted) }
            return completion
        }
    }
}

final class ConnectBLink: NSObject {
    private static let lifetimeLock = NSLock()
    private nonisolated(unsafe) static var target: ConnectBLink?
    private let callbackState = ConnectBCallbackState()
    private var device: IOBluetoothDevice?

    func prepare(address: String) -> Bool {
        guard BluetoothAccess.authorized else { return false }
        let matches = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter {
            $0.isPaired() && AirPodsLink.normalize($0.addressString) == address
        }
        guard matches.count == 1, let selected = matches.first, !selected.isConnected() else { return false }
        device = selected
        return true
    }

    func ready(address: String) -> Bool {
        guard BluetoothAccess.authorized, let device, device.isPaired(), !device.isConnected(),
            AirPodsLink.normalize(device.addressString) == address
        else { return false }
        let matches = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter {
            $0.isPaired() && AirPodsLink.normalize($0.addressString) == address
        }
        return matches.count == 1 && matches.first === device
    }

    func start() -> Int32 {
        guard let device else { return -1 }
        let retained = Self.lifetimeLock.withLock {
            guard Self.target == nil else { return false }
            Self.target = self
            return true
        }
        guard retained else { return -1 }
        let status = device.openConnection(self)
        callbackState.submit(status)
        return status
    }

    @objc(connectionComplete:status:)
    func connectionComplete(_ callbackDevice: IOBluetoothDevice!, status: IOReturn) {
        callbackState.complete(matches: callbackDevice != nil && callbackDevice === device, status: status)
    }

    var state: ConnectBCompletion { callbackState.state }
    var connected: Bool { device?.isConnected() == true }
}
