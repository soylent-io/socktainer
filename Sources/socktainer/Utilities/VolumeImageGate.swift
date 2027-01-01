import ContainerResource
import Logging

/// Keeps a volume's image file from being rebuilt while a VM may have it attached: the VM
/// would go on writing to the old file, or over the new contents.
///
/// A container is reported as stopped until its init process has started, though its VM has the
/// volumes attached before that. So a start and a rebuild of the same image wait for each other.
/// A container that others joined with `--network container:` keeps its volumes attached after it
/// stopped or was deleted, as long as one of those runs in its VM.
/// A start by another process, such as `container start`, is not waited for, only noticed if the
/// container already runs when the rebuild begins.
actor VolumeImageGate {
    static let shared = VolumeImageGate()

    private var starting: [String: Int] = [:]
    /// Docker ids of the containers being started.
    private var startingIds: Set<String> = []
    /// Docker ids of containers whose VM is up without their process, though they are reported as stopped.
    private var booted: Set<String> = []
    private var rebuilding: Set<String> = []
    private var waiters: [(images: Set<String>, continuation: CheckedContinuation<Void, Never>)] = []

    /// How many starts and rebuilds wait for `image`.
    func waiting(for image: String) -> Int { waiters.count { $0.images.contains(image) } }

    /// Runs `body`, a start of `container`, while none of its volumes is being rebuilt.
    func whileStarting<T: Sendable>(_ container: ContainerSnapshot, _ body: @Sendable () async throws -> T) async rethrows -> T {
        let images = Self.volumeImages(of: container)
        while !rebuilding.isDisjoint(with: images) { await nextChange(images) }
        for image in images { starting[image, default: 0] += 1 }
        let hexId = DockerContainerID.hexId(for: container)
        startingIds.insert(hexId)
        defer {
            startingIds.remove(hexId)
            for image in images {
                let left = starting[image, default: 1] - 1
                starting[image] = left > 0 ? left : nil
            }
            wakeWaiters()
        }
        return try await body()
    }

    /// Keeps the volumes of the container created as `hexId` from being rebuilt, even after its start failed, until `clearBooted`.
    func bootedWithoutProcess(hexId: String) {
        booted.insert(hexId)
    }

    /// The process of the container created as `hexId` is about to start, which takes the VM down if it fails,
    /// or the VM was stopped.
    func clearBooted(hexId: String) {
        booted.remove(hexId)
    }

    /// Runs `body`, which may change or replace the file at `image`, unless a container may have it attached.
    func rebuild(
        _ image: String,
        logger: Logger,
        listContainers: @Sendable () async throws -> [ContainerSnapshot],
        listRetiredPods: @Sendable () -> [RetiredPod] = { RetiredPod.all() },
        _ body: @Sendable () async -> Void
    ) async {
        while starting[image] != nil || rebuilding.contains(image) { await nextChange([image]) }
        rebuilding.insert(image)
        defer {
            rebuilding.remove(image)
            wakeWaiters()
        }
        do {
            // A start may end during the listing, which then still shows the container as stopped.
            let before = startingIds.union(booted)
            let containers = try await listContainers()
            // Listed second, so that a container deleted meanwhile is in one of the lists.
            let userId =
                Self.user(of: image, in: containers, starting: before.union(startingIds).union(booted))?.id
                ?? listRetiredPods().first { Self.volumeImages($0.mounts).contains(image) }?.id
            if let userId {
                logger.warning("[volume-image] \(image) left as it is: container \(userId) is using it")
                return
            }
        } catch {
            logger.warning("[volume-image] \(image) left as it is: could not list the containers: \(error)")
            return
        }
        await body()
    }

    /// A container that may have `image` attached: its VM is up, or one in `starting` is joining it.
    static func user(of image: String, in containers: [ContainerSnapshot], starting: Set<String> = []) -> ContainerSnapshot? {
        let active = containers.filter { $0.status != .stopped || starting.contains(DockerContainerID.hexId(for: $0)) }
        let ids = Set(active.map(\.id) + active.compactMap(\.configuration.networkContainer))
        return containers.first { ids.contains($0.id) && volumeImages(of: $0).contains(image) }
    }

    private static func volumeImages(of container: ContainerSnapshot) -> Set<String> {
        volumeImages(container.configuration.mounts)
    }

    private static func volumeImages(_ mounts: [Filesystem]) -> Set<String> {
        Set(mounts.filter(\.isBlock).map(\.source))
    }

    private func nextChange(_ images: Set<String>) async {
        await withCheckedContinuation { waiters.append((images, $0)) }
    }

    private func wakeWaiters() {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.continuation.resume() }
    }
}
