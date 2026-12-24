import ContainerAPIClient
import ContainerResource
import Vapor

/// `NetworkMode: container:<name|id>` (`docker run --network container:X`, Compose
/// `network_mode: service:X`): the container runs in X's VM and shares its network
/// (container 1.7.1-multiarch.8, `ContainerConfiguration.networkContainer`).
enum NetworkContainerMode {
    static let prefix = "container:"
    /// moby's `none` network mode: no network but loopback (no attachments, no pod).
    static let none = "none"
    /// The `<id>` of moby's `container:<id>` NetworkMode: X's Docker id, recorded at create.
    static let label = "socktainer.network-mode"

    /// The container `mode` joins, or nil when it is no container mode.
    /// moby's runconfig.validateNetContainerMode: "container" alone is no network name.
    static func target(of mode: String?) throws -> String? {
        guard let mode, mode == "container" || mode.hasPrefix(prefix) else { return nil }
        let target = String(mode.dropFirst(prefix.count))
        guard !target.isEmpty else {
            throw Abort(.badRequest, reason: "invalid network mode: invalid container format container:<name|id>")
        }
        return target
    }

    /// moby's runconfig.validateNetContainerMode conflicts, in its order.
    static func validate(
        hostname: String?, macAddress: String? = nil, exposedPorts: [String: EmptyObject]?, hostConfig: HostConfig?
    ) throws {
        let conflict: String? =
            if hostname?.isEmpty == false {
                "conflicting options: hostname and the network mode"
            } else if hostConfig?.Links?.isEmpty == false {
                "conflicting options: container type network can't be used with links. This would result in undefined behavior"
            } else if hostConfig?.Dns?.isEmpty == false {
                "conflicting options: dns and the network mode"
            } else if hostConfig?.ExtraHosts?.isEmpty == false {
                "conflicting options: custom host-to-IP mapping and the network mode"
            } else if macAddress?.isEmpty == false {
                "conflicting options: mac-address and the network mode"
            } else if hostConfig?.PortBindings?.isEmpty == false || hostConfig?.PublishAllPorts == true {
                "conflicting options: port publishing and the container type network mode"
            } else if exposedPorts?.isEmpty == false {
                "conflicting options: port exposing and the container type network mode"
            } else {
                nil
            }
        if let conflict { throw Abort(.badRequest, reason: conflict) }
    }

    /// moby's answer for `docker network connect` of a container in container mode.
    static let sharedNetworkConflict = "container sharing network namespace with another container or host cannot be connected to any other network"

    /// The container a create request joins, checked as moby checks the request
    /// (runconfig.decodeContainerConfig); nil for any other network mode.
    static func join(_ body: CreateContainerRequest, client: ClientContainerProtocol) async throws -> ContainerSnapshot? {
        guard let reference = try target(of: body.HostConfig?.NetworkMode) else { return nil }
        // API >= 1.44 sends --mac-address in the endpoint settings, older ones in Config.
        let macAddress = body.NetworkingConfig?.EndpointsConfig?.values.lazy.compactMap(\.MacAddress).first { !$0.isEmpty } ?? body.MacAddress
        try validate(hostname: body.Hostname, macAddress: macAddress, exposedPorts: body.ExposedPorts, hostConfig: body.HostConfig)
        return try await resolve(reference, client: client)
    }

    /// The container `reference` names. moby resolves it only at start, as a system error;
    /// a 404 here would make `docker run` pull the image.
    static func resolve(_ reference: String, client: ClientContainerProtocol) async throws -> ContainerSnapshot {
        let found: ContainerSnapshot?
        do {
            found = try await client.getContainer(id: reference)
        } catch ClientContainerError.ambiguousId(let reference, let matches) {
            throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
        }
        guard let joined = found else { throw gone(reference) }
        return joined
    }

    /// The container whose VM a container joining `joined` runs in: container allows no chains.
    static func pod(joining joined: ContainerSnapshot) -> String {
        joined.configuration.networkContainer ?? joined.id
    }

    /// The containers in the VM of `id`, in list order. Not the stopped ones left from a deleted
    /// container of that name: their label names neither `id` nor another container in its VM.
    static func guestSnapshots(of id: String, in containers: [ContainerSnapshot]) -> [ContainerSnapshot] {
        let named = containers.filter { $0.configuration.networkContainer == id }
        guard !named.isEmpty, let pod = containers.first(where: { $0.id == id }) else { return named }
        var members: Set<String> = [DockerContainerID.hexId(for: pod)]
        var guests: Set<String> = []
        while true {
            let found = named.filter { guest in
                guard !guests.contains(guest.id) else { return false }
                // container frees a deleted container's name only once none of its guests run.
                guard guest.status == .stopped, let joined = guest.configuration.labels[label] else { return true }
                return members.contains(joined)
            }
            guard !found.isEmpty else { break }
            guests.formUnion(found.map(\.id))
            members.formUnion(found.map { DockerContainerID.hexId(for: $0) })
        }
        return named.filter { guests.contains($0.id) }
    }

    /// The native ids of the containers in the VM of `id`, sorted.
    static func guests(of id: String, in containers: [ContainerSnapshot]) -> [String] {
        guestSnapshots(of: id, in: containers).map(\.id).sorted()
    }

    /// The Docker id of the container `container` joined, or the native id of its pod.
    static func reference(of container: ContainerSnapshot) -> String? {
        guard let pod = container.configuration.networkContainer else { return nil }
        return container.configuration.labels[label] ?? pod
    }

    /// `container:<id>` for a container in another's VM, `none` for one without networks, else nil.
    static func modeWithoutNetwork(of container: ContainerSnapshot) -> String? {
        if let reference = reference(of: container) { return prefix + reference }
        return isNone(container) ? none : nil
    }

    /// Docker's `HostConfig.NetworkMode`: `modeWithoutNetwork`, else its first network.
    static func networkMode(of container: ContainerSnapshot) -> String {
        modeWithoutNetwork(of: container)
            ?? container.networks.first?.network ?? container.configuration.networks.first?.network ?? "default"
    }

    /// Created with `--network none`: socktainer attaches every other container to a network.
    static func isNone(_ container: ContainerSnapshot) -> Bool {
        container.configuration.networks.isEmpty && container.networks.isEmpty && container.configuration.networkContainer == nil
    }

    /// moby's answers when the container whose network namespace this one joins is gone
    /// (a system error) or not running (daemon/container_operations.go getNetworkedContainer).
    static func abort(for error: any Error) -> Abort? {
        switch error {
        case ClientContainerError.networkContainerGone(let reference):
            return gone(reference)
        case ClientContainerError.networkContainerNotRunning(let name, let state):
            return Abort(.conflict, reason: "cannot join network namespace of a non running container: container \(name) is \(state)")
        case ClientContainerError.networkContainerRestarting(let name):
            return Abort(.conflict, reason: "cannot join network namespace of container: Container \(name) is restarting, wait until the container is running")
        default:
            return nil
        }
    }

    private static func gone(_ reference: String) -> Abort {
        Abort(.internalServerError, reason: "joining network namespace of container: No such container: \(reference)")
    }
}

/// Whether container still lists an exited `--rm` container: it drops one at its exit, though the
/// VM runs on for those sharing its network. Uses the client set at startup; without one (tests),
/// every container is gone.
actor AutoRemoveGuestProbe {
    enum State: Sendable, Equatable {
        case gone
        /// Gone, and a new container has its name.
        case replaced
        case present
    }

    static let shared = AutoRemoveGuestProbe()
    private var client: (any ClientContainerProtocol)?

    func use(_ client: any ClientContainerProtocol) { self.client = client }

    /// Every container listed; nil if the list failed.
    func containers() async -> [ContainerSnapshot]? {
        guard let client else { return [] }
        return try? await client.list(showAll: true, filters: [:])
    }

    /// Found by its Docker id, which a rename keeps; a new container under its name is not it.
    static func state(_ nativeId: String, hexId: String, in containers: [ContainerSnapshot]) -> State {
        if containers.contains(where: { DockerContainerID.hexId(for: $0) == hexId }) { return .present }
        return containers.contains { $0.id == nativeId } ? .replaced : .gone
    }
}
