import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// `NetworkMode: container:<name|id>`: a container in another container's VM (container 1.7.1-multiarch.8).
@Suite("NetworkMode container:<name|id>")
struct NetworkContainerModeTests {
    // MARK: request

    @Test("only container:<name|id> is container mode", arguments: [nil, "", "default", "bridge", "host", "mynet", "containers"])
    func notContainerMode(mode: String?) throws {
        #expect(try NetworkContainerMode.target(of: mode) == nil)
    }

    @Test("container:<name|id> names the container to join")
    func containerMode() throws {
        #expect(try NetworkContainerMode.target(of: "container:web") == "web")
        #expect(try NetworkContainerMode.target(of: "container:0123abcd") == "0123abcd")
    }

    @Test("container without a name is moby's 400", arguments: ["container", "container:"])
    func containerWithoutName(mode: String) throws {
        let error = #expect(throws: Abort.self) { try NetworkContainerMode.target(of: mode) }
        #expect(error?.status == .badRequest)
        #expect(error?.reason == "invalid network mode: invalid container format container:<name|id>")
    }

    @Test("moby's conflicts with container mode, in its order")
    func conflicts() throws {
        func reason(hostname: String? = nil, mac: String? = nil, exposed: [String: EmptyObject]? = nil, _ hostConfig: [String: Any] = [:]) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: hostConfig)
            let decoded = try JSONDecoder().decode(HostConfig.self, from: data)
            do {
                try NetworkContainerMode.validate(hostname: hostname, macAddress: mac, exposedPorts: exposed, hostConfig: decoded)
                return nil
            } catch let abort as Abort {
                #expect(abort.status == .badRequest)
                return abort.reason
            }
        }
        #expect(try reason() == nil)
        #expect(try reason(hostname: "", ["Dns": [], "ExtraHosts": [], "Links": [], "PortBindings": [:], "PublishAllPorts": false]) == nil)
        #expect(try reason(hostname: "h", ["Dns": ["1.1.1.1"]]) == "conflicting options: hostname and the network mode")
        #expect(
            try reason(["Links": ["db:db"], "Dns": ["1.1.1.1"]])
                == "conflicting options: container type network can't be used with links. This would result in undefined behavior")
        #expect(try reason(["Dns": ["1.1.1.1"], "ExtraHosts": ["a:1.2.3.4"]]) == "conflicting options: dns and the network mode")
        #expect(try reason(["ExtraHosts": ["a:1.2.3.4"]]) == "conflicting options: custom host-to-IP mapping and the network mode")
        #expect(
            try reason(mac: "02:42:ac:11:00:02", ["PublishAllPorts": true]) == "conflicting options: mac-address and the network mode")
        #expect(try reason(mac: "") == nil)
        #expect(
            try reason(["PortBindings": ["80/tcp": [["HostPort": "8080"]]]])
                == "conflicting options: port publishing and the container type network mode")
        #expect(try reason(["PublishAllPorts": true]) == "conflicting options: port publishing and the container type network mode")
        #expect(try reason(exposed: ["80/tcp": EmptyObject()]) == "conflicting options: port exposing and the container type network mode")
    }

    @Test("the container to join is resolved to the one whose VM it runs")
    func resolve() async throws {
        let pod = snapshot("pod")
        let guest = snapshot("guest", joining: "pod")
        let client = NetworkContainerClient([pod, guest])

        let direct = try await NetworkContainerMode.resolve("pod", client: client)
        #expect(direct.id == "pod" && NetworkContainerMode.pod(joining: direct) == "pod")
        // container allows no chains; moby joins the same namespace.
        let chained = try await NetworkContainerMode.resolve("guest", client: client)
        #expect(chained.id == "guest" && NetworkContainerMode.pod(joining: chained) == "pod")

        // Not a 404: `docker run` would pull the image and create again.
        let error = await #expect(throws: Abort.self) { try await NetworkContainerMode.resolve("gone", client: client) }
        #expect(error?.status == .internalServerError)
        #expect(error?.reason == "joining network namespace of container: No such container: gone")
    }

    // MARK: start

    @Test("a guest booted by an earlier start isn't a failure, whatever its pod's lookup says")
    func bootstrapRace() async throws {
        let guest = snapshot("guest", joining: "pod")
        let booted = ContainerizationError(.invalidState, message: "container expected to be in created state, got: booted")
        struct Timeout: Error {}
        #expect(await ClientContainerService.bootstrapFailure(of: guest, error: booted) { _ in throw Timeout() } == nil)
        #expect(await ClientContainerService.bootstrapFailure(of: guest, error: booted) { _ in snapshot("pod") } == nil)

        // A failed lookup keeps the bootstrap error.
        let boom = ContainerizationError(.internalError, message: "boom")
        let kept = await ClientContainerService.bootstrapFailure(of: guest, error: boom) { _ in throw Timeout() }
        #expect((kept as? ContainerizationError)?.message == "boom")
        let gone = await ClientContainerService.bootstrapFailure(of: guest, error: boom) { _ in nil }
        guard case .networkContainerGone? = gone as? ClientContainerError else {
            Issue.record("got \(String(describing: gone))")
            return
        }
        let stopped = await ClientContainerService.bootstrapFailure(of: guest, error: boom) { _ in snapshot("pod") }
        guard case .networkContainerNotRunning? = stopped as? ClientContainerError else {
            Issue.record("got \(String(describing: stopped))")
            return
        }
    }

    @Test("start needs the joined container running, with moby's errors")
    func startChecks() async throws {
        let guest = snapshot("guest", joining: "pod", labels: [NetworkContainerMode.label: "abc123"])
        try await ClientContainerService.checkNetworkContainer(of: guest) { _ in snapshot("pod", status: .running) }
        try await ClientContainerService.checkNetworkContainer(of: snapshot("plain")) { _ in nil }

        // A lookup that failed isn't a missing container.
        struct Timeout: Error {}
        await #expect(throws: Timeout.self) {
            try await ClientContainerService.checkNetworkContainer(of: guest) { _ in throw Timeout() }
        }
        await #expect {
            try await ClientContainerService.checkNetworkContainer(of: guest) { _ in nil }
        } throws: { error in
            guard case ClientContainerError.networkContainerGone(let reference) = error else { return false }
            return reference == "abc123"
        }
        await #expect {
            try await ClientContainerService.checkNetworkContainer(of: guest) { _ in snapshot("pod", status: .paused) }
        } throws: { error in
            guard case ClientContainerError.networkContainerNotRunning(let name, let state) = error else { return false }
            return name == "pod" && state == "paused"
        }

        // container refused the bootstrap for a stopped pod that runs again now.
        let refused = ContainerizationError(.invalidState, message: "container pod must be running to share its network")
        await #expect {
            try await ClientContainerService.checkNetworkContainer(of: guest, bootstrapError: refused) { _ in snapshot("pod", status: .running) }
        } throws: { error in
            guard case ClientContainerError.networkContainerRestarting(let name) = error else { return false }
            return name == "pod"
        }
        try await ClientContainerService.checkNetworkContainer(of: guest, bootstrapError: ContainerizationError(.internalError, message: "boom")) { _ in
            snapshot("pod", status: .running)
        }
        // X in the VM of another is checked itself.
        await #expect {
            try await ClientContainerService.checkNetworkContainer(of: guest) { id in
                id == "abc123" ? snapshot("x", joining: "pod") : snapshot("pod", status: .running)
            }
        } throws: { error in
            guard case ClientContainerError.networkContainerNotRunning(let name, _) = error else { return false }
            return name == "x"
        }

        let restarting = ContainerStartRoute.startError(ClientContainerError.networkContainerRestarting(name: "pod"), container: nil)
        #expect(restarting?.status == .conflict)
        #expect(restarting?.reason == "cannot join network namespace of container: Container pod is restarting, wait until the container is running")
        let rebuild = ContainerStartRoute.startError(ClientContainerError.conflict(id: "pod", reason: "containers guest share it"), container: nil)
        #expect(rebuild?.status == .conflict)
        #expect(rebuild?.reason == "cannot start container: containers guest share it")

        let gone = ContainerStartRoute.startError(ClientContainerError.networkContainerGone(reference: "abc123"), container: nil)
        #expect(gone?.status == .internalServerError)
        #expect(gone?.reason == "joining network namespace of container: No such container: abc123")
        let stopped = ContainerStartRoute.startError(
            ClientContainerError.networkContainerNotRunning(name: "pod", state: "exited"), container: nil)
        #expect(stopped?.status == .conflict)
        #expect(stopped?.reason == "cannot join network namespace of a non running container: container pod is exited")
        #expect(ContainerStartRoute.startError(ClientContainerError.notFound(id: "x"), container: nil) == nil)
    }

    @Test("start route answers a stopped joined container with moby's 409")
    func startRoute() async throws {
        let guest = snapshot("guest-start", joining: "pod")
        let mock = StaticSnapshotClientMock(
            snapshot: guest, startError: ClientContainerError.networkContainerNotRunning(name: "pod", state: "exited"))
        try await withRoutes({ try $0.register(collection: ContainerStartRoute(client: mock)) }) { app in
            try await app.testing().test(.POST, "/v1.51/containers/guest-start/start") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot join network namespace of a non running container: container pod is exited"))
            }
        }
    }

    // MARK: inspect and list

    @Test("inspect reports container:<id> and no networks of its own, as moby does")
    func inspect() async throws {
        let guest = snapshot("guest", joining: "pod", labels: [NetworkContainerMode.label: "abc123"], status: .running)
        let client = NetworkContainerClient([guest])
        try await withRoutes({ try $0.register(collection: ContainerInspectRoute(client: client)) }) { app in
            try await app.testing().test(.GET, "/v1.51/containers/guest/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.HostConfig.NetworkMode == "container:abc123")
                #expect(inspect.NetworkSettings.Networks?.isEmpty ?? true)
                #expect(inspect.NetworkSettings.Ports?.isEmpty ?? true)
                #expect(inspect.Config.Hostname == "pod")
                #expect(inspect.Config.NetworkDisabled == false)
            }
        }
    }

    @Test("NetworkMode: container:<id>, none, else the first network")
    func networkMode() throws {
        #expect(snapshot("g", joining: "pod", labels: [NetworkContainerMode.label: "abc"]).networkMode == "container:abc")
        // Created by container itself: its native id.
        #expect(snapshot("g", joining: "pod").networkMode == "container:pod")
        // No networks and no pod: created with `--network none`.
        #expect(snapshot("plain").networkMode == "none")
        #expect(snapshot("plain").hasNoNetwork)
        #expect(!snapshot("g", joining: "pod").hasNoNetwork)
        let attached = try makeContainerSnapshot(nativeId: "n", ip: "192.168.64.9", network: "mynet", labels: [:], status: .running)
        #expect(attached.networkMode == "mynet")
    }

    // MARK: pause, delete, connect, prune

    @Test("a container in another's VM can't be paused: its VM is that container's")
    func pauseGuest() async throws {
        let guest = snapshot("guest", joining: "pod", status: .running)
        #expect(throws: ClientContainerError.self) { try ClientContainerService.checkPausable(guest, pause: true) }
        try ClientContainerService.checkPausable(snapshot("pod", status: .running), pause: true)

        let client = NetworkContainerClient([guest])
        try await withRoutes({ try $0.register(collection: ContainerPauseRoute(client: client)) }) { app in
            try await app.testing().test(.POST, "/v1.51/containers/guest/pause") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot pause container \(DockerContainerID.hexId(for: guest)): it shares the network namespace"))
            }
        }
        #expect(await client.calls.isEmpty)
    }

    @Test("container's refusal to pause a VM others share is a 409")
    func pauseRefusal() throws {
        let refusal = ContainerizationError(.unsupported, message: "container pod can not be paused: containers guest share its network")
        #expect(ClientContainerService.refusal(refusal) == refusal.message)
        let wrapped = ContainerizationError(.internalError, message: "failed to pause", cause: refusal)
        #expect(ClientContainerService.refusal(wrapped) == refusal.message)
        #expect(ClientContainerService.refusal(ContainerizationError(.invalidState, message: "not running")) == nil)
        // A delete container refuses while it runs.
        let deleteRefusal = ContainerizationError(.invalidState, message: "container pod is running and can not be deleted")
        #expect(ClientContainerService.refusal(deleteRefusal, code: .invalidState) == deleteRefusal.message)
    }

    @Test("removing a container leaves those sharing its network, as moby does")
    func deletePod() async throws {
        let guest = snapshot("guest", joining: "pod", status: .running)
        for (status, query, calls) in [(RuntimeStatus.running, "?force=true", ["stop pod", "delete pod"]), (.stopped, "", ["delete pod"])] {
            let client = NetworkContainerClient([snapshot("pod", status: status), guest])
            try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }) { app in
                try await app.testing().test(.DELETE, "/v1.51/containers/pod\(query)") { res async in
                    #expect(res.status == .noContent)
                }
            }
            #expect(await client.calls == calls)
        }
    }

    @Test("a running container in another's network namespace can't connect to a network")
    func connect() async throws {
        let client = NetworkContainerClient([snapshot("guest", joining: "pod", status: .running), snapshot("stopped", joining: "pod")])
        try await withRoutes({ try $0.register(collection: NetworkConnectRoute(client: client)) }) { app in
            try await app.testing().test(
                .POST, "/v1.51/networks/mynet/connect", beforeRequest: { try $0.content.encode(["Container": "guest"]) }
            ) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains(NetworkContainerMode.sharedNetworkConflict))
            }
            // moby keeps a stopped one's endpoint config, never used.
            try await app.testing().test(
                .POST, "/v1.51/networks/mynet/connect", beforeRequest: { try $0.content.encode(["Container": "stopped"]) }
            ) { res async in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("prune removes the containers in another's VM before that one; restart recovery starts it first")
    func order() {
        let containers = [snapshot("guest", joining: "pod"), snapshot("pod"), snapshot("other")]
        #expect(ClientContainerService.pruneCandidates(containers, filters: [:]).map(\.id) == ["guest", "pod", "other"])
        #expect(ContainerRestartRecovery.startOrder(containers).map(\.id) == ["pod", "other", "guest"])
        // A container joining one in the VM of another starts after that one.
        let x = snapshot("x", joining: "pod")
        let chained = [
            snapshot("y", joining: "pod", labels: [NetworkContainerMode.label: DockerContainerID.hexId(for: x)]),
            snapshot("pod"), x,
        ]
        #expect(ContainerRestartRecovery.startOrder(chained).map(\.id) == ["pod", "x", "y"])
        #expect(NetworkContainerMode.guests(of: "pod", in: containers + [snapshot("a", joining: "pod")]) == ["a", "guest"])
    }

    @Test("a container others share the network of can't be renamed")
    func rename() async throws {
        let client = NetworkContainerClient([snapshot("pod"), snapshot("guest", joining: "pod")])
        try await withRoutes({ try $0.register(collection: ContainerRenameRoute(client: client)) }) { app in
            try await app.testing().test(.POST, "/v1.51/containers/pod/rename?name=pod2") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("Cannot rename container: containers guest share its network namespace"))
            }
        }
    }

    @Test("an --rm container is cleaned up at its exit; its volumes wait while others run in its VM", arguments: [RuntimeStatus.running, .stopped])
    func autoRemoveWithGuests(guestStatus: RuntimeStatus) async throws {
        let id = "rm-pod-\(UUID().uuidString)"
        let labels = [ContainerAnonymousVolumes.label: try ContainerAnonymousVolumes.encode(["v"])]
        let removed = Flag()
        let deferred = Flag()
        await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: labels)
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil, broadcaster: nil,
            removeVolumes: { names, _ in if names == ["v"] { await removed.set() } },
            deferVolumes: { names, owner in if names == ["v"], owner == id { await deferred.set() } },
            containers: { [snapshot("guest", joining: id, status: guestStatus)] })
        #expect(await ContainerInfoCache.shared.get(id: id) == nil)
        #expect(await deferred.value == (guestStatus == .running))
        #expect(await removed.value == (guestStatus == .stopped))
    }

    @Test("stopped guests of a deleted container aren't those of a new one under its name")
    func leftoverGuests() {
        func labels(_ joined: ContainerSnapshot, seed: String? = nil) -> [String: String] {
            var labels = [NetworkContainerMode.label: DockerContainerID.hexId(for: joined)]
            labels[DockerContainerID.idSeedLabel] = seed
            return labels
        }
        let old = snapshot("pod", labels: [DockerContainerID.idSeedLabel: "old"])
        let pod = snapshot("pod", labels: [DockerContainerID.idSeedLabel: "new"])
        let left = snapshot("left", joining: "pod", labels: labels(old))
        let leftChained = snapshot("left-chained", joining: "pod", labels: labels(left))
        let guest = snapshot("guest", joining: "pod", labels: labels(pod))
        let chained = snapshot("chained", joining: "pod", labels: labels(guest))
        // It joined a container deleted since.
        let running = snapshot("running", joining: "pod", labels: labels(left), status: .running)
        let unlabelled = snapshot("unlabelled", joining: "pod")
        #expect(
            NetworkContainerMode.guestSnapshots(of: "pod", in: [leftChained, chained, left, guest, pod, unlabelled]).map(\.id)
                == ["chained", "guest", "unlabelled"])
        #expect(NetworkContainerMode.guests(of: "pod", in: [running, pod]) == ["running"])
        // A rename keeps the Docker id the label names.
        let renamed = snapshot("pod2", labels: [DockerContainerID.idSeedLabel: "new"])
        let moved = snapshot("guest", joining: "pod2", labels: labels(pod))
        #expect(NetworkContainerMode.guests(of: "pod2", in: [renamed, moved]) == ["guest"])
    }

    @Test("copy-up skips the volumes of a container whose VM runs guests")
    func volumesOfOwnersWithGuests() {
        func owner(_ id: String, status: RuntimeStatus = .stopped) -> ContainerSnapshot {
            var owner = snapshot(id, status: status)
            owner.configuration.mounts = [
                .volume(name: id, format: "ext4", source: "/volumes/\(id)/volume.img", destination: "/data", options: []),
                .virtiofs(source: "/tmp/\(id)", destination: "/bind", options: []),
            ]
            return owner
        }
        let containers = [
            owner("pod"), snapshot("guest", joining: "pod", status: .running),
            owner("idle-pod"), snapshot("idle-guest", joining: "idle-pod"),
            owner("running", status: .running), snapshot("other-guest", joining: "running", status: .running), owner("stopped"),
            owner("alone", status: .paused),
        ]
        func isUsed(_ id: String, starting: Set<String> = []) -> Bool {
            VolumeImageGate.user(of: "/volumes/\(id)/volume.img", in: containers, starting: starting) != nil
        }
        #expect(["pod", "idle-pod", "running", "stopped", "alone"].filter { isUsed($0) } == ["pod", "running", "alone"])
        // A guest that starts keeps the VM it joins up.
        #expect(isUsed("idle-pod", starting: [DockerContainerID.hexId(for: containers[3])]))
    }

    @Test("a guest is rebuilt only while the container whose VM it is in can't go")
    func rebuildHoldsOwner() async throws {
        let guest = snapshot("guest", joining: "pod")
        let all = [snapshot("pod", status: .running), guest]
        #expect(try await ClientContainerService.owner(of: guest, in: all, before: "renamed") { _ in false } == "pod")
        #expect(try await ClientContainerService.owner(of: all[0], in: all, before: "renamed") { _ in true } == nil)
        await #expect(throws: ClientContainerError.self) {
            try await ClientContainerService.owner(of: guest, in: all, before: "renamed") { $0 == "pod" }
        }
        await #expect(throws: ClientContainerError.self) {
            try await ClientContainerService.owner(of: guest, in: [guest], before: "renamed") { _ in false }
        }
    }

    @Test("a network a container or its running VM is on keeps its DNS sidecar and isn't removed")
    func networkInUse() async throws {
        func onNetwork(_ container: ContainerSnapshot) -> ContainerSnapshot {
            var container = container
            container.configuration.networks = [.init(network: "mynet", options: .init(hostname: container.id))]
            return container
        }
        let owner = onNetwork(snapshot("pod"))
        let deleted = RetiredPod(id: "deleted", networks: owner.configuration.networks, mounts: [])
        let containers = [owner, snapshot("guest", joining: "pod", status: .running)]
        #expect(ClientNetworkService.referringContainers(network: "mynet", in: containers, retired: [deleted]) == ["deleted", "pod"])
        #expect(ClientNetworkService.referringContainers(network: "other", in: containers, retired: [deleted]).isEmpty)

        let client = ReferredNetworkClient(referring: ["used": ["pod"]])
        try await withRoutes({
            try $0.register(collection: NetworkDeleteRoute(client: client))
            try $0.register(collection: NetworkPruneRoute(client: client))
        }) { app in
            try await app.testing().test(.DELETE, "/v1.51/networks/used") { res async in
                #expect(res.status == .forbidden)
                #expect(res.body.string.contains("network used id used has active endpoints"))
            }
            try await app.testing().test(.POST, "/v1.51/networks/prune") { res async in #expect(res.status == .ok) }
        }
        #expect(await client.deleted == ["free"])
    }

    @Test("the generated /etc/hosts goes with the last container that mounts it")
    func hostsRemovedWithLastMount() throws {
        let generated = try ExtraHostsFile.create(extraHosts: ["a:1.2.3.4"], hostname: "pod")
        var guest = snapshot("guest", joining: "pod")
        guest.configuration.mounts = [generated.mount]
        // A guest's label names the file too.
        let labels = [ExtraHostsFile.label: ExtraHostsFile.labelValue(of: generated.mount)]
        #expect(labels[ExtraHostsFile.label] == generated.label)
        ExtraHostsFile.remove(labels: labels, unlessMountedBy: [snapshot("other"), guest])
        #expect(FileManager.default.fileExists(atPath: generated.mount.source))
        ExtraHostsFile.remove(labels: labels, unlessMountedBy: [snapshot("other")])
        #expect(!FileManager.default.fileExists(atPath: generated.mount.source))
    }

    @Test("a rebuild that can't create a guest again names it, and fails")
    func reattachNamesLostGuests() async {
        let guests = [snapshot("g1", joining: "old"), snapshot("g2", joining: "old"), snapshot("g3", joining: "old")]
            .map { (configuration: $0.configuration, options: ContainerCreateOptions(autoRemove: false)) }
        let created = CreatedGuests()
        let lost = await ClientContainerService.reattach(guests, to: "new") { guest, _ in
            struct CreateFailed: Error {}
            if guest.id == "g2" { throw CreateFailed() }
            await created.add(guest.id, pod: guest.networkContainer)
        }
        #expect(lost == ["g2"])
        #expect(await created.value == ["g1 in new", "g3 in new"])
        guard case .conflict(let id, let reason)? = ClientContainerService.lostGuestsError(lost, pod: "new") else {
            Issue.record("expected a conflict")
            return
        }
        #expect(id == "new")
        #expect(reason.contains("g2"))
        #expect(ClientContainerService.lostGuestsError([], pod: "new") == nil)
    }

    @Test("an --rm container that was renamed is found by its Docker id")
    func autoRemoveProbeFollowsRename() {
        let seed = "rm-pod-\(UUID().uuidString.prefix(8).lowercased())"
        let pod = snapshot(seed, labels: [DockerContainerID.idSeedLabel: seed])
        let hexId = DockerContainerID.hexId(for: pod)
        let renamed = snapshot("\(seed)-2", labels: [DockerContainerID.idSeedLabel: seed])
        let guest = snapshot("g-\(seed)", joining: "\(seed)-2")
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: [renamed, guest]) == .present)
        // A new container under the old name is not it.
        let newcomer = snapshot(seed, labels: [DockerContainerID.idSeedLabel: "other-\(seed)"])
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: [newcomer]) == .replaced)
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: []) == .gone)
    }

    @Test("an --rm container whose name a new one took drops only its own DNS names")
    func autoRemoveNameReusedNames() async throws {
        let id = "rm-\(UUID().uuidString.lowercased())"
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: id, ip: "10.0.0.9")
        #expect(dnsServer.listEntries()[id] != nil)
        dnsServer.register(hostname: "alias-\(id)", ip: "10.0.0.10")
        _ = ConnectedNetworkAliases.shared.set(nativeId: id, network: "n", aliases: ["alias-\(id)"])
        ConnectedNetworkAliases.shared.setOwner(nativeId: id, ip: "10.0.0.10")
        await ContainerInfoCache.shared.set(hexId: "old-\(id)", nativeId: id, image: "alpine", labels: [:], ip: "10.0.0.9")
        await ContainerAutoRemoveCleanup.perform(
            hexId: "old-\(id)", nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: dnsServer, broadcaster: nil,
            removeVolumes: { _, _ in }, containers: { [snapshot(id, labels: [DockerContainerID.idSeedLabel: "new-\(id)"])] })
        #expect(dnsServer.listEntries()[id] == nil)
        #expect(dnsServer.listEntries()["alias-\(id)"] != nil, "the new one's")
        #expect(ConnectedNetworkAliases.shared.owner(nativeId: id) == "10.0.0.10")
        ConnectedNetworkAliases.shared.forget(nativeId: id)
    }

    @Test("a mark left under a name by a container gone another way isn't a new one's")
    func staleAutoRemoveMark() async {
        let name = "left-\(UUID().uuidString)"
        await ContainerInfoCache.shared.markAutoRemove(hexId: "old-hex-\(name)", nativeId: name)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: "new-hex-\(name)") == false)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: "old-hex-\(name)"))
    }

    @Test("a container under the name of a removed --rm container is not that one")
    func probeByDockerId() {
        let pod = snapshot("pod")
        let hexId = DockerContainerID.hexId(for: pod)
        #expect(AutoRemoveGuestProbe.state("pod", hexId: hexId, in: [pod, snapshot("g", joining: "pod")]) == .present)
        let reused = snapshot("pod", labels: [DockerContainerID.idSeedLabel: "other"])
        #expect(AutoRemoveGuestProbe.state("pod", hexId: hexId, in: [reused]) == .replaced)
        #expect(AutoRemoveGuestProbe.state("pod", hexId: hexId, in: []) == .gone)
    }

    @Test("the cleanup of a removed container leaves a new one under its name alone")
    func cacheRemoveKeepsNewContainer() async {
        let name = "reused-\(UUID().uuidString)"
        await ContainerInfoCache.shared.set(hexId: "old-hex-\(name)", nativeId: name, image: "a", labels: [:])
        await ContainerInfoCache.shared.markAutoRemove(hexId: "old-hex-\(name)", nativeId: name)
        await ContainerInfoCache.shared.set(hexId: "new-hex-\(name)", nativeId: name, image: "b", labels: [:])
        await ContainerInfoCache.shared.markAutoRemove(hexId: "new-hex-\(name)", nativeId: name)
        await ContainerInfoCache.shared.remove(id: "old-hex-\(name)")
        #expect(await ContainerInfoCache.shared.get(id: name)?.hexId == "new-hex-\(name)")
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: "old-hex-\(name)") == false)
        await ContainerInfoCache.shared.markAutoRemove(hexId: "old-hex-\(name)", nativeId: "old-\(name)")
        await ContainerInfoCache.shared.markAutoRemove(hexId: "new-hex-\(name)", nativeId: name)
        // An old mark under the name, as before a rename, doesn't take the new one's.
        await ContainerInfoCache.shared.markAutoRemove(hexId: "old-hex-\(name)", nativeId: name)
        await ContainerInfoCache.shared.markAutoRemove(hexId: "new-hex-\(name)", nativeId: name)
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: "old-hex-\(name)"))
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: name))
        await ContainerInfoCache.shared.remove(id: name)
    }

    @Test("stopping a container that waits to restart cancels the restart")
    func stopWhileWaitingToRestart() async throws {
        let guest = snapshot("guest-\(UUID().uuidString)", joining: "pod")
        let client = NetworkContainerClient([guest])
        await ContainerRestartState.shared.markPendingRestart(id: guest.id)
        try await withRoutes({ try $0.register(collection: ContainerStopRoute(client: client)) }) { app in
            try await app.testing().test(.POST, "/v1.51/containers/\(guest.id)/stop") { res async in
                #expect(res.status == .notModified)
            }
        }
        #expect(await ContainerRestartState.shared.consumeExplicitlyStopped(id: guest.id))
        #expect(await RestartPolicyOverrideStore.shared.lifecycle(id: DockerContainerID.hexId(for: guest))?.manuallyStopped == true)
        await ContainerRestartState.shared.clearPendingRestart(id: guest.id)
        // An aborted restart takes it along.
        #expect(await ContainerRestartState.shared.finishPendingRestart(id: guest.id) == false)
        await ContainerRestartState.shared.markPendingRestart(id: guest.id)
        #expect(await ContainerRestartState.shared.markExplicitlyStoppedIfPending(id: guest.id))
        #expect(await ContainerRestartState.shared.finishPendingRestart(id: guest.id))
        _ = await ContainerRestartState.shared.consumeExplicitlyStopped(id: guest.id)
        // Not pending: nothing to cancel.
        #expect(await ContainerRestartState.shared.markExplicitlyStoppedIfPending(id: guest.id) == false)
    }

    @Test("a container being rebuilt can't be removed meanwhile")
    func deleteWhileRebuilding() async throws {
        let pod = snapshot("rebuilt-\(UUID().uuidString)")
        let client = NetworkContainerClient([pod])
        await RebuildingContainers.shared.insert([pod.id])
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/\(pod.id)") { res async in
                #expect(res.status == .conflict)
            }
        }
        await RebuildingContainers.shared.remove([pod.id])
        #expect(await client.calls.isEmpty)
    }

    @Test("a container in another's network namespace shares its generated /etc/hosts")
    func sharedHosts() {
        var pod = snapshot("pod").configuration
        pod.mounts = [.virtiofs(source: "/tmp/hosts", destination: ExtraHostsFile.guestPath, options: [])]
        #expect(ExtraHostsFile.mount(of: pod) == nil, "a client's own bind mount isn't socktainer's")
        let generated = ExtraHostsFile.root.appendingPathComponent("abc/hosts").path
        pod.mounts = [.virtiofs(source: generated, destination: ExtraHostsFile.guestPath, options: [])]
        // Also as copied to a container in its VM, which has no label.
        #expect(ExtraHostsFile.mount(of: pod)?.source == generated)
    }

    @Test("container's own record of an --rm container is read from its bundle")
    func recordedByContainer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("containers/pod")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try JSONEncoder().encode(ContainerCreateOptions(autoRemove: true)).write(to: bundle.appendingPathComponent("options.json"))
        #expect(ClientContainerService.recordedByContainer("pod", root: root)?.autoRemove == true)
        #expect(ClientContainerService.recordedByContainer("other", root: root) == nil)
    }

    @Test("a container being rebuilt isn't reported destroyed and created")
    func rebuiltNotDestroyed() {
        let guest = snapshot("guest")
        let previous = [DockerContainerID.hexId(for: guest): guest]
        let carried = ExternalEventWatcher.carryingRebuilt(previous: previous, current: [:], rebuilding: ["guest"])
        #expect(ExternalEventWatcher.containerTransitions(previous: previous, current: carried).isEmpty)
        #expect(ExternalEventWatcher.carryingRebuilt(previous: previous, current: [:], rebuilding: []).isEmpty)
    }

    @Test("a container being rebuilt stays waited on until every rebuild of it is done")
    func rebuilding() async {
        let rebuilding = RebuildingContainers()
        let start = await rebuilding.state(of: "pod").generation
        await rebuilding.insert(["pod", "guest"])
        await rebuilding.insert(["guest"])
        await rebuilding.remove(["pod", "guest"])
        #expect(await rebuilding.contains("pod") == false)
        #expect(await rebuilding.contains("guest"))
        await rebuilding.remove(["guest"])
        #expect(await rebuilding.contains("guest") == false)
        // Rebuilds that came and went.
        #expect(await rebuilding.rebuilt(since: start + 1) == ["guest"])
        #expect(await rebuilding.rebuilt(since: start) == ["pod", "guest"])
        #expect(await rebuilding.rebuilt(since: start + 2).isEmpty)
        // A rebuild that came and went is still seen.
        #expect(await rebuilding.state(of: "pod").generation == start + 2)
    }

    @Test("a lookup of the joined container is retried, and one that keeps failing leaves its state unknown")
    func joinedContainerLookupFails() async throws {
        struct LookupFailed: Error {}
        let guest = snapshot("guest", joining: "pod")
        for failures in [2, 3] {
            let lookups = CallCounter()
            let check = {
                try await ClientContainerService.checkNetworkContainer(of: guest) { _ in
                    try await ContainerStartSteps.retrying(delayNs: 0) {
                        await lookups.increment()
                        if await lookups.value <= failures { throw LookupFailed() }
                        return snapshot("pod", status: .running)
                    }
                }
            }
            // `startForRestartPolicy` tries again on it.
            if failures < 3 { try await check() } else { await #expect(throws: StartStateUnknownError.self) { try await check() } }
        }
    }

    @Test("a guest's restart waits for the container it joins to run again")
    func restartWaitsForPod() async throws {
        let id = "waiting-guest"
        let generation = await ContainerRestartState.shared.currentGeneration(id: id)
        let mock = FlakyStartClient(failures: 2)
        let outcome = try await ContainerStartRoute.startForRestartPolicy(
            id: id, hexId: "\(id)-hex", generation: generation, client: mock, delay: .milliseconds(1))
        guard case .started(let restarted)? = outcome else {
            Issue.record("not started: \(String(describing: outcome))")
            return
        }
        #expect(await mock.starts == 3)
        #expect(await ContainerRestartState.shared.count(id: id) == 1, "one restart, however many tries")
        let gaveUp = FlakyStartClient(failures: 5)
        await #expect(throws: ClientContainerError.self) {
            _ = try await ContainerStartRoute.startForRestartPolicy(
                id: id, hexId: "\(id)-hex", generation: restarted, client: gaveUp, attempts: 3, delay: .milliseconds(1))
        }
        #expect(await gaveUp.starts == 3)
        // Removed or stopped meanwhile.
        let unwanted = FlakyStartClient(failures: 5)
        let stopped = try await ContainerStartRoute.startForRestartPolicy(
            id: id, hexId: "\(id)-hex", generation: restarted, client: unwanted, delay: .milliseconds(1)
        ) { false }
        #expect(stopped == nil)
        #expect(await unwanted.starts == 1)
    }

    // MARK: helpers

    private func withRoutes(
        _ register: (Application) throws -> Void, broadcaster: EventBroadcaster = EventBroadcaster(), _ body: (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try register(app)
            try await body(app)
        }
    }
}

private func snapshot(
    _ id: String, joining pod: String? = nil, labels: [String: String] = [:], status: RuntimeStatus = .stopped
) -> ContainerSnapshot {
    var snapshot = makeProcessSnapshot(nativeId: id, executable: "/bin/sh", arguments: [], status: status)
    snapshot.configuration.networkContainer = pod
    snapshot.configuration.labels = labels
    snapshot.startedDate = status == .stopped ? nil : Date(timeIntervalSinceNow: -30)
    return snapshot
}

private actor ReferredNetworkClient: ClientNetworkProtocol {
    private let referring: [String: [String]]
    private(set) var deleted: [String] = []
    init(referring: [String: [String]]) { self.referring = referring }

    func list(filters: String?, logger: Logger) async throws -> [RESTNetworkSummary] { ["used", "free"].map(summary) }
    func getNetwork(id: String, logger: Logger) async throws -> RESTNetworkSummary? { summary(id) }
    func delete(id: String, logger: Logger) async throws { deleted.append(id) }
    func referringContainers(network: String) async throws -> [String] { referring[network] ?? [] }
    func create(name: String, labels: [String: String], ipv4Subnet: String?, mode: NetworkMode, logger: Logger) async throws -> RESTNetworkCreate {
        RESTNetworkCreate(Id: name, Warning: "")
    }
    private nonisolated func summary(_ name: String) -> RESTNetworkSummary {
        RESTNetworkSummary(
            Name: name, Id: name, Created: "", Scope: "local", Driver: "nat",
            EnableIPv4: true, EnableIPv6: false, Internal: false, Attachable: false, Ingress: false,
            IPAM: NetworkIPAM(Driver: "", Config: []), Options: [:], Containers: nil,
            ConfigFrom: nil, Labels: [:], Subnet: nil, Gateway: nil)
    }
}

private actor Flag {
    private(set) var value = false
    func set() { value = true }
}

/// Fails to start `failures` times as if the joined container were down.
private actor FlakyStartClient: ClientContainerProtocol {
    private var failures: Int
    private(set) var starts = 0
    init(failures: Int) { self.failures = failures }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { nil }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        starts += 1
        if failures > 0 {
            failures -= 1
            throw ClientContainerError.networkContainerNotRunning(name: "pod", state: "exited")
        }
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

/// Containers by native id; records lifecycle calls that change them.
private actor NetworkContainerClient: ClientContainerProtocol {
    private var containers: [ContainerSnapshot]
    private(set) var calls: [String] = []

    init(_ containers: [ContainerSnapshot]) {
        self.containers = containers
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { containers }
    func getContainer(id: String) async throws -> ContainerSnapshot? { containers.first { $0.id == id } }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws { calls.append("start \(id)") }
    func stop(id: String, signal: String?, timeout: Int?) async throws { calls.append("stop \(id)") }
    func restart(id: String, signal: String?, timeout: Int?) async throws { calls.append("restart \(id)") }
    func kill(id: String, signal: String?) async throws { calls.append("kill \(id)") }
    func delete(id: String) async throws {
        calls.append("delete \(id)")
        containers.removeAll { $0.id == id }
    }
    func pause(id: String) async throws {
        guard let container = try await getContainer(id: id) else { throw ClientContainerError.notFound(id: id) }
        try ClientContainerService.checkPausable(container, pause: true)
        calls.append("pause \(id)")
    }
    /// As `ClientContainerService.rename`: container won't rebuild a container others share the network of.
    func rename(id: String, newName: String) async throws -> (container: ContainerSnapshot, hexId: String)? {
        let guests = NetworkContainerMode.guests(of: id, in: containers)
        guard guests.isEmpty else {
            throw ClientContainerError.conflict(
                id: id, reason: "containers \(guests.joined(separator: ", ")) share its network namespace, so container \(id) can't be renamed")
        }
        calls.append("rename \(id)")
        return nil
    }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

extension PreStartInjectionStore {
    /// A create that succeeded with these options.
    func rememberCreateOptions(containerId: String, autoRemove: Bool) throws {
        confirm(try claimCreateOptions(containerId: containerId, autoRemove: autoRemove))
    }
}

private actor CreatedGuests {
    private(set) var value: [String] = []
    func add(_ id: String, pod: String?) { value.append("\(id) in \(pod ?? "-")") }
}
