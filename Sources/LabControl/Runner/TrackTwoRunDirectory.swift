import Darwin
import Foundation

/// The standalone app owns only its own temporary sessions, never lab evidence.
struct TrackTwoRunDirectory: Sendable, Equatable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private static let prefix = "intercom-"

    static func newURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString)
    }

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
    }

    static func validateWorkerInput(_ directory: URL) throws {
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        let name = directory.lastPathComponent
        guard parent.path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              Self(directory) != nil else { throw RunContractError.invalidPath }
        for name in ["request.json", "manifest.json", "snapshots.json", "events.jsonl"] {
            var info = stat()
            let file = directory.appendingPathComponent(name)
            guard lstat(file.path, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600 else {
                throw RunContractError.invalidPath
            }
        }
    }

    func removeIfUnchanged() {
        guard Self(url) == self else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
