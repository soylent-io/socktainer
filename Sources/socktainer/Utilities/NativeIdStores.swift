import ContainerAPIClient
import ContainerResource
import Foundation
import Synchronization

/// State socktainer keeps by a container's native id, which a rename changes.
protocol NativeIdKeyed: AnyObject, Sendable {
    /// Moves what is kept for `oldId` to `newId`. `running`: the renamed container runs, or is paused.
    func renameNativeId(from oldId: String, to newId: String, running: Bool) async
}

/// Every store keyed by native id, re-keyed in one place when a container is renamed
/// (`ClientContainerService.renaming`). A new store keyed by native id goes in `all`, or
/// `register`s itself if the app owns it.
///
/// Not here: `PreStartInjectionStore` moves first and on its own, as its move can fail and
/// is undone with the rename; `PendingAttachStart`, as a container with an attach parked is not
/// renamed; stores keyed by Docker id (`RestartPolicyOverrideStore`,
/// `MemoryLimitStore`, `AutoRemoveGuestProbe`, `GuestFlushBreaker`), which a rename keeps; `RebuildingContainers`,
/// only set under the pre-start slot that a rename holds.
///
/// Tasks that outlive a rename (`docker wait`, exit observers) resolve the container's native id by
/// its Docker id (`nativeId(_:hexId:)`). Once the run has ended, its observers keep renames out
/// until they are done (`RenameExclusion.holding`), as starts and stops do.
enum NativeIdStores {
    private static let registered = Mutex<[WeakStore]>([])
    /// Native ids by Docker id, of containers renamed.
    private static let renamed = Mutex<[String: String]>([:])

    private struct WeakStore {
        weak var store: (any NativeIdKeyed)?
    }

    static var all: [any NativeIdKeyed] {
        [
            ConnectedNetworkAliases.shared, ContainerExitCodeStore.shared, ContainerInfoCache.shared,
            ContainerRestartState.shared, DieEventOwnership.shared, ProcessRegistry.shared,
        ] + registered.withLock { $0.compactMap(\.store) }
    }

    /// A store the app owns, such as its `HealthCheckManager`.
    static func register(_ store: any NativeIdKeyed) {
        registered.withLock { stores in
            stores.removeAll { $0.store == nil }
            stores.append(WeakStore(store: store))
        }
    }

    static func rename(from oldId: String, to newId: String, hexId: String?, running: Bool) async {
        if let hexId { renamed.withLock { $0[hexId] = newId } }
        for store in all {
            await store.renameNativeId(from: oldId, to: newId, running: running)
        }
    }

    /// A run begins under `nativeId`, which a rename outside socktainer (`container rename`) may
    /// have given the container: what is kept of the run is found by that name.
    static func runBegins(_ nativeId: String, hexId: String) {
        renamed.withLock { if $0[hexId] != nil { $0[hexId] = nativeId } }
    }

    /// Runs `body` with the native id of the container with Docker id `hexId`, known by `nativeId`
    /// before; again if it failed and the container was renamed meanwhile.
    static func following<T: Sendable>(
        _ nativeId: String, hexId: String,
        lookup: @Sendable (String) async throws -> ContainerSnapshot? = { try await ContainerClient().get(id: $0) },
        _ body: @Sendable (String) async throws -> T
    ) async throws -> T {
        let id = Self.nativeId(nativeId, hexId: hexId)
        do {
            return try await body(id)
        } catch {
            // A rename under way shows once it is done.
            let now = await RenameExclusion.shared.holding(hexId, nativeId: nativeId)
            RenameExclusion.shared.release(hexId)
            if now != id { return try await body(now) }
            // Maybe renamed before `nativeId` was read, outside socktainer; else another container
            // may have that name by now.
            guard nativeId != id, let named = try? await lookup(nativeId), DockerContainerID.hexId(for: named) == hexId else { throw error }
            return try await body(nativeId)
        }
    }

    /// The native id of the container with Docker id `hexId`, known by `nativeId` before.
    static func nativeId(_ nativeId: String, hexId: String?) -> String {
        hexId.flatMap { hexId in renamed.withLock { $0[hexId] } } ?? nativeId
    }
}

/// Keeps a rename and what holds a container's native id apart, by Docker id: a start or restart,
/// from its lookup until its exit observer is armed, an exit observer once the run has ended, and a
/// stop, kill, delete, recovery and an attach for as long as they need. A rename waits a while for
/// them, and is refused if they take longer; they wait for one under way, which is short.
final class RenameExclusion: Sendable {
    static let shared = RenameExclusion()

    private struct State {
        var holds: [String: Int] = [:]
        /// Those waiting for each rename under way.
        var renames: [String: [CheckedContinuation<Void, Never>]] = [:]
    }
    private let state = Mutex(State())

    /// `release` on every way out.
    func hold(_ hexId: String) async {
        await withCheckedContinuation { continuation in
            let held = state.withLock { state in
                guard state.renames[hexId] == nil else {
                    state.renames[hexId]?.append(continuation)
                    return false
                }
                state.holds[hexId, default: 0] += 1
                return true
            }
            if held { continuation.resume() }
        }
    }

    /// `hold`, e.g. for an observer whose run has ended: returns the native id, which a rename may
    /// have changed since `nativeId` was read, and no longer does until `release`.
    func holding(_ hexId: String, nativeId: String) async -> String {
        await hold(hexId)
        return NativeIdStores.nativeId(nativeId, hexId: hexId)
    }

    /// Runs `body` with the native id the container has now, which no rename changes meanwhile.
    func holding<T>(_ hexId: String, nativeId: String, _ body: (String) async throws -> T) async rethrows -> T {
        let nativeId = await holding(hexId, nativeId: nativeId)
        defer { release(hexId) }
        return try await body(nativeId)
    }

    /// Ends `holding` for an observer that `ContainerRestartState.beginWatchingExit` counts.
    func releaseExited(_ hexId: String) {
        release(hexId)
        Task { await ContainerRestartState.shared.endWatchingExit(hexId: hexId) }
    }

    func release(_ hexId: String) {
        state.withLock { state in
            let left = (state.holds[hexId] ?? 0) - 1
            state.holds[hexId] = left > 0 ? left : nil
        }
    }

    /// Runs `rename`, or returns nil at once when the container is held or being renamed.
    func renaming<T>(_ hexId: String, _ rename: () async throws -> T) async rethrows -> T? {
        let began = state.withLock { state in
            guard state.holds[hexId] == nil, state.renames[hexId] == nil else { return false }
            state.renames[hexId] = []
            return true
        }
        guard began else { return nil }
        defer {
            let waiting = state.withLock { state in
                let waiting = state.renames.removeValue(forKey: hexId) ?? []
                if !waiting.isEmpty { state.holds[hexId] = waiting.count }
                return waiting
            }
            for continuation in waiting { continuation.resume() }
        }
        return try await rename()
    }
}

extension ClientContainerProtocol {
    /// The container `id` names, held against a rename until `RenameExclusion.release(key)`.
    func getContainerHeld(id: String) async throws -> (container: ContainerSnapshot, key: String)? {
        guard let seen = try await getContainer(id: id) else { return nil }
        let hexId = DockerContainerID.hexId(for: seen)
        await RenameExclusion.shared.hold(hexId)
        do {
            // It may have been renamed since.
            if let container = try await getContainer(hexId: hexId, nativeId: seen.id) { return (container, hexId) }
        } catch {
            RenameExclusion.shared.release(hexId)
            throw error
        }
        RenameExclusion.shared.release(hexId)
        return nil
    }

    /// Runs `body` with the name `container` has now, which no rename changes meanwhile.
    func holding<T>(_ container: ContainerSnapshot, _ body: (String) async throws -> T) async throws -> T {
        let hexId = DockerContainerID.hexId(for: container)
        return try await RenameExclusion.shared.holding(hexId, nativeId: container.id) { recorded in
            guard recorded != container.id else { return try await body(recorded) }
            // Renamed since `container` was seen, or before, and then again outside socktainer.
            // Another container may have the recorded name by now.
            guard let now = try await getContainer(hexId: hexId, nativeId: recorded) else {
                throw ClientContainerError.notFound(id: container.id)
            }
            return try await body(now.id)
        }
    }

    /// The container with Docker id `hexId`, by the native id it had when seen as `nativeId`
    /// first: a lookup by Docker id lists every container. Falls back to that lookup for one
    /// gone from the name, or for no `nativeId`.
    func getContainer(hexId: String, nativeId: String?) async throws -> ContainerSnapshot? {
        if let nativeId {
            do {
                let named = try await getContainer(id: NativeIdStores.nativeId(nativeId, hexId: hexId))
                if let named, DockerContainerID.hexId(for: named) == hexId { return named }
            } catch ClientContainerError.ambiguousId {}  // the name is gone, and reads as a Docker id prefix
        }
        return try await getContainer(id: hexId)
    }
}
