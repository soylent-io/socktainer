import ContainerAPIClient
import ContainerResource
import ContainerizationError
import ContainerizationOS
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// A rename changes a container's native id: what socktainer keeps by it follows.
@Suite("Native id stores follow a rename")
struct NativeIdStoresTests {
    private static func unique(_ prefix: String) -> String { "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())" }

    @Test("restart state goes with a rename: the count, a pending restart, the generation; the old name starts over")
    func restartState() async {
        let state = ContainerRestartState()
        await state.reset(id: "old")  // started
        _ = await state.nextAttempt(id: "old")
        _ = await state.nextAttempt(id: "old")
        await state.markExplicitlyStopped(id: "old")
        let generation = await state.currentGeneration(id: "old")

        await state.renameNativeId(from: "old", to: "new", running: false)

        #expect(await state.count(id: "new") == 2)
        #expect(await state.consumeExplicitlyStopped(id: "new"))
        #expect(await state.isCurrent(id: "new", generation: generation))
        #expect(await state.count(id: "old") == 0)
        #expect(await !state.isCurrent(id: "old", generation: generation), "nothing left on the old name acts on a new container")
    }

    @Test("a stale task of a deleted container under the new name doesn't become current")
    func restartStaleTaskUnderNewName() async {
        let state = ContainerRestartState()
        await state.reset(id: "web")
        let stale = await state.currentGeneration(id: "web")
        await state.reset(id: "web")  // deleted
        await state.reset(id: "x")
        await state.renameNativeId(from: "x", to: "web", running: false)
        #expect(await !state.isCurrent(id: "web", generation: stale))
    }

    @Test("a die-event run goes with a rename")
    func dieEventRun() async {
        let ownership = DieEventOwnership()
        let epoch = await ownership.beginRun(id: "old")
        await ownership.renameNativeId(from: "old", to: "new", running: false)
        #expect(await !ownership.claimForMonitor(id: "old", epoch: epoch))
        #expect(await ownership.claimForMonitor(id: "new", epoch: epoch))
    }

    @Test("a rename waits for the exit observer before taking the admission the observer looks the container up under")
    func renameWaitsOutsideAdmission() async throws {
        let admission = VMLifecycleAdmission(limit: 1)
        let observer = ObserverLookup(admission: admission)
        let stopped = Self.container("c", status: .stopped)
        try await ClientContainerService.admitRename(
            "c", to: "d", lookup: { $0 == "c" ? stopped : nil }, admission: admission, timeout: .seconds(2),
            state: { _ in await observer.state() }, exclusion: RenameExclusion()
        ) { _ in true }
        #expect(await observer.lookedUp)
    }

    @Test(
        "a rename answers at once, without waiting for an exit, for a running container without an id seed, the same name or a taken one",
        arguments: [
            ("c", RuntimeStatus.running, false, "renameRequiresUnstarted"),
            ("c", .paused, false, "renameRequiresUnstarted"),
            ("taken", .stopped, true, "nameConflict"),
            ("same", .stopped, true, ""),
        ])
    func renameAnswersAtOnce(target: String, status: RuntimeStatus, seeded: Bool, error: String) async throws {
        let container = Self.container("same", status: status, seeded: seeded)
        let taken = Self.container("taken", status: .stopped)
        let bodyRan = CallCounter()
        let start = ContinuousClock.now
        let timeout: Duration = .seconds(60)
        do {
            try await ClientContainerService.admitRename(
                "same", to: target, lookup: { id in [container, taken].first { $0.id == id } },
                admission: VMLifecycleAdmission(limit: 1), timeout: timeout, state: { _ in .handling }, exclusion: RenameExclusion()
            ) { _ in
                await bodyRan.increment()
                return true
            }
            #expect(error.isEmpty)
        } catch let thrown as ClientContainerError {
            #expect(String(describing: thrown).hasPrefix(error) && !error.isEmpty, "\(thrown)")
        }
        // A rename that waits runs to its timeout.
        #expect(ContinuousClock.now - start < timeout)
        #expect(await bodyRan.value == 0)
    }

    @Test("a rename of a stopping container waits for it to stop, then renames")
    func renameWaitsForStopping() async throws {
        let lookups = Snapshots([Self.container("c", status: .stopping), Self.container("c", status: .stopping), Self.container("c", status: .stopped)])
        let renamed = CallCounter()
        try await ClientContainerService.admitRename(
            "c", to: "d", lookup: { _ in await lookups.next() }, admission: VMLifecycleAdmission(limit: 1), timeout: .seconds(60),
            pollInterval: .milliseconds(10), state: { _ in .handled }, exclusion: RenameExclusion()
        ) { _ in
            await renamed.increment()
            return true
        }
        #expect(await renamed.value == 1)
        #expect(await lookups.remaining == 0)
    }

    @Test("a slow first lookup doesn't use up the wait for the exit")
    func renameDeadlineAfterFirstLookup() async throws {
        let stopped = Self.container("c", status: .stopped)
        let lookups = CallCounter()
        let states = StateSequence([.handling, .handled])
        try await ClientContainerService.admitRename(
            "c", to: "d",
            lookup: { id in
                guard id == "c" else { return nil }
                await lookups.increment()
                if await lookups.value == 1 { try await Task.sleep(for: .milliseconds(1200)) }
                return stopped
            }, admission: VMLifecycleAdmission(limit: 1), timeout: .seconds(1), pollInterval: .milliseconds(10),
            state: { _ in await states.next() }, exclusion: RenameExclusion()
        ) { _ in true }
        #expect(await lookups.value == 2)
    }

    @Test("a rename waiting for an exit goes on once a concurrent start runs the container")
    func renameOfStartedContainer() async throws {
        let lookups = Snapshots([Self.container("c", status: .stopped), Self.container("c", status: .running)])
        let start = ContinuousClock.now
        let timeout: Duration = .seconds(60)
        try await ClientContainerService.admitRename(
            "c", to: "d", lookup: { _ in await lookups.next() }, admission: VMLifecycleAdmission(limit: 1), timeout: timeout,
            pollInterval: .milliseconds(10), state: { _ in .handling }, exclusion: RenameExclusion()
        ) { _ in true }
        // On the lookup that saw it run, not at the timeout.
        #expect(await lookups.remaining == 0)
        #expect(ContinuousClock.now - start < timeout)
    }

    @Test("a rename that finds another container under the name waits on that one, not on the slot")
    func renameFollowsIdChange() async throws {
        // A concurrent rename moved "a" away; "b" took the name and is still handling its exit.
        let lookups = Snapshots([Self.container("a", status: .stopped), Self.container("b", status: .stopped)])
        let states = StateSequence([.handling, .handling])
        let attempts = CallCounter()
        try await ClientContainerService.admitRename(
            "c", to: "d", lookup: { $0 == "c" ? await lookups.next() : nil }, admission: VMLifecycleAdmission(limit: 1),
            timeout: .seconds(60), pollInterval: .milliseconds(10), state: { $0 == "a" ? .handled : await states.next() },
            exclusion: RenameExclusion()
        ) { _ in
            await attempts.increment()
            return await attempts.value > 1
        }
        #expect(await attempts.value == 2)
        #expect(await states.remaining == 0)
    }

    @Test("a rename waits for the copy-up of the container it finds on each pass, without the slot", .timeLimit(.minutes(1)))
    func renameWaitsForCopyUp() async throws {
        // "b" took the name after the first pass, and its create still fills its volumes.
        let lookups = Snapshots([Self.container("a", status: .stopped), Self.container("b", status: .stopped)])
        let copyUps = PendingCopyUps()
        copyUps.begin(containerId: "b")
        let admission = VMLifecycleAdmission(limit: 1)
        let attempts = CallCounter()
        let rename = Task {
            try await ClientContainerService.admitRename(
                "c", to: "d", lookup: { $0 == "c" ? await lookups.next() : nil }, admission: admission, pollInterval: .milliseconds(10),
                state: { _ in .handled }, exclusion: RenameExclusion(), copyUps: copyUps
            ) { found in
                await attempts.increment()
                return found.id == "b"
            }
        }
        while !copyUps.hasWaiters(containerId: "b") { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await attempts.value == 1)
        #expect(try await admission.withSlot { true })
        copyUps.finish(containerId: "b")
        try await rename.value
        #expect(await attempts.value == 2)
    }

    @Test("a rename whose container ran again before it took the admission waits again, then renames")
    func renameRetriesAfterNewRun() async throws {
        let stopped = Self.container("c", status: .stopped)
        let attempts = CallCounter()
        try await ClientContainerService.admitRename(
            "c", to: "d", lookup: { $0 == "c" ? stopped : nil }, admission: VMLifecycleAdmission(limit: 1), timeout: .seconds(60),
            state: { _ in .handled }, exclusion: RenameExclusion()
        ) { _ in
            await attempts.increment()
            return await attempts.value > 1
        }
        #expect(await attempts.value == 2)
    }

    private static func container(_ id: String, status: RuntimeStatus, seeded: Bool = true) -> ContainerSnapshot {
        var snapshot = makeProcessSnapshot(nativeId: id, executable: "/bin/sh", arguments: [], status: status)
        if seeded { snapshot.configuration.labels[DockerContainerID.idSeedLabel] = id }
        return snapshot
    }

    @Test("a rename waits until the exit is handled, and refuses a container whose restart is pending")
    func awaitsExitHandling() async throws {
        let stopped = Self.container("c", status: .stopped)
        func rename(timeout: Duration = .seconds(60), state: @escaping (String) async -> ContainerRestartState.ExitHandling) async throws {
            try await ClientContainerService.admitRename(
                "c", to: "d", lookup: { $0 == "c" ? stopped : nil }, admission: VMLifecycleAdmission(limit: 1), timeout: timeout,
                state: state, exclusion: RenameExclusion()
            ) { _ in true }
        }
        let states = StateSequence([.handling, .handling, .handled])
        try await rename(state: { _ in await states.next() })
        #expect(await states.remaining == 0)

        await #expect(throws: ClientContainerError.self) { try await rename(state: { _ in .restartPending }) }
        await #expect(throws: ClientContainerError.self) { try await rename(timeout: .milliseconds(100), state: { _ in .handling }) }
        let restart = ContainerRestartState()
        await restart.beginWatchingExit(hexId: "w-hex")
        #expect(await restart.exitHandling(id: "w", hexId: "w-hex") == .handling)
        await restart.endWatchingExit(hexId: "w-hex")
        #expect(await restart.exitHandling(id: "w", hexId: "w-hex") == .handled)
        await restart.markPendingRestart(id: "w")
        #expect(await restart.exitHandling(id: "w", hexId: "w-hex") == .restartPending)
    }

    @Test("a rename of a running or paused container waits while a stop or an exit holds it", arguments: [RuntimeStatus.running, .paused])
    func renameOfActiveWaitsForHolder(status: RuntimeStatus) async throws {
        let active = Self.container("c", status: status)
        let hexId = DockerContainerID.hexId(for: active)
        let exclusion = RenameExclusion()
        let renamed = CallCounter()
        @Sendable func rename(timeout: Duration) async throws {
            try await ClientContainerService.admitRename(
                "c", to: "d", lookup: { $0 == "c" ? active : nil }, admission: VMLifecycleAdmission(limit: 1), timeout: timeout,
                pollInterval: .milliseconds(10), state: { _ in .handling }, exclusion: exclusion
            ) { _ in
                await renamed.increment()
                return true
            }
        }
        await exclusion.hold(hexId)
        await #expect(throws: ClientContainerError.self) { try await rename(timeout: .milliseconds(100)) }
        #expect(await renamed.value == 0)
        let waiting = Task { try await rename(timeout: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await renamed.value == 0)
        exclusion.release(hexId)
        try await waiting.value
        #expect(await renamed.value == 1)
    }

    @Test("the process of a running container goes along with a rename, that of a stopped one is dropped", arguments: [true, false])
    func processFollowsRename(running: Bool) async {
        let registry = ProcessRegistry()
        await registry.set(id: "old", process: IdleProcess())
        await registry.renameNativeId(from: "old", to: "new", running: running)
        #expect(await registry.get(id: "old") == nil)
        #expect((await registry.get(id: "new") != nil) == running)
    }

    @Test("what follows a container goes on under its new name; a failure without a rename is passed on")
    func followsRename() async throws {
        struct Gone: Error {}
        let old = Self.unique("follow")
        let hexId = "\(old)-hex"
        await #expect(throws: Gone.self) { try await NativeIdStores.following(old, hexId: hexId) { _ in throw Gone() } }
        let found = try await NativeIdStores.following(old, hexId: hexId) { id in
            if id == old {
                await NativeIdStores.rename(from: old, to: "\(old)-2", hexId: hexId, running: true)
                throw Gone()
            }
            return id
        }
        #expect(found == "\(old)-2")
        #expect(await RenameExclusion.shared.holding(hexId, nativeId: old) == "\(old)-2")
        RenameExclusion.shared.release(hexId)
    }

    @Test(
        "DNS gives a running container's addresses its new name; not one stopped, or started outside socktainer",
        arguments: [(true, true), (false, true), (true, false)])
    func dnsFollowsRename(running: Bool, registered: Bool) async throws {
        let dns = SocktainerDNSServer()
        if registered { dns.register(hostname: "old", ips: ["10.9.0.5/24"], container: "old") }
        let renamed = try makeContainerSnapshot(nativeId: "new", ip: "10.9.0.5", network: "net", labels: [:], status: .running)
        let store = RenamedContainerDNS(dnsServer: dns, logger: Logger(label: "test")) { _ in renamed }
        await store.renameNativeId(from: "old", to: "new", running: running)
        #expect(dns.lookupAddress("new", clientIP: [10, 9, 0, 6]) == (running && registered ? [10, 9, 0, 5] : nil))
        #expect(dns.lookupAddress("old", clientIP: [10, 9, 0, 6]) == (running || !registered ? nil : [10, 9, 0, 5]))
    }

    @Test("a container renamed again outside socktainer is used, and started, by the name it has now")
    func outsideRename() async throws {
        let old = Self.unique("outside")
        var container = Self.container(old, status: .stopped)
        let hexId = DockerContainerID.hexId(for: container)
        await NativeIdStores.rename(from: old, to: "\(old)-2", hexId: hexId, running: false)
        container.configuration.id = "\(old)-3"
        let client = LookupClient([container])
        #expect(try await client.holding(container) { $0 } == "\(old)-3")
        #expect(NativeIdStores.nativeId(old, hexId: hexId) == "\(old)-2")
        let now = container
        let followed = try await NativeIdStores.following("\(old)-3", hexId: hexId, lookup: { _ in now }) { id in
            guard id == "\(old)-3" else { throw CancellationError() }
            return id
        }
        #expect(followed == "\(old)-3")
        // Its next run is kept by the new name.
        _ = await ContainerExitCodeStore.shared.beginLaunch(id: "\(old)-3", hexId: hexId)
        #expect(NativeIdStores.nativeId(old, hexId: hexId) == "\(old)-3")
    }

    @Test("another container that took the old name is never used instead")
    func nameTakenOver() async throws {
        let old = Self.unique("taken")
        let container = Self.container(old, status: .running)
        let hexId = DockerContainerID.hexId(for: container)
        await NativeIdStores.rename(from: old, to: "\(old)-2", hexId: hexId, running: true)
        var other = Self.container(old, status: .running)
        other.configuration.labels[DockerContainerID.idSeedLabel] = "\(old)-other"
        let taker = other
        try #require(DockerContainerID.hexId(for: taker) != hexId)
        await #expect(throws: CancellationError.self) {
            try await NativeIdStores.following(old, hexId: hexId, lookup: { _ in taker }) { id in
                if id == old { Issue.record("used the other container") }
                throw CancellationError()
            }
        }
        // The container is gone: not found, rather than the name recorded.
        await #expect(throws: ClientContainerError.self) { try await LookupClient([taker]).holding(container) { $0 } }
    }

    @Test("an exit recorded under the old name ends a wait that came under the new one before the store moved it")
    func movedExitResumesWait() async throws {
        let store = ContainerExitCodeStore()
        await store.set(id: "old", code: 5)
        let wait = Task { await store.waitForCode(id: "new") }
        #expect(try await pollUntil(timeoutSeconds: 10) { await store.isAwaited(id: "new") })
        await store.move(from: "old", to: "new")
        #expect(await wait.value == 5)
    }

    @Test("a wait for an exit code by the old name ends under the new one")
    func exitCodeWaitAfterRename() async {
        let old = Self.unique("wait")
        let hexId = "\(old)-hex"
        await NativeIdStores.rename(from: old, to: "\(old)-2", hexId: hexId, running: true)
        let wait = Task { await ContainerExitCodeStore.shared.waitForCode(id: old, hexId: hexId) }
        await ContainerExitCodeStore.shared.set(id: "\(old)-2", code: 7)
        #expect(await wait.value == 7)
    }

    @Test("an adopted container's wait is retried after an API server crash, under the name it has now; other errors aren't")
    func adoptedWaitRetries() async throws {
        let old = Self.unique("adopted")
        let hexId = "\(old)-hex"
        let ids = CallCounter()
        let code = try await ContainerRestartRecovery.exitCode(nativeId: old, hexId: hexId, retryDelay: .milliseconds(1)) { id in
            await ids.increment()
            if await ids.value == 1 {
                await NativeIdStores.rename(from: old, to: "\(old)-2", hexId: hexId, running: true)
                throw ContainerizationError(.interrupted, message: "crash")
            }
            return id == "\(old)-2" ? 3 : -1
        }
        #expect(code == 3)
        await #expect(throws: ContainerizationError.self) {
            try await ContainerRestartRecovery.exitCode(nativeId: old, hexId: hexId, retryDelay: .milliseconds(1)) { _ in
                await ids.increment()
                throw ContainerizationError(.notFound, message: "gone")
            }
        }
        #expect(await ids.value == 3)
    }

    @Test("a container being started, or with an attach parked for its start, can't be renamed")
    func renameDuringStart() async throws {
        let id = Self.unique("starting")
        let stopped = Self.container(id, status: .stopped)
        let hexId = DockerContainerID.hexId(for: stopped)
        @Sendable func rename() async throws {
            try await ClientContainerService.admitRename(
                id, to: "\(id)-2", lookup: { $0 == id ? stopped : nil }, admission: VMLifecycleAdmission(limit: 1), timeout: .milliseconds(100),
                state: { _ in .handled }
            ) { $0.id == id }
        }
        let refused: (any Error) -> Bool = { if case ClientContainerError.renameBusy = $0 { true } else { false } }
        // Two starts: until the last one is done.
        await RenameExclusion.shared.hold(hexId)
        await RenameExclusion.shared.hold(hexId)
        RenameExclusion.shared.release(hexId)
        await #expect(performing: { try await rename() }, throws: refused)
        RenameExclusion.shared.release(hexId)

        let pipes = try #require(StdioPipes.make(.all))
        let token = try await ContainerAttachRoute.parkForStart(
            container: stopped, client: StaticSnapshotClientMock(snapshot: stopped), pipes: pipes)
        await #expect(performing: { try await rename() }, throws: refused)
        // Its client leaves before any start.
        #expect(await PendingAttachStart.awaitStart(containerId: id, token: token, pipes: pipes, clientGone: {}).map { _ in true } == nil)

        try await rename()
    }

    private static func start(_ client: any ClientContainerProtocol, _ id: String) async throws -> HTTPStatus {
        var status = HTTPStatus.imATeapot
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: client))
            try await app.testing().test(.POST, "/v1.51/containers/\(id)/start") { status = $0.status }
        }
        return status
    }

    @Test("a start keeps renames out until its exit observer is armed, or it failed", arguments: [true, false])
    func startExcludesRename(fails: Bool) async throws {
        struct StartFailed: Error {}
        let id = Self.unique("excluded")
        let container = Self.container(id, status: .stopped)
        let hexId = DockerContainerID.hexId(for: container)
        let refused = CallCounter()
        let started = CallCounter()
        let tryRename: @Sendable () async -> Void = {
            if await started.value > 0, await RenameExclusion.shared.renaming(hexId, { true }) == nil { await refused.increment() }
        }
        // While it starts, and at the lookup of the started container.
        let client = StaticSnapshotClientMock(
            snapshot: container, startError: fails ? StartFailed() : nil, onGet: tryRename,
            onStart: { _ in
                await started.increment()
                await tryRename()
            })
        #expect(try await Self.start(client, id) == (fails ? .internalServerError : .noContent))
        #expect(await refused.value >= (fails ? 1 : 2))
        #expect(await RenameExclusion.shared.renaming(hexId) { true } == true, "released")
        #expect(await ContainerRestartState.shared.exitHandling(id: id, hexId: hexId) == (fails ? .handled : .handling))
        await ContainerRestartState.shared.reset(id: id)
        await ContainerExitCodeStore.shared.set(id: id, code: ContainerExitCodeStore.waitFailureSentinel)
    }

    @Test("a start by the old name goes on under the new one, not with a new container under the old", arguments: [true, false])
    func startAfterRename(removed: Bool) async throws {
        let old = Self.unique("db")
        let container = Self.container(old, status: .stopped)
        var renamed = container
        renamed.configuration.id = "\(old)-2"
        var newcomer = container
        newcomer.configuration.labels[DockerContainerID.idSeedLabel] = "other-\(old)"
        // Took the new name once the container was removed.
        var successor = newcomer
        successor.configuration.id = renamed.id
        let client = LookupClient([container])
        let start = await RenameExclusion.shared.renaming(DockerContainerID.hexId(for: container)) { [renamed, newcomer, successor] in
            let start = Task { try await Self.start(client, old) }
            _ = try? await pollUntil(timeoutSeconds: 20) { await !client.lookups.isEmpty }
            await client.set([newcomer, renamed], afterFailedStart: removed ? [newcomer, successor] : nil)
            return start
        }
        #expect(try await #require(start).value == (removed ? .notFound : .noContent))
        if !removed {
            #expect(await ContainerRestartState.shared.exitHandling(id: renamed.id, hexId: DockerContainerID.hexId(for: renamed)) == .handling, "its observer")
        }
        await ContainerRestartState.shared.reset(id: renamed.id)
        await ContainerExitCodeStore.shared.set(id: renamed.id, code: ContainerExitCodeStore.waitFailureSentinel)
    }

    @Test("a failed second lookup fails the start and releases the container")
    func failedHeldLookup() async throws {
        struct LookupFailed: Error {}
        let id = Self.unique("held")
        let container = Self.container(id, status: .stopped)
        let lookups = CallCounter()
        let client = StaticSnapshotClientMock(
            snapshot: container,
            onGet: {
                await lookups.increment()
                if await lookups.value == 2 { throw LookupFailed() }
            }, onStart: { _ in Issue.record("started") })
        #expect(try await Self.start(client, id) == .internalServerError)
        #expect(await RenameExclusion.shared.renaming(DockerContainerID.hexId(for: container)) { true } == true)
    }

    @Test("what is released is what was held, even if the Docker id reads differently at the second lookup")
    func releasesHeldKey() async throws {
        let id = Self.unique("key")
        let first = Self.container(id, status: .stopped)
        var second = first
        second.configuration.labels[DockerContainerID.idSeedLabel] = "other-\(id)"
        let client = LookupClient([], answers: [first, second, second])
        let held = try #require(try await client.getContainerHeld(id: id))
        #expect(DockerContainerID.hexId(for: held.container) != held.key)
        RenameExclusion.shared.release(held.key)
        #expect(await RenameExclusion.shared.renaming(DockerContainerID.hexId(for: first)) { true } == true)
    }

    @Test("a start waits for a rename under way, then looks the container up again")
    func startWaitsForRename() async throws {
        let id = Self.unique("renaming")
        let container = Self.container(id, status: .stopped)
        let lookups = CallCounter()
        let client = StaticSnapshotClientMock(snapshot: container, onGet: { await lookups.increment() })
        let start = await RenameExclusion.shared.renaming(DockerContainerID.hexId(for: container)) {
            let start = Task { try await Self.start(client, id) }
            _ = try? await pollUntil(timeoutSeconds: 20) { await lookups.value > 0 }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(await lookups.value == 1)
            return start
        }
        #expect(try await #require(start).value == .noContent)
        #expect(await lookups.value > 1)
        await ContainerRestartState.shared.reset(id: id)
        await ContainerExitCodeStore.shared.set(id: id, code: ContainerExitCodeStore.waitFailureSentinel)
    }

    @Test("a generation read before a container's first run holds across a rename")
    func untouchedGeneration() async {
        let state = ContainerRestartState()
        await state.reset(id: "new")  // left by a container that had the name
        let seen = await state.currentGeneration(id: "old")
        await state.renameNativeId(from: "old", to: "new", running: false)
        #expect(await state.beginLaunch(id: "new", reason: .recovery(after: seen, attempts: 0)) != nil)
    }

    @Test("a next-exit baseline holds across a rename, and the --rm mark goes along")
    func exitCodeAndMark() async {
        let codes = ContainerExitCodeStore()
        await codes.set(id: "old", code: 3)
        let baseline = await codes.waitBaseline(id: "old", nextExit: true)
        await codes.move(from: "old", to: "new")
        #expect(await codes.get(id: "new", since: baseline) == nil, "no new run since")
        #expect(await codes.get(id: "new") == 3)

        let cache = ContainerInfoCache()
        await cache.markAutoRemove(hexId: "hex", nativeId: "old")
        await cache.move(nativeId: "old", to: "new")
        #expect(await cache.consumeAutoRemove(id: "new"))
    }

    @Test("a late code of a deleted container under the new name isn't recorded, and both names' waiters get the code")
    func exitCodeGenerationsAndWaiters() async throws {
        let codes = ContainerExitCodeStore()
        await codes.remove(id: "web")
        let stale = await codes.currentGeneration(id: "web")
        await codes.forget(id: "web")  // deleted
        await codes.remove(id: "x")
        await codes.move(from: "x", to: "web")
        #expect(await !codes.set(id: "web", code: 9, generation: stale))

        let early = Task { await codes.waitForCode(id: "new") }
        let moved = Task { await codes.waitForCode(id: "old") }
        try #require(try await pollUntil(timeoutSeconds: 30) { await codes.waiterCount(id: "new") + codes.waiterCount(id: "old") == 2 })
        await codes.move(from: "old", to: "new")
        try #require(await codes.waiterCount(id: "new") == 2)
        await codes.set(id: "new", code: 4)
        #expect(await early.value == 4)
        #expect(await moved.value == 4)
    }

    @Test("docker wait follows a renamed container by its Docker id, not a new one under the old name")
    func waitFollowsRename() {
        let seed = Self.unique("w")
        let renamed = makeProcessSnapshot(nativeId: "\(seed)-2", executable: "/bin/sh", arguments: [], status: .stopped)
        var labelled = renamed
        labelled.configuration.labels = [DockerContainerID.idSeedLabel: seed]
        let hexId = DockerContainerID.hexId(for: labelled)
        var newcomer = makeProcessSnapshot(nativeId: seed, executable: "/bin/sh", arguments: [], status: .stopped)
        newcomer.configuration.labels = [DockerContainerID.idSeedLabel: "other-\(seed)"]
        #expect(ClientContainerService.current(seed, hexId: hexId, in: [newcomer, labelled]) == "\(seed)-2")
        #expect(ClientContainerService.current(seed, hexId: hexId, in: [newcomer]) == nil)
    }

    @Test("a lookup by Docker id tries the last known name first, then falls back to the id")
    func lookupByNameFirst() async throws {
        let seed = Self.unique("l")
        let container = Self.container(seed, status: .stopped)
        let hexId = DockerContainerID.hexId(for: container)
        let hit = LookupClient([container])
        #expect(try await hit.getContainer(hexId: hexId, nativeId: seed)?.id == seed)
        #expect(await hit.lookups == [seed])

        // Renamed by container: a new one has the name, or none.
        var renamed = Self.container("\(seed)-2", status: .stopped)
        renamed.configuration.labels[DockerContainerID.idSeedLabel] = seed
        var newcomer = Self.container(seed, status: .stopped)
        newcomer.configuration.labels[DockerContainerID.idSeedLabel] = "other-\(seed)"
        for others in [[newcomer], []] {
            let missed = LookupClient(others + [renamed])
            #expect(try await missed.getContainer(hexId: hexId, nativeId: seed)?.id == "\(seed)-2")
            #expect(await missed.lookups == [seed, hexId])
        }
        #expect(try await LookupClient([newcomer]).getContainer(hexId: hexId, nativeId: seed) == nil, "removed")
        // The name is gone, and reads as a prefix of two Docker ids.
        #expect(try await LookupClient([renamed], ambiguous: seed).getContainer(hexId: hexId, nativeId: seed)?.id == "\(seed)-2")

        // Renamed by socktainer: found by the new name at once.
        await NativeIdStores.rename(from: seed, to: "\(seed)-2", hexId: hexId, running: false)
        let followed = LookupClient([newcomer, renamed])
        #expect(try await followed.getContainer(hexId: hexId, nativeId: seed)?.id == "\(seed)-2")
        #expect(await followed.lookups == ["\(seed)-2"])
    }

}

private actor StateSequence {
    private var states: [ContainerRestartState.ExitHandling]
    init(_ states: [ContainerRestartState.ExitHandling]) { self.states = states }
    var remaining: Int { states.count }
    func next() -> ContainerRestartState.ExitHandling { states.isEmpty ? .handled : states.removeFirst() }
}

/// An exit observer that, once the rename waits, looks the container up under `admission`.
private actor ObserverLookup {
    let admission: VMLifecycleAdmission
    private(set) var lookedUp = false
    private var started = false
    init(admission: VMLifecycleAdmission) { self.admission = admission }

    func state() -> ContainerRestartState.ExitHandling {
        if !started {
            started = true
            Task { try await admission.withSlot { await self.done() } }
        }
        return lookedUp ? .handled : .handling
    }

    private func done() { lookedUp = true }
}

/// Lookups that return each snapshot in turn, then the last one.
private actor Snapshots {
    private var snapshots: [ContainerSnapshot]
    init(_ snapshots: [ContainerSnapshot]) { self.snapshots = snapshots }
    var remaining: Int { snapshots.count - 1 }
    func next() -> ContainerSnapshot? { snapshots.count > 1 ? snapshots.removeFirst() : snapshots.first }
}

/// Finds containers by name or Docker id, and records the ids looked up.
private actor LookupClient: ClientContainerProtocol {
    private var containers: [ContainerSnapshot]
    private let ambiguous: String?
    /// What the next lookups find, whatever they ask for.
    private var answers: [ContainerSnapshot]
    private var afterFailedStart: [ContainerSnapshot]?
    private(set) var lookups: [String] = []
    init(_ containers: [ContainerSnapshot], ambiguous: String? = nil, answers: [ContainerSnapshot] = []) {
        self.containers = containers
        self.ambiguous = ambiguous
        self.answers = answers
    }

    /// `afterFailedStart`: a start fails as not found, leaving these.
    func set(_ containers: [ContainerSnapshot], afterFailedStart: [ContainerSnapshot]? = nil) {
        self.containers = containers
        self.afterFailedStart = afterFailedStart
    }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        lookups.append(id)
        if id == ambiguous { throw ClientContainerError.ambiguousId(reference: id, matches: ["a", "b"]) }
        if !answers.isEmpty { return answers.removeFirst() }
        return containers.first { $0.id == id || DockerContainerID.hexId(for: $0) == id }
    }
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { containers }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        guard let left = afterFailedStart else { return }
        containers = left
        throw ClientContainerError.notFound(id: id)
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

private struct IdleProcess: ClientProcess {
    let id = "idle"
    func start() async throws {}
    func resize(_ size: ContainerizationOS.Terminal.Size) async throws {}
    func kill(_ signal: Int32) async throws {}
    func wait() async throws -> Int32 { 0 }
}
