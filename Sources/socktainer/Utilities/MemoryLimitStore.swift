import ContainerResource
import Foundation

/// Memory limits set by `docker update --memory`. Apple Container keeps them only until the
/// container stops and does not report them, so each is held for the run it was set in.
actor MemoryLimitStore {
    static let shared = MemoryLimitStore()

    private struct Entry {
        let startedDate: Date?
        let bytes: UInt64
    }

    /// Keyed by the instance-unique Docker hex id.
    private var entries: [String: Entry] = [:]
    /// The last `serialized` operation per hex id.
    private var tails: [String: Task<Void, Never>] = [:]

    /// Runs `operation` after the earlier ones for `hexId`, so concurrent updates store their
    /// limits in the order the runtime applied them.
    func serialized(hexId: String, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tails[hexId]
        let task = Task {
            await previous?.value
            try await operation()
        }
        let tail = Task { _ = try? await task.value }
        tails[hexId] = tail
        defer {
            if tails[hexId] == tail { tails.removeValue(forKey: hexId) }
        }
        try await task.value
    }

    func set(_ bytes: UInt64, hexId: String, startedDate: Date?) {
        entries[hexId] = Entry(startedDate: startedDate, bytes: bytes)
    }

    /// The limit set in `container`'s current run; nil once that run ended. Forgotten when a later
    /// run is seen, not on a stale snapshot that may predate the entry.
    func limit(hexId: String, for container: ContainerSnapshot) -> UInt64? {
        guard let entry = entries[hexId] else { return nil }
        guard container.status.isActive, entry.startedDate == container.startedDate else {
            if let started = container.startedDate, entry.startedDate.map({ started > $0 }) ?? true {
                entries.removeValue(forKey: hexId)
            }
            return nil
        }
        return entry.bytes
    }

    func remove(id: String) {
        entries.removeValue(forKey: id)
    }
}
