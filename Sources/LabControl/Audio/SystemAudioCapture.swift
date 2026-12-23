import Foundation
import RealtimeCore

protocol MacAudioCapture: AnyObject {
    var rate: Double { get }
    var receiver: OpaquePointer { get }
    func start() throws
    func check() throws
    func stop() throws
}

enum MacAudioCaptureError: Error, Equatable {
    case unsupported
    case permission
    case unavailable(String, Int32)
    case formatChanged
    case cleanup(String, Int32)
}

// All methods, including destruction, run on the same control thread.
protocol MacAudioCaptureHAL: AnyObject {
    func open(receiver: OpaquePointer) throws -> Double
    func check(rate: Double) throws
    // True means no callback can still reference the receiver.
    func close() -> (safe: Bool, failure: MacAudioCaptureError?)
}

@available(macOS 14.2, *)
final class SystemAudioCapture: MacAudioCapture {
    let receiver: OpaquePointer
    private let hal: any MacAudioCaptureHAL
    private(set) var rate: Double = 0
    private var started = false
    private var closed = false
    private var safeToDestroy = true
    private var cleanupFailure: MacAudioCaptureError?

    convenience init() throws {
        try self.init(hal: SystemAudioHAL())
    }

    init(hal: any MacAudioCaptureHAL) throws {
        guard let receiver = lab_mac_audio_create() else {
            throw MacAudioCaptureError.unavailable("allocate receiver", 0)
        }
        self.receiver = receiver
        self.hal = hal
    }

    deinit {
        if !closed { try? stop() }
        if safeToDestroy { lab_mac_audio_destroy(receiver) }
    }

    func start() throws {
        guard !started, !closed else { throw MacAudioCaptureError.unavailable("capture state", 0) }
        // From this point HAL may publish the receiver to a callback.
        safeToDestroy = false
        do {
            rate = try hal.open(receiver: receiver)
            started = true
            try hal.check(rate: rate)
        } catch {
            do { try stop() } catch { throw error }
            throw error
        }
    }

    func check() throws {
        guard started, !closed else { throw MacAudioCaptureError.unavailable("capture state", 0) }
        do { try hal.check(rate: rate) } catch {
            do { try stop() } catch { throw error }
            throw error
        }
    }

    func stop() throws {
        if closed {
            if let cleanupFailure { throw cleanupFailure }
            return
        }
        closed = true
        started = false
        lab_mac_audio_stop(receiver)
        let result = hal.close()
        safeToDestroy = result.safe
        cleanupFailure = result.failure
        if let cleanupFailure { throw cleanupFailure }
    }
}
