import ContainerResource
import Foundation
import Logging

/// Anonymous volumes of removed containers whose VM still holds them: the containers sharing its
/// network keep it running. They are removed when a container event finds the VM gone. Persisted,
/// as the label naming them went with their container.
actor HeldVolumeRemovals {
    static let shared = HeldVolumeRemovals()

    /// Volumes by name, with the Docker id of the removed container.
    private(set) var pending: [String: String] = [:]
    private var fileURL: URL?
    private var requested = false
    private var worker: Task<Void, Never>?
    private let remove: @Sendable ([String]) async -> [String]
    private let containers: @Sendable () async -> [ContainerSnapshot]?

    /// `remove` returns the volumes it could not remove; `containers` is nil if the list failed.
    init(
        remove: @escaping @Sendable ([String]) async -> [String] = { names in
            var logger = Logger(label: "socktainer.held-volumes")
            logger.logLevel = .error  // still held is expected here
            // An exit is reported a moment before container releases the VM.
            return await ContainerAnonymousVolumes.remove(names: names, logger: logger, retries: 30)
        },
        containers: @escaping @Sendable () async -> [ContainerSnapshot]? = { await AutoRemoveGuestProbe.shared.containers() }
    ) {
        self.remove = remove
        self.containers = containers
    }

    /// Loads the volumes left by an earlier run, and tries again on every container event that may
    /// free one, or put one to use.
    func configure(storageDirectory: URL, broadcaster: EventBroadcaster) async {
        let url = storageDirectory.appendingPathComponent("socktainer-held-volumes.json")
        fileURL = url
        if let data = try? Data(contentsOf: url), let recorded = try? JSONDecoder().decode([String: String].self, from: data) {
            pending.merge(recorded) { current, _ in current }
        }
        let events = await broadcaster.stream()
        Task {
            for await event in events where event.Type == "container" && ["create", "die", "destroy"].contains(event.Action) {
                attempt()
            }
        }
        attempt()
    }

    func add(_ names: [String], owner: String) {
        guard !names.isEmpty else { return }
        for name in names { pending[name] = owner }
        save()
        // The VM may have stopped since the caller tried.
        attempt()
    }

    /// Requests made during an attempt share the next one.
    private func attempt() {
        guard !pending.isEmpty else { return }
        requested = true
        guard worker == nil else { return }
        worker = Task { await run() }
    }

    private func run() async {
        while requested {
            requested = false
            let names = pending
            let left = Set(await remove(names.keys.sorted()))
            var done = Set(names.keys).subtracting(left)
            // One another listed container mounts is in use, not held: moby keeps it for good. An
            // `--rm` owner may still be listed while it shuts down.
            if !left.isEmpty, let listed = await containers() {
                for container in listed {
                    let hexId = DockerContainerID.hexId(for: container)
                    done.formUnion(container.configuration.mounts.compactMap(\.volumeName).filter { left.contains($0) && names[$0] != hexId })
                }
            }
            if !done.isEmpty {
                for name in done { pending[name] = nil }
                save()
            }
        }
        worker = nil
    }

    private func save() {
        guard let fileURL else { return }
        do {
            try JSONEncoder().encode(pending).write(to: fileURL, options: .atomic)
        } catch {
            Logger(label: "socktainer.held-volumes").warning("could not record the volumes to remove: \(error)")
        }
    }
}
