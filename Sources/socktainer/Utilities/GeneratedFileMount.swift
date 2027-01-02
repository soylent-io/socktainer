import ContainerResource
import Foundation

/// The files socktainer mounts into a container: its `/etc/hosts` (`ExtraHostsFile`) and those copied
/// in before its first start (`PreStartInjectionStore`).
///
/// Apple shares the directory of such a file with the VM, writable, and a privileged container can
/// reach it there. Were the file a symlink at the next start, Apple would share the directory it leads
/// to instead: any one on the host.
enum GeneratedFileMount {
    struct ReplacedError: Error, LocalizedError, CustomStringConvertible {
        let guestPath: String
        var description: String { "the file mounted at \(guestPath) was replaced from within a container" }
        var errorDescription: String? { description }
    }

    /// Call before `bootstrap`. Throws if one of the files is a symlink or reached through one. One that
    /// is missing is left for Apple to report. A directory leads nowhere else, and may be the user's own
    /// mount of a path that looks like ours.
    static func refuseReplaced(_ mounts: [Filesystem]) throws {
        for mount in mounts {
            guard let (names, root) = generated(mount.source) else { continue }
            for end in names.indices[(root + 1)...] {
                var status = stat()
                // Under the lock, as lstat fails with ERANGE while an export changes the file's ACL.
                let (found, code) = StagedCopyArchive.snapshotLock.withLock {
                    (lstat(names[...end].joined(separator: "/"), &status) == 0, errno)
                }
                guard found else {
                    if code == ENOENT { break }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                let type = status.st_mode & S_IFMT
                guard type == S_IFDIR || (type == S_IFREG && end == names.endIndex - 1) else { throw ReplacedError(guestPath: mount.destination) }
            }
        }
    }

    /// `path` in a form that can't be followed through a symlink below socktainer's directory, not even
    /// one a container makes meanwhile. Other paths, and all where macOS lacks `/.nofollow`, as they are.
    static func withoutSymlinks(_ path: String) -> String {
        guard supportsNoFollow, let (names, root) = generated(path),
            let directory = realpath(names[...root].joined(separator: "/"), nil)
        else { return path }
        defer { free(directory) }
        return "/.nofollow" + String(cString: directory) + "/" + names[(root + 1)...].joined(separator: "/")
    }

    static let supportsNoFollow: Bool = {
        var status = stat()
        return lstat("/.nofollow/usr", &status) == 0
    }()

    /// The names in `path`, and the index of socktainer's directory, if it is one of the files.
    private static func generated(_ path: String) -> (names: [String], root: Int)? {
        // By bytes, as the file system sees it: a combining mark after a `/` makes it another `Character`.
        let names = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(Substring($0)) }
        return names.indices.first { isGenerated(names[$0...]) }.map { (names, $0) }
    }

    /// Whether `names` are `socktainer-hosts/<id>/hosts` or `socktainer-prestart/<id>/files/...`, in
    /// whatever state directory: it may have been another one when the container was created.
    private static func isGenerated(_ names: ArraySlice<String>) -> Bool {
        switch names.first {
        case "socktainer-hosts": names.count == 3 && names.last == "hosts"
        case "socktainer-prestart": names.count > 3 && names[names.startIndex + 2] == "files"
        default: false
        }
    }
}
