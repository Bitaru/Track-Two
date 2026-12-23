// Identity, rather than a UID, binds a capture generation to its original objects.
struct VoiceInputBinding<Device: AnyObject, Port: AnyObject, Connection: AnyObject> {
    let device: Device
    let port: Port
    let connection: Connection

    func matches(
        device currentDevice: Device, connected: Bool, inputPorts: [Port],
        connection currentConnection: Connection, connectionPorts: [Port]
    ) -> Bool {
        connected && device === currentDevice && connection === currentConnection
            && inputPorts.count == 1 && inputPorts[0] === port
            && connectionPorts.count == 1 && connectionPorts[0] === port
    }
}
