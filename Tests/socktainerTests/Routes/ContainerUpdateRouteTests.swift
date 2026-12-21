import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

private actor SetMemoryCalls {
    private(set) var bytes: [UInt64] = []
    func record(_ value: UInt64) { bytes.append(value) }
}

private struct UpdateMock: ClientContainerProtocol {
    let snapshot: ContainerSnapshot
    var setMemoryError: (any Error & Sendable)? = nil
    /// What getContainer returns once setMemory ran: a run that started meanwhile.
    var afterSetMemory: ContainerSnapshot? = nil
    let setMemoryCalls = SetMemoryCalls()

    func setMemory(id: String, bytes: UInt64) async throws {
        if let setMemoryError { throw setMemoryError }
        #expect(id == snapshot.id)
        await setMemoryCalls.record(bytes)
    }
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        guard id == snapshot.id else { return nil }
        if let afterSetMemory, await !setMemoryCalls.bytes.isEmpty { return afterSetMemory }
        return snapshot
    }
    func enforceContainerRunning(container: ContainerSnapshot) throws {
        if container.status == .paused { throw ClientContainerError.paused(id: container.id) }
        guard container.status == .running else { throw ClientContainerError.notRunning(id: container.id) }
    }
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}

private struct UpdateResponseBody: Vapor.Content { let Warnings: [String] }
private struct UpdateErrorBody: Vapor.Content { let reason: String }

private let startMemory: UInt64 = 1 << 30
private let mib: Int64 = 1 << 20
private let always = RestartPolicy(Name: "always", MaximumRetryCount: nil)

private func makeSnapshot(id: String, labels: [String: String] = [:], status: RuntimeStatus = .running) -> ContainerSnapshot {
    let proc = ProcessConfiguration(
        executable: "/bin/sh", arguments: [], environment: [],
        workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
    )
    let img = ImageDescription(
        reference: "alpine:latest",
        descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0)
    )
    var config = ContainerConfiguration(id: id, image: img, process: proc)
    config.labels = labels
    config.resources.memoryInBytes = startMemory
    return ContainerSnapshot(
        configuration: config, status: status, networks: [], startedDate: status.isActive ? Date(timeIntervalSinceNow: -30) : nil)
}

private func withUpdateApp(_ snapshot: ContainerSnapshot, run: (Application) async throws -> Void) async throws {
    try await withUpdateApp(UpdateMock(snapshot: snapshot), run: run)
}

private func withUpdateApp(_ mock: UpdateMock, run: (Application) async throws -> Void) async throws {
    try await withApp(configure: { _ in }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.middleware.use(ErrorMiddleware.default(environment: app.environment))
        try app.register(collection: ContainerUpdateRoute(client: mock))
        try await run(app)
    }
}

@Suite("ContainerUpdateRoute", .serialized)
struct ContainerUpdateRouteTests {

    @Test("updating the restart policy stores an override and answers the Moby shape")
    func updateRestartPolicy() async throws {
        let id = "update-ctr-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        try await withUpdateApp(snapshot) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(["RestartPolicy": RestartPolicy(Name: "no", MaximumRetryCount: 0)])
                }
            ) { res async throws in
                #expect(res.status == .ok)
                let body = try res.content.decode(UpdateResponseBody.self)
                #expect(body.Warnings.isEmpty)
            }
        }
        let stored = await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: snapshot))
        #expect(stored?.Name == "no")
        await RestartPolicyOverrideStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
    }

    @Test("an instance with its own state directory refuses a restart policy")
    func privateInstanceRefusesPolicy() async throws {
        let id = "update-private-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        try await withUpdateApp(snapshot) { app in
            app.storage[StateDirectoryKey.self] = URL(fileURLWithPath: "/tmp/skt-private-state")
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(["RestartPolicy": RestartPolicy(Name: "always", MaximumRetryCount: nil)])
                }
            ) { res async throws in
                #expect(res.status == .badRequest)
                let body = try res.content.decode(UpdateErrorBody.self)
                #expect(body.reason.contains("--state-dir"))
            }
        }
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: snapshot)) == nil)
    }

    @Test("the override wins over the create-time label; a recreated instance gets a fresh key")
    func overridePrecedence() async throws {
        let labels = [RestartPolicyManager.label: #"{"Name":"always"}"#]
        let firstInstance = DockerContainerID.hexId(nativeId: "web", createdAt: Date(timeIntervalSince1970: 1_000))
        let recreatedInstance = DockerContainerID.hexId(nativeId: "web", createdAt: Date(timeIntervalSince1970: 2_000))

        let fromLabel = await RestartPolicyManager.effectivePolicy(hexId: firstInstance, labels: labels)
        #expect(fromLabel?.Name == "always")

        await RestartPolicyOverrideStore.shared.set(id: firstInstance, policy: RestartPolicy(Name: "no", MaximumRetryCount: nil))
        let overridden = await RestartPolicyManager.effectivePolicy(hexId: firstInstance, labels: labels)
        #expect(overridden?.Name == "no")

        let recreated = await RestartPolicyManager.effectivePolicy(hexId: recreatedInstance, labels: labels)
        #expect(recreated?.Name == "always")

        await RestartPolicyOverrideStore.shared.remove(id: firstInstance)
        let restored = await RestartPolicyManager.effectivePolicy(hexId: firstInstance, labels: labels)
        #expect(restored?.Name == "always")
    }

    @Test("an invalid policy name is rejected with 400")
    func invalidPolicyName() async throws {
        let id = "update-bad-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        try await withUpdateApp(snapshot) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(["RestartPolicy": RestartPolicy(Name: "sometimes", MaximumRetryCount: nil)])
                }
            ) { res async throws in
                #expect(res.status == .badRequest)
                let body = try res.content.decode(UpdateErrorBody.self)
                #expect(body.reason.contains("unknown policy"))
            }
        }
        let stored = await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: snapshot))
        #expect(stored == nil)
    }

    @Test("resource-only updates are rejected: VM resources are fixed at create time")
    func resourceOnlyUpdateRejected() async throws {
        let id = "update-res-\(UUID().uuidString.prefix(8))"
        try await withUpdateApp(makeSnapshot(id: id)) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(["NanoCpus": Int64(1_000_000_000)])
                }
            ) { res async throws in
                #expect(res.status == .badRequest)
                let body = try res.content.decode(UpdateErrorBody.self)
                #expect(body.reason.contains("NanoCpus"))
                #expect(body.reason.contains("fixed at create time"))
            }
        }
    }

    @Test("an explicit PidsLimit of 0 (unlimited) counts as a resource request, not an empty update")
    func pidsLimitZeroIsARequest() async throws {
        let id = "update-pids-\(UUID().uuidString.prefix(8))"
        try await withUpdateApp(makeSnapshot(id: id)) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(["PidsLimit": Int64(0)])
                }
            ) { res async throws in
                #expect(res.status == .badRequest)
                let body = try res.content.decode(UpdateErrorBody.self)
                #expect(body.reason.contains("PidsLimit"))
            }
        }
    }

    @Test("a policy update alongside resource fields succeeds with a warning")
    func policyWithResourcesWarns() async throws {
        let id = "update-warn-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        struct Payload: Vapor.Content {
            let RestartPolicy: RestartPolicy
            let NanoCpus: Int64
        }
        try await withUpdateApp(snapshot) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    try req.content.encode(Payload(RestartPolicy: RestartPolicy(Name: "on-failure", MaximumRetryCount: 3), NanoCpus: 1_000_000_000))
                }
            ) { res async throws in
                #expect(res.status == .ok)
                let body = try res.content.decode(UpdateResponseBody.self)
                #expect(body.Warnings.count == 1)
                #expect(body.Warnings[0].contains("NanoCpus"))
            }
        }
        let stored = await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: snapshot))
        #expect(stored?.Name == "on-failure")
        #expect(stored?.MaximumRetryCount == 3)
        await RestartPolicyOverrideStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
    }

    @Test("a policy or memory update emits a container 'update' event with the canonical hex id", arguments: [false, true])
    func updateEmitsEvent(memory: Bool) async throws {
        let id = "update-evt-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        let broadcaster = EventBroadcaster()
        let stream = await broadcaster.stream()
        let captureTask = Task<DockerEvent?, Never> {
            for await event in stream where event.Action == "update" { return event }
            return nil
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerUpdateRoute(client: UpdateMock(snapshot: snapshot)))

            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in
                    if memory {
                        try req.content.encode(["Memory": 512 * mib])
                    } else {
                        try req.content.encode(["RestartPolicy": RestartPolicy(Name: "no", MaximumRetryCount: nil)])
                    }
                }
            ) { res async in
                #expect(res.status == .ok)
            }
        }

        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            captureTask.cancel()
        }
        let event = await captureTask.value
        timeoutTask.cancel()

        #expect(event?.Type == "container")
        #expect(event?.Actor.ID == DockerContainerID.hexId(for: snapshot))
        #expect(event?.Actor.Attributes["name"] == id)
        await RestartPolicyOverrideStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
        await MemoryLimitStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
    }

    @Test("overrides survive a store reload from disk")
    func overridePersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("override-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = "update-persist-\(UUID().uuidString.prefix(8))"

        let store = RestartPolicyOverrideStore()
        try await store.configure(storageDirectory: dir)
        await store.set(id: id, policy: RestartPolicy(Name: "unless-stopped", MaximumRetryCount: nil))

        let reloadedStore = RestartPolicyOverrideStore()
        try await reloadedStore.configure(storageDirectory: dir)

        let reloaded = await reloadedStore.get(id: id)
        #expect(reloaded?.Name == "unless-stopped")
    }

    @Test("updating an unknown container answers 404")
    func unknownContainer() async throws {
        try await withUpdateApp(makeSnapshot(id: "exists")) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/ghost/update",
                beforeRequest: { req in
                    try req.content.encode(["RestartPolicy": RestartPolicy(Name: "no", MaximumRetryCount: nil)])
                }
            ) { res async throws in
                #expect(res.status == .notFound)
            }
        }
    }

    // MARK: - Memory

    private struct MemoryPayload: Vapor.Content {
        var RestartPolicy: RestartPolicy? = nil
        var Memory: Int64? = nil
        var MemorySwap: Int64? = nil
        var NanoCpus: Int64? = nil
    }

    /// Posts `payload` and returns the status, the warnings or error reason, and the setMemory calls.
    private func postUpdate(
        _ payload: MemoryPayload, status: RuntimeStatus = .running, setMemoryError: (any Error & Sendable)? = nil
    ) async throws -> (status: HTTPStatus, text: [String], calls: [UInt64], snapshot: ContainerSnapshot) {
        let id = "update-mem-\(UUID().uuidString.prefix(8))"
        let mock = UpdateMock(snapshot: makeSnapshot(id: id, status: status), setMemoryError: setMemoryError)
        var result: (HTTPStatus, [String]) = (.internalServerError, [])
        try await withUpdateApp(mock) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in try req.content.encode(payload) }
            ) { res async throws in
                let text =
                    res.status == .ok
                    ? try res.content.decode(UpdateResponseBody.self).Warnings : [try res.content.decode(UpdateErrorBody.self).reason]
                result = (res.status, text)
            }
        }
        return (result.0, result.1, await mock.setMemoryCalls.bytes, mock.snapshot)
    }

    private func cleanUp(_ snapshot: ContainerSnapshot) async {
        await RestartPolicyOverrideStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
        await MemoryLimitStore.shared.remove(id: DockerContainerID.hexId(for: snapshot))
    }

    @Test("Memory alone sets a running container's limit, up to its start size", arguments: [512 * mib, Int64(startMemory)] as [Int64])
    func memoryOnly(memory: Int64) async throws {
        let r = try await postUpdate(MemoryPayload(Memory: memory, MemorySwap: 0))
        #expect(r.status == .ok)
        #expect(r.text.isEmpty)
        #expect(r.calls == [UInt64(memory)])
        #expect(await MemoryLimitStore.shared.limit(hexId: DockerContainerID.hexId(for: r.snapshot), for: r.snapshot) == UInt64(memory))
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot)) == nil)
        await cleanUp(r.snapshot)
    }

    @Test("Memory and RestartPolicy are both applied")
    func memoryWithPolicy() async throws {
        let r = try await postUpdate(MemoryPayload(RestartPolicy: always, Memory: 512 * mib))
        #expect(r.status == .ok)
        #expect(r.calls == [UInt64(512 * mib)])
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot))?.Name == "always")
        await cleanUp(r.snapshot)
    }

    @Test("Memory next to fixed fields applies, with a warning for the rest")
    func memoryWithFixedFields() async throws {
        let r = try await postUpdate(MemoryPayload(Memory: 512 * mib, NanoCpus: 1_000_000_000))
        #expect(r.status == .ok)
        #expect(r.text.count == 1)
        #expect(r.text.first?.contains("NanoCpus") == true)
        #expect(r.calls.count == 1)
        await cleanUp(r.snapshot)
    }

    @Test("Memory above the start size is 400 naming both sizes")
    func memoryAboveStartSize() async throws {
        let r = try await postUpdate(MemoryPayload(RestartPolicy: always, Memory: 2048 * mib))
        #expect(r.status == .badRequest)
        #expect(r.text.first?.contains("\(2048 * mib)") == true)
        #expect(r.text.first?.contains("\(startMemory)") == true)
        #expect(r.calls.isEmpty)
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot)) == nil)
    }

    @Test("Memory below 6 MiB is moby's 400", arguments: [1, 6 * 1024 * 1024 - 1, -1] as [Int64])
    func memoryBelowMobyMinimum(memory: Int64) async throws {
        let r = try await postUpdate(MemoryPayload(Memory: memory))
        #expect(r.status == .badRequest)
        #expect(r.text == ["Minimum memory limit allowed is 6MB"])
        #expect(r.calls.isEmpty)
    }

    @Test("Memory below container's 200 MiB floor is 400")
    func memoryBelowContainerMinimum() async throws {
        let r = try await postUpdate(MemoryPayload(Memory: 100 * mib))
        #expect(r.status == .badRequest)
        #expect(r.text.first?.contains("200 MiB") == true)
        #expect(r.calls.isEmpty)
    }

    @Test("Memory on a container that is not running is 409 and applies nothing", arguments: [RuntimeStatus.stopped, .paused])
    func memoryNotRunning(status: RuntimeStatus) async throws {
        let r = try await postUpdate(
            MemoryPayload(RestartPolicy: always, Memory: 512 * mib), status: status)
        #expect(r.status == .conflict)
        #expect(r.text.first?.contains("Cannot update container") == true)
        #expect(r.calls.isEmpty)
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot)) == nil)
    }

    @Test("MemorySwap below Memory is moby's 400")
    func swapBelowMemory() async throws {
        let r = try await postUpdate(MemoryPayload(Memory: 512 * mib, MemorySwap: 256 * mib))
        #expect(r.status == .badRequest)
        #expect(r.text == ["Minimum memoryswap limit should be larger than memory limit, see usage"])
        #expect(r.calls.isEmpty)
    }

    @Test("MemorySwap next to Memory: a swap limit is ignored with a warning; none or unlimited silently", arguments: [(1024 * mib, 1), (512 * mib, 0), (-1, 0)] as [(Int64, Int)])
    func swapNextToMemory(swap: Int64, warnings: Int) async throws {
        let r = try await postUpdate(MemoryPayload(Memory: 512 * mib, MemorySwap: swap))
        #expect(r.status == .ok)
        #expect(r.text.count == warnings)
        #expect(r.text.allSatisfy { $0.contains("MemorySwap") })
        #expect(r.calls.count == 1)
        await cleanUp(r.snapshot)
    }

    @Test("MemorySwap alone stays fixed at create")
    func swapAlone() async throws {
        let r = try await postUpdate(MemoryPayload(MemorySwap: 1024 * mib))
        #expect(r.status == .badRequest)
        #expect(r.text.first?.contains("MemorySwap") == true)
        #expect(r.calls.isEmpty)
    }

    @Test("setMemory failures map to 409, 404 and 500 and store nothing")
    func setMemoryFailures() async throws {
        let cases: [(any Error & Sendable, HTTPStatus)] = [
            (ClientContainerError.notRunning(id: "x"), .conflict),
            (ClientContainerError.notFound(id: "x"), .notFound),
            (ClientContainerError.conflict(id: "x", reason: "shared"), .conflict),
            (ContainerizationError(.internalError, message: "boom"), .internalServerError),
        ]
        for (error, expected) in cases {
            let r = try await postUpdate(
                MemoryPayload(RestartPolicy: always, Memory: 512 * mib), setMemoryError: error)
            #expect(r.status == expected)
            #expect(await MemoryLimitStore.shared.limit(hexId: DockerContainerID.hexId(for: r.snapshot), for: r.snapshot) == nil)
            #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot)) == nil)
        }
    }

    @Test("A failed setMemory drops an earlier record unless the shared VM refused it", arguments: [false, true])
    func failureDropsUnknownLimit(refused: Bool) async throws {
        let id = "update-mem-fail-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        let hexId = DockerContainerID.hexId(for: snapshot)
        await MemoryLimitStore.shared.set(UInt64(512 * mib), hexId: hexId, startedDate: snapshot.startedDate)
        let error: any Error & Sendable =
            refused ? ClientContainerError.conflict(id: id, reason: "shared") : ClientContainerError.paused(id: id)
        try await withUpdateApp(UpdateMock(snapshot: snapshot, setMemoryError: error)) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in try req.content.encode(MemoryPayload(Memory: 300 * mib)) }
            ) { res async in
                #expect(res.status == .conflict)
            }
        }
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: snapshot) == (refused ? UInt64(512 * mib) : nil))
        await cleanUp(snapshot)
    }

    @Test("Memory equal to the start size on a stopped container is a no-op next to a policy")
    func startSizeWhileStopped() async throws {
        let r = try await postUpdate(MemoryPayload(RestartPolicy: always, Memory: Int64(startMemory)), status: .stopped)
        #expect(r.status == .ok)
        #expect(r.calls.isEmpty)
        #expect(await RestartPolicyOverrideStore.shared.get(id: DockerContainerID.hexId(for: r.snapshot))?.Name == "always")
        await cleanUp(r.snapshot)
    }

    @Test("A limit is not recorded, and an older record dropped, when the run changed after the state check")
    func restartedMeanwhileIsNotRecorded() async throws {
        let id = "update-mem-run-\(UUID().uuidString.prefix(8))"
        let snapshot = makeSnapshot(id: id)
        let restarted = ContainerSnapshot(configuration: snapshot.configuration, status: .running, networks: [], startedDate: Date())
        let hexId = DockerContainerID.hexId(for: snapshot)
        // Recorded by another update of the new run; no longer the limit in force.
        await MemoryLimitStore.shared.set(UInt64(300 * mib), hexId: hexId, startedDate: restarted.startedDate)
        try await withUpdateApp(UpdateMock(snapshot: snapshot, afterSetMemory: restarted)) { app in
            try await app.testing().test(
                .POST, "/v1.51/containers/\(id)/update",
                beforeRequest: { req in try req.content.encode(MemoryPayload(Memory: 512 * mib)) }
            ) { res async in
                #expect(res.status == .ok)
            }
        }
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: restarted) == nil)
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: snapshot) == nil)
        await cleanUp(snapshot)
    }

    @Test("Serialized operations for one container run in order")
    func serializedRunsInOrder() async throws {
        let store = MemoryLimitStore()
        let order = SetMemoryCalls()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        async let first: Void = store.serialized(hexId: "c") {
            startedContinuation.yield()
            for await _ in release { break }
            await order.record(1)
        }
        for await _ in started { break }
        async let second: Void = store.serialized(hexId: "c") { await order.record(2) }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await order.bytes.isEmpty)
        releaseContinuation.yield()
        try await first
        try await second
        #expect(await order.bytes == [1, 2])
    }

    @Test("A setMemory failure maps to the container's state now")
    func setMemoryErrorMapping() {
        let error = ContainerizationError(.internalError, message: "boom")
        let snapshot = makeSnapshot(id: "c")
        func mapped(_ status: RuntimeStatus?) -> String {
            let now = status.map { ContainerSnapshot(configuration: snapshot.configuration, status: $0, networks: []) }
            return "\(ClientContainerService.setMemoryError(error, id: "c", now: now))"
        }
        #expect(mapped(nil) == "\(ClientContainerError.notFound(id: "c"))")
        #expect(mapped(.paused) == "\(ClientContainerError.paused(id: "c"))")
        #expect(mapped(.stopped) == "\(ClientContainerError.notRunning(id: "c"))")
        #expect(mapped(.running) == "\(error)")
        let shared = ContainerizationError(
            .internalError, message: "failed to set the memory of container c",
            cause: ContainerizationError(.unsupported, message: "container c can not have its memory changed: containers g share its network"))
        #expect(
            "\(ClientContainerService.setMemoryError(shared, id: "c", now: snapshot))"
                == "\(ClientContainerError.conflict(id: "c", reason: "container c can not have its memory changed: containers g share its network"))")
    }

    @Test("A stored limit is reported only for its run, and dropped once a later run is seen")
    func storeFollowsTheRun() async throws {
        let running = makeSnapshot(id: "update-mem-store-\(UUID().uuidString.prefix(8))")
        let hexId = DockerContainerID.hexId(for: running)
        let bytes = UInt64(512 * mib)
        await MemoryLimitStore.shared.set(bytes, hexId: hexId, startedDate: running.startedDate)

        // A stale snapshot from before the run reports nothing and keeps the entry.
        let earlier = ContainerSnapshot(
            configuration: running.configuration, status: .stopped, networks: [], startedDate: running.startedDate?.addingTimeInterval(-60))
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: earlier) == nil)
        let stopped = ContainerSnapshot(configuration: running.configuration, status: .stopped, networks: [], startedDate: running.startedDate)
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: stopped) == nil)
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: running) == bytes)

        let restarted = ContainerSnapshot(configuration: running.configuration, status: .running, networks: [], startedDate: Date())
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: restarted) == nil)
        #expect(await MemoryLimitStore.shared.limit(hexId: hexId, for: running) == nil)
    }
}
