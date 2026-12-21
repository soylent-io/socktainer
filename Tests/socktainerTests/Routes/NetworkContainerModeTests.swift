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
        #expect(NetworkContainerMode.networkMode(of: snapshot("g", joining: "pod", labels: [NetworkContainerMode.label: "abc"])) == "container:abc")
        // Created by container itself: its native id.
        #expect(NetworkContainerMode.networkMode(of: snapshot("g", joining: "pod")) == "container:pod")
        // No networks and no pod: created with `--network none`.
        #expect(NetworkContainerMode.networkMode(of: snapshot("plain")) == "none")
        #expect(NetworkContainerMode.isNone(snapshot("plain")))
        #expect(!NetworkContainerMode.isNone(snapshot("g", joining: "pod")))
        let attached = try makeContainerSnapshot(nativeId: "n", ip: "192.168.64.9", network: "mynet", labels: [:], status: .running)
        #expect(NetworkContainerMode.networkMode(of: attached) == "mynet")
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
        // A delete container refuses while others share the network.
        let deleteRefusal = ContainerizationError(.invalidState, message: "container pod can not be deleted: containers guest share its network")
        #expect(ClientContainerService.refusal(deleteRefusal, code: .invalidState) == deleteRefusal.message)
    }

    @Test("a running container others share the network of isn't stopped to be removed")
    func deleteRunningPod() async throws {
        let client = NetworkContainerClient([
            snapshot("pod", status: .running), snapshot("guest-b", joining: "pod"), snapshot("guest-a", joining: "pod"), snapshot("other"),
        ])
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/pod?force=true") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot remove container \\\"pod\\\": containers guest-a, guest-b share its network namespace"))
            }
        }
        #expect(await client.calls.isEmpty)
    }

    @Test("container's refusal to remove a container others share the network of is a 409")
    func deleteStoppedPod() async throws {
        let client = NetworkContainerClient([snapshot("pod"), snapshot("guest", joining: "pod")])
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/pod") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot remove container \\\"pod\\\": container pod can not be deleted"))
            }
        }
        #expect(await client.calls.isEmpty)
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

    @Test(
        "an --rm container others share the network of is cleaned up once container removes it",
        arguments: [
            [AutoRemoveGuestProbe.State.present(stopped: true, guests: true), .unknown, .present(stopped: true, guests: true), .gone],
            // Still running until container handles the exit: not a new run.
            [.present(stopped: false, guests: true), .present(stopped: false, guests: true), .gone],
            // Probes that fail don't decide anything.
            [.unknown, .unknown, .present(stopped: true, guests: true), .gone],
            [.unknown, .present(stopped: true, guests: false)],
            // Listed without guests for a moment while container removes it.
            [.present(stopped: true, guests: true), .present(stopped: true, guests: true), .present(stopped: true, guests: false), .gone],
        ])
    func autoRemoveKeptForGuests(states: [AutoRemoveGuestProbe.State]) async throws {
        let id = "rm-pod-\(UUID().uuidString)"
        let probe = StateProbe(states)
        let removed = Flag()
        await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: [:])
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil, broadcaster: nil,
            removeVolumes: { _ in await removed.set() }, state: { _, _ in await probe.next() }, pollInterval: .milliseconds(10))
        #expect(try await pollUntil(timeoutSeconds: 30) { await ContainerInfoCache.shared.get(id: id) == nil })
        #expect(await removed.value)
        #expect(await probe.remaining == 0)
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

    @Test("prune counts an --rm pod container removed with its last guest as removed")
    func prunePodGoneWithGuest() async throws {
        try await ClientContainerService.deleteForPrune(afterGuest: true) {
            throw ContainerizationError(.notFound, message: "container not found")
        }
        await #expect(throws: ContainerizationError.self) {
            try await ClientContainerService.deleteForPrune(afterGuest: false) {
                throw ContainerizationError(.notFound, message: "container not found")
            }
        }
    }

    @Test("prune cleans up an --rm pod container removed with a guest it deleted, unless it deleted the pod too")
    func prunePodNotCandidate() async throws {
        let seed = "rm-pod-\(UUID().uuidString.prefix(8).lowercased())"
        let pod = snapshot(seed)
        let hexId = DockerContainerID.hexId(for: pod)
        let guest = snapshot("g-\(seed)", joining: seed)
        let snapshots = [guest.id: guest, pod.id: pod]
        let client = StaticSnapshotClientMock(snapshot: nil)

        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: pod.id, image: "alpine", labels: [:])
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: pod.id)
        await ContainerPruneRoute.cleanUpPodsRemovedWithGuests(
            deleted: [guest.id, pod.id], snapshots: snapshots, client: client, dnsServer: nil, broadcaster: nil)
        #expect(await ContainerInfoCache.shared.get(id: hexId) != nil, "prune deleted the pod itself")

        await ContainerPruneRoute.cleanUpPodsRemovedWithGuests(
            deleted: [guest.id], snapshots: snapshots, client: client, dnsServer: nil, broadcaster: nil)
        #expect(await ContainerInfoCache.shared.get(id: hexId) == nil)
        #expect(await !ContainerInfoCache.shared.consumeAutoRemove(id: hexId))
    }

    @Test("an --rm pod renamed while kept for its guests is found by its Docker id, not cleaned up")
    func autoRemoveProbeFollowsRename() {
        let seed = "rm-pod-\(UUID().uuidString.prefix(8).lowercased())"
        let pod = snapshot(seed, labels: [DockerContainerID.idSeedLabel: seed])
        let hexId = DockerContainerID.hexId(for: pod)
        let renamed = snapshot("\(seed)-2", labels: [DockerContainerID.idSeedLabel: seed])
        let guest = snapshot("g-\(seed)", joining: "\(seed)-2")
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: [renamed, guest]) == .present(stopped: true, guests: true))
        // A new container under the old name is not it.
        let newcomer = snapshot(seed, labels: [DockerContainerID.idSeedLabel: "other-\(seed)"])
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: [newcomer]) == .replaced)
        #expect(AutoRemoveGuestProbe.state(seed, hexId: hexId, in: []) == .gone)
    }

    @Test("an --rm container kept for guests that stay stopped is polled less and less often")
    func autoRemoveKeptPollsBackOff() async throws {
        let id = "rm-pod-\(UUID().uuidString)"
        let probes = CallCounter()
        let removed = Flag()
        await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: [:])
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil, broadcaster: nil,
            removeVolumes: { _ in },
            state: { _, _ in
                await probes.increment()
                return await removed.value ? .gone : .present(stopped: true, guests: true)
            },
            pollInterval: .milliseconds(10), maxPollInterval: .milliseconds(80))
        try await Task.sleep(for: .seconds(1))
        // About 100 probes at a steady 10 ms; backing off to 80 ms leaves fewer than 25.
        #expect(await probes.value < 25)
        await removed.set()
        #expect(try await pollUntil(timeoutSeconds: 30) { await ContainerInfoCache.shared.get(id: id) == nil })
    }

    @Test("an --rm container that runs again before it is seen stopped gets its mark back")
    func autoRemoveRunsAgainUnseen() async throws {
        let id = "rm-pod-\(UUID().uuidString)"
        let probe = StateProbe(Array(repeating: .present(stopped: false, guests: true), count: 4))
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil, broadcaster: nil,
            removeVolumes: { _ in }, state: { _, _ in await probe.next() }, pollInterval: .milliseconds(10), leftAfter: 3)
        #expect(try await pollUntil(timeoutSeconds: 30) { await ContainerInfoCache.shared.consumeAutoRemove(id: id) })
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
            removeVolumes: { _ in }, state: { _, _ in .replaced })
        #expect(dnsServer.listEntries()[id] == nil)
        #expect(dnsServer.listEntries()["alias-\(id)"] != nil, "the new one's")
        #expect(ConnectedNetworkAliases.shared.owner(nativeId: id) == "10.0.0.10")
        ConnectedNetworkAliases.shared.forget(nativeId: id)
    }

    @Test("an --rm container kept for its guests drops its DNS names at once")
    func autoRemoveKeptDropsNames() async throws {
        let id = "rm-pod-\(UUID().uuidString.lowercased())"
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: id, ip: "10.0.0.9")
        #expect(dnsServer.listEntries()[id] != nil)
        _ = ConnectedNetworkAliases.shared.set(nativeId: id, network: "n", aliases: ["db"])
        await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: [:], ip: "10.0.0.9")
        let removed = Flag()
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: dnsServer, broadcaster: nil,
            removeVolumes: { _ in }, state: { _, _ in await removed.value ? .gone : .present(stopped: true, guests: true) },
            pollInterval: .milliseconds(10))
        #expect(dnsServer.listEntries()[id] == nil)
        #expect(ConnectedNetworkAliases.shared.all(nativeId: id) == ["db"], "kept for a next run")
        #expect(await ContainerInfoCache.shared.get(id: id) != nil, "the rest waits for container to remove it")
        // Another container gets its address and name; removing this one later leaves those.
        dnsServer.register(hostname: id, ip: "10.0.0.9")
        await removed.set()
        #expect(try await pollUntil(timeoutSeconds: 30) { await ContainerInfoCache.shared.get(id: id) == nil })
        #expect(dnsServer.listEntries()[id] != nil)
        #expect(ConnectedNetworkAliases.shared.all(nativeId: id).isEmpty)
    }

    @Test(
        "an --rm container kept for its guests that runs again, or is left, keeps its mark",
        arguments: [AutoRemoveGuestProbe.State.present(stopped: false, guests: true), .present(stopped: true, guests: false)])
    func autoRemoveKeptThenRunning(state: AutoRemoveGuestProbe.State) async throws {
        let id = "rm-pod-\(UUID().uuidString)"
        let probe = StateProbe([.present(stopped: true, guests: true), .present(stopped: true, guests: true), state, state, state])
        let removed = Flag()
        await ContainerInfoCache.shared.set(hexId: id, nativeId: id, image: "alpine", labels: [:])
        await ContainerAutoRemoveCleanup.perform(
            hexId: id, nativeId: id, fallbackImage: "alpine", fallbackLabels: [:], dnsServer: nil, broadcaster: nil,
            removeVolumes: { _ in await removed.set() }, state: { _, _ in await probe.next() }, pollInterval: .milliseconds(10),
            leftAfter: 3)
        #expect(try await pollUntil(timeoutSeconds: 30) { await ContainerInfoCache.shared.consumeAutoRemove(id: id) })
        #expect(await removed.value == false)
        #expect(await ContainerInfoCache.shared.get(id: id) != nil)
        await ContainerInfoCache.shared.remove(id: id)
    }

    @Test("removing the last guest of an --rm container that container removes with it cleans that one up")
    func deleteLastGuestOfAutoRemovePod() async throws {
        let pod = snapshot("rm-pod-\(UUID().uuidString)")
        let client = NetworkContainerClient([pod, snapshot("guest", joining: pod.id)], reapsPod: true)
        let broadcaster = EventBroadcaster()
        // Marked under the name it was created with, before a rename.
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: pod), nativeId: "created-as-\(pod.id)")
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }, broadcaster: broadcaster) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/guest") { res async in
                #expect(res.status == .noContent)
            }
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: pod), action: "destroy", within: 60))
        #expect(await ContainerInfoCache.shared.consumeAutoRemove(id: DockerContainerID.hexId(for: pod)) == false)
    }

    @Test("an --rm container that never ran is cleaned up with its last guest without its in-memory mark")
    func deleteLastGuestOfRecordedAutoRemovePod() async throws {
        let pod = snapshot("rm-pod-\(UUID().uuidString)")
        let client = NetworkContainerClient([pod, snapshot("guest", joining: pod.id)], reapsPod: true)
        let broadcaster = EventBroadcaster()
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: pod.id, autoRemove: true)
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }, broadcaster: broadcaster) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/guest") { res async in
                #expect(res.status == .noContent)
            }
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: pod), action: "destroy", within: 60))
        #expect(await PreStartInjectionStore.shared.createOptions(containerId: pod.id).autoRemove == false)
    }

    @Test("an --rm guest that failed to start is removed with the --rm container that goes with it")
    func failedStartOfLastGuest() async throws {
        let pod = snapshot("rm-pod-\(UUID().uuidString)")
        let guest = snapshot("guest-\(UUID().uuidString)", joining: pod.id)
        let client = NetworkContainerClient([pod, guest], reapsPod: true)
        let broadcaster = EventBroadcaster()
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: pod), nativeId: pod.id)
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: guest), nativeId: guest.id)
        try await withRoutes({ _ in }, broadcaster: broadcaster) { app in
            let req = Request(application: app, on: app.eventLoopGroup.next())
            await ContainerStartRoute.handleFailedStart(
                container: guest, codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: guest.id), client: client, req: req)
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: guest), action: "destroy", within: 60))
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: pod), action: "destroy", within: 60))
        await ContainerExitCodeStore.shared.remove(id: guest.id)
    }

    @Test("the last guest of an --rm container can't be rebuilt: container would remove that one with it")
    func autoRemovedPod() async {
        let pod = snapshot("pod")
        let guest = snapshot("g1", joining: "pod")
        let all = [pod, guest]
        #expect(await ClientContainerService.autoRemovedPod(with: guest, in: all) { _ in true } == "pod")
        #expect(await ClientContainerService.autoRemovedPod(with: guest, in: all) { _ in false } == nil)
        #expect(await ClientContainerService.autoRemovedPod(with: guest, in: all + [snapshot("g2", joining: "pod")]) { _ in true } == nil)
        // One running may exit before the guest is deleted.
        for status in [RuntimeStatus.running, .paused] {
            #expect(await ClientContainerService.autoRemovedPod(with: guest, in: [snapshot("pod", status: status), guest]) { _ in true } == "pod")
        }
        #expect(await ClientContainerService.autoRemovedPod(with: pod, in: all) { _ in true } == nil)
    }

    @Test("an --rm container that ran is left to its exit observer, though its recorded option says --rm")
    func ranPodLeftToObserver() async throws {
        let pod = snapshot("rm-pod-\(UUID().uuidString)", status: .running)
        let client = NetworkContainerClient([pod, snapshot("guest", joining: pod.id)], reapsPod: true)
        let broadcaster = EventBroadcaster()
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: pod.id, autoRemove: true)
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }, broadcaster: broadcaster) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/guest") { res async in
                #expect(res.status == .noContent)
            }
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: pod), action: "destroy", within: 60) == false)
        try await PreStartInjectionStore.shared.clear(containerId: pod.id)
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
        #expect(AutoRemoveGuestProbe.state("pod", hexId: hexId, in: [pod, snapshot("g", joining: "pod")]) == .present(stopped: true, guests: true))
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

    @Test("removing the last guest of an --rm container leaves a new one under its name alone")
    func deleteLastGuestNameReused() async throws {
        let pod = snapshot("rm-pod-\(UUID().uuidString)")
        let reused = snapshot(pod.id, labels: [DockerContainerID.idSeedLabel: "new"])
        let client = NetworkContainerClient([pod, snapshot("guest", joining: pod.id)], reapsPod: true, replacement: reused)
        let broadcaster = EventBroadcaster()
        try await PreStartInjectionStore.shared.rememberCreateOptions(containerId: pod.id, autoRemove: true)
        await ContainerInfoCache.shared.markAutoRemove(hexId: DockerContainerID.hexId(for: pod), nativeId: pod.id)
        try await withRoutes({ try $0.register(collection: ContainerDeleteRoute(client: client)) }, broadcaster: broadcaster) { app in
            try await app.testing().test(.DELETE, "/v1.51/containers/guest") { res async in
                #expect(res.status == .noContent)
            }
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: pod), action: "destroy", within: 60))
        #expect(await PreStartInjectionStore.shared.createOptions(containerId: pod.id).autoRemove, "the new one's record")
        try await PreStartInjectionStore.shared.clear(containerId: pod.id)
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

private actor StateProbe {
    private var states: [AutoRemoveGuestProbe.State]
    init(_ states: [AutoRemoveGuestProbe.State]) { self.states = states }
    var remaining: Int { states.count }
    func next() -> AutoRemoveGuestProbe.State { states.isEmpty ? .gone : states.removeFirst() }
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
    /// container removes an `--rm` pod with its last guest.
    private let reapsPod: Bool
    private(set) var calls: [String] = []

    /// Created under the reaped pod's name right after.
    private let replacement: ContainerSnapshot?

    init(_ containers: [ContainerSnapshot], reapsPod: Bool = false, replacement: ContainerSnapshot? = nil) {
        self.containers = containers
        self.reapsPod = reapsPod
        self.replacement = replacement
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { containers }
    func getContainer(id: String) async throws -> ContainerSnapshot? { containers.first { $0.id == id } }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws { calls.append("start \(id)") }
    func stop(id: String, signal: String?, timeout: Int?) async throws { calls.append("stop \(id)") }
    func restart(id: String, signal: String?, timeout: Int?) async throws { calls.append("restart \(id)") }
    func kill(id: String, signal: String?) async throws { calls.append("kill \(id)") }
    /// container refuses to delete a container others share the network of.
    func delete(id: String) async throws {
        let guests = containers.filter { $0.configuration.networkContainer == id }.map(\.id)
        guard guests.isEmpty else {
            throw ClientContainerError.conflict(
                id: id, reason: "container \(id) can not be deleted: containers \(guests.joined(separator: ", ")) share its network")
        }
        calls.append("delete \(id)")
        let pod = containers.first { $0.id == id }?.configuration.networkContainer
        containers.removeAll { $0.id == id }
        if reapsPod, let pod, NetworkContainerMode.guests(of: pod, in: containers).isEmpty {
            containers.removeAll { $0.id == pod }
            if let replacement { containers.append(replacement) }
        }
    }
    func pause(id: String) async throws {
        guard let container = try await getContainer(id: id) else { throw ClientContainerError.notFound(id: id) }
        try ClientContainerService.checkPausable(container, pause: true)
        calls.append("pause \(id)")
    }
    /// As `ClientContainerService.rename`: container won't rebuild a container others share the network of.
    func rename(id: String, newName: String) async throws {
        let guests = NetworkContainerMode.guests(of: id, in: containers)
        guard guests.isEmpty else {
            throw ClientContainerError.conflict(
                id: id, reason: "containers \(guests.joined(separator: ", ")) share its network namespace, so container \(id) can't be renamed")
        }
        calls.append("rename \(id)")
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
