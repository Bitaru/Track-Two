import Darwin
import Foundation

/// A process-held, per-user lease shared by workers and bundle installers.
public final class HardwareLease {
    public enum Problem: Error, Equatable {
        case busy
        case systemCall(String, Int32)
        case unsafeLockLocation
    }

    public static var lockPath: String {
        "/tmp/intercom-lab-\(getuid())/hardware.lock"
    }

    private let mutex = NSLock()
    private var descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    public static func acquire() throws -> HardwareLease {
        try acquire(name: "hardware.lock")
    }

    /// Reserves the handoff between a controller and its worker.
    public static func acquireReservation() throws -> HardwareLease {
        try acquire(name: "reservation.lock")
    }

    private static func acquire(name: String) throws -> HardwareLease {
        let directory = "/tmp/intercom-lab-\(getuid())"
        if mkdir(directory, 0o700) != 0 && errno != EEXIST {
            throw Problem.systemCall("mkdir", errno)
        }
        let dir = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw Problem.systemCall("open directory", errno) }
        defer { close(dir) }

        var info = stat()
        guard fstat(dir, &info) == 0 else { throw Problem.systemCall("fstat directory", errno) }
        guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_mode & 0o7777) == 0o700 else {
            throw Problem.unsafeLockLocation
        }

        let fd = openat(dir, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Problem.systemCall("open lock", errno) }
        do {
            guard fstat(fd, &info) == 0 else { throw Problem.systemCall("fstat lock", errno) }
            guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_mode & 0o7777) == 0o600, info.st_nlink == 1 else {
                throw Problem.unsafeLockLocation
            }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EWOULDBLOCK || code == EAGAIN { throw Problem.busy }
                throw Problem.systemCall("flock", code)
            }
            return HardwareLease(descriptor: fd)
        } catch {
            close(fd)
            throw error
        }
    }

    public func release() {
        mutex.lock()
        defer { mutex.unlock() }
        if descriptor >= 0 {
            close(descriptor)
            descriptor = -1
        }
    }

    deinit { release() }
}
