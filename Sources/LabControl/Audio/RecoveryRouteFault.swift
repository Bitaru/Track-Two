import CoreAudio

enum RecoveryRouteFault: Error, Equatable {
    enum DefaultState: String {
        case changed, missing
    }

    case alertIneligible, alertIdentity, alertUnverified
    case alertRead(selector: UInt32, status: Int32)
    case defaults(microphone: DefaultState?, playback: DefaultState?, alerts: DefaultState?)

    static func mismatch(_ current: AudioDefaults, expected: AudioDefaults) -> Self {
        func state(_ value: UInt32, _ original: UInt32) -> DefaultState? {
            if value == kAudioObjectUnknown { return .missing }
            return value == original ? nil : .changed
        }
        return .defaults(
            microphone: state(current.input, expected.input),
            playback: state(current.output, expected.output),
            alerts: state(current.systemOutput, expected.systemOutput))
    }

    var detail: String {
        switch self {
        case .alertIneligible: return "alerts=ineligible"
        case .alertIdentity: return "alerts=identity"
        case .alertUnverified: return "alerts=unverified"
        case .alertRead(let selector, let status):
            return "alerts=read selector=\(selector) status=\(status)"
        case .defaults(let microphone, let playback, let alerts):
            return [("microphone", microphone), ("playback", playback), ("alerts", alerts)]
                .compactMap { role, state in state.map { "\(role)=\($0.rawValue)" } }
                .joined(separator: " ")
        }
    }

    static func readDetail(_ failure: RecoveryReadFailure) -> String? {
        guard failure.deviceID == nil || failure.deviceID == UInt32(kAudioObjectSystemObject) else { return nil }
        let role: String
        switch failure.selector {
        case kAudioHardwarePropertyDefaultInputDevice: role = "microphone"
        case kAudioHardwarePropertyDefaultOutputDevice: role = "playback"
        case kAudioHardwarePropertyDefaultSystemOutputDevice: role = "alerts"
        default: return nil
        }
        return "\(role)=read selector=\(failure.selector) status=\(failure.status)"
    }

    static func accepts(_ detail: String) -> Bool {
        if [Self.alertIneligible.detail, Self.alertIdentity.detail, Self.alertUnverified.detail].contains(detail) {
            return true
        }
        let states: [DefaultState?] = [nil, .changed, .missing]
        for microphone in states {
            for playback in states {
                for alerts in states {
                    let candidate = Self.defaults(microphone: microphone, playback: playback, alerts: alerts).detail
                    if !candidate.isEmpty && candidate == detail { return true }
                }
            }
        }
        let parts = detail.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasSuffix("=read"),
            parts[1].hasPrefix("selector="), parts[2].hasPrefix("status=") else { return false }
        let selectorText = parts[1].dropFirst("selector=".count)
        let statusText = parts[2].dropFirst("status=".count)
        guard let selector = UInt32(selectorText), String(selector) == selectorText,
            let status = Int32(statusText), String(status) == statusText else { return false }
        if parts[0] == "alerts=read" { return true }
        return readDetail(RecoveryReadFailure(status: status, selector: selector)) == detail
    }
}
