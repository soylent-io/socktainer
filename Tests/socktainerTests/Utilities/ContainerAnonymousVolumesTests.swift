import ContainerResource
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("Anonymous volume lifecycle")
struct ContainerAnonymousVolumesTests {
    @Test("ownership survives serialization without depending on an in-memory cache")
    func persistedOwnership() throws {
        let labels = [ContainerAnonymousVolumes.label: try ContainerAnonymousVolumes.encode(["anonymous-b", "anonymous-a"])]
        let restored = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(labels))
        #expect(ContainerAnonymousVolumes.names(labels: restored) == ["anonymous-a", "anonymous-b"])
        #expect(ContainerAnonymousVolumes.names(labels: [:]).isEmpty)
        #expect(ContainerAnonymousVolumes.names(labels: [ContainerAnonymousVolumes.label: "invalid"]).isEmpty)
    }

    @Test("cleanup only visits owned names and continues after an already-missing volume")
    func cleanup() async {
        let calls = VolumeCalls()
        await ContainerAnonymousVolumes.remove(names: ["a", "b", "a"], logger: Logger(label: "test")) { name in
            await calls.add(name)
            if name == "a" { throw VolumeError.volumeNotFound(name) }
        }
        #expect(await calls.names == ["a", "b"])
    }

    @Test("auto-remove cleans owned volumes using cached or fallback labels", arguments: [true, false])
    func autoRemoveUsesPersistedOwnership(cached: Bool) async throws {
        let id = "volume-cleanup-\(UUID().uuidString)"
        let labels = [ContainerAnonymousVolumes.label: try ContainerAnonymousVolumes.encode(["owned-volume"])]
        if cached {
            await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: labels)
        }
        let calls = VolumeCalls()
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: cached ? [:] : labels,
            dnsServer: nil, broadcaster: nil,
            removeVolumes: { names, _ in
                for name in names { await calls.add(name) }
            })
        #expect(await calls.names == ["owned-volume"])
        #expect(await ContainerInfoCache.shared.get(id: id) == nil)
    }

    @Test("auto-remove retries while the runtime is still releasing mounts")
    func teardownRace() async {
        let calls = VolumeCalls()
        await ContainerAnonymousVolumes.remove(
            names: ["a"], logger: Logger(label: "test"), retries: 2, retryDelayNanoseconds: 0
        ) { name in
            await calls.add(name)
            if await calls.names.count == 1 { throw VolumeError.volumeInUse(name) }
        }
        #expect(await calls.names == ["a", "a"])
    }

    @Test("a volume still shared after retries is retained; other cleanup proceeds")
    func sharedVolume() async {
        let calls = VolumeCalls()
        let left = await ContainerAnonymousVolumes.remove(
            names: ["a", "b"], logger: Logger(label: "test"), retries: 1, retryDelayNanoseconds: 0
        ) { name in
            await calls.add(name)
            if name == "a" { throw VolumeError.volumeInUse(name) }
        }
        #expect(await calls.names == ["a", "a", "b"])
        #expect(left == ["a"])
    }

    @Test("a volume a removed container's VM holds is removed once a guest's exit frees it, after a restart too")
    func heldVolume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vm = HeldVolumes(["held", "shared"])
        // Mounted by a listed container: retained for good, as in moby.
        var user = makeProcessSnapshot(nativeId: "user", executable: "/bin/sh", arguments: [])
        user.configuration.mounts = [.volume(name: "shared", format: "ext4", source: "/shared.img", destination: "/data", options: [])]
        // The owner, still shutting down.
        var owner = makeProcessSnapshot(nativeId: "owner", executable: "/bin/sh", arguments: [])
        owner.configuration.mounts = [.volume(name: "held", format: "ext4", source: "/held.img", destination: "/data", options: [])]
        let ownerId = DockerContainerID.hexId(for: owner)
        let listed = [user, owner]

        let first = HeldVolumeRemovals(remove: { await vm.remove($0) }, containers: { listed })
        await first.configure(storageDirectory: directory, broadcaster: EventBroadcaster())
        await first.add(["held", "shared", "free"], owner: ownerId)
        #expect(try await pollUntil(timeoutSeconds: 10) { await first.pending == ["held": ownerId] })

        let broadcaster = EventBroadcaster()
        let second = HeldVolumeRemovals(remove: { await vm.remove($0) }, containers: { listed })
        await second.configure(storageDirectory: directory, broadcaster: broadcaster)
        #expect(await second.pending == ["held": ownerId])
        await vm.release()
        await broadcaster.broadcast(.simpleEvent(id: "guest", type: "container", status: "die"))
        #expect(try await pollUntil(timeoutSeconds: 10) { await second.pending.isEmpty })
        #expect(await vm.removed == ["free", "held"])
    }
}

/// Volumes a VM holds until `release`.
private actor HeldVolumes {
    private var held: Set<String>
    private(set) var removed: Set<String> = []
    init(_ held: Set<String>) { self.held = held }
    func release() { held = [] }
    func remove(_ names: [String]) -> [String] {
        removed.formUnion(Set(names).subtracting(held))
        return names.filter(held.contains)
    }
}

private actor VolumeCalls {
    var names: [String] = []
    func add(_ name: String) { names.append(name) }
}
