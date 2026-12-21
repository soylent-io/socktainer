import ContainerResource
import ContainerizationError
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Pauses and unpauses the way `ClientContainerService` does: same state checks, recorded calls.
private actor PauseClientMock: ClientContainerProtocol {
    private var snapshot: ContainerSnapshot
    private(set) var calls: [String] = []

    init(snapshot: ContainerSnapshot) { self.snapshot = snapshot }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { id == snapshot.id ? snapshot : nil }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws { calls.append("start") }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func pause(id: String) async throws {
        try ClientContainerService.checkPausable(snapshot, pause: true)
        calls.append("pause")
    }
    func unpause(id: String) async throws {
        try ClientContainerService.checkPausable(snapshot, pause: false)
        calls.append("unpause")
    }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}

@Suite("ContainerPauseRoute")
struct ContainerPauseRouteTests {
    private func run(
        _ status: RuntimeStatus, _ action: String, id: String,
        check: @escaping (TestingHTTPResponse, String) async throws -> Void
    ) async throws -> (calls: [String], broadcaster: EventBroadcaster, health: HealthCheckManager) {
        let container = try makeContainerSnapshot(nativeId: id, ip: "192.168.65.90", network: "default", labels: [:], status: status)
        let mock = PauseClientMock(snapshot: container)
        let broadcaster = EventBroadcaster()
        let health = HealthCheckManager(probe: { _, _, _ in 0 }, intervalFloorNs: 1_000_000)
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            app.storage[HealthCheckManagerKey.self] = health
            try app.register(collection: ContainerPauseRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/\(id)/\(action)") { res async throws in
                try await check(res, DockerContainerID.hexId(for: container))
            }
        }
        return (await mock.calls, broadcaster, health)
    }

    @Test("pause freezes a running container and emits pause")
    func pausesRunning() async throws {
        let (calls, broadcaster, _) = try await run(.running, "pause", id: "pause-running") { res, _ in
            #expect(res.status == .noContent)
        }
        #expect(calls == ["pause"])
        let container = try makeContainerSnapshot(nativeId: "pause-running", ip: "192.168.65.90", network: "default", labels: [:])
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "pause", within: 60))
    }

    @Test("unpause thaws a paused container and emits unpause")
    func unpausesPaused() async throws {
        let (calls, broadcaster, _) = try await run(.paused, "unpause", id: "unpause-paused") { res, _ in
            #expect(res.status == .noContent)
        }
        #expect(calls == ["unpause"])
        let container = try makeContainerSnapshot(nativeId: "unpause-paused", ip: "192.168.65.90", network: "default", labels: [:])
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: container), action: "unpause", within: 60))
    }

    @Test(
        "moby's conflicts",
        arguments: [
            (RuntimeStatus.stopped, "pause", "is not running"),
            (RuntimeStatus.paused, "pause", "is already paused"),
            (RuntimeStatus.running, "unpause", "is not paused"),
            (RuntimeStatus.stopped, "unpause", "is not paused"),
        ])
    func conflicts(status: RuntimeStatus, action: String, message: String) async throws {
        let (calls, _, _) = try await run(status, action, id: "conflict-\(action)") { res, hexId in
            #expect(res.status == .conflict)
            #expect(res.body.string.contains("Container \(hexId) \(message)"))
        }
        #expect(calls.isEmpty)
    }

    @Test("an unknown container is 404")
    func notFound() async throws {
        let mock = PauseClientMock(snapshot: try makeContainerSnapshot(nativeId: "known", ip: "192.168.65.90", network: "default", labels: [:]))
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerPauseRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/missing/pause") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("start of a paused container is a conflict, as in moby")
    func startPaused() async throws {
        let container = try makeContainerSnapshot(nativeId: "start-paused", ip: "192.168.65.90", network: "default", labels: [:], status: .paused)
        // As `ClientContainerService.startSerialized` answers.
        let starts = CallCounter()
        let mock = StaticSnapshotClientMock(
            snapshot: container, startError: ClientContainerError.paused(id: container.id), onStart: { _ in await starts.increment() })
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/start-paused/start") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("cannot start a paused container, try unpause instead"))
            }
        }
        #expect(await starts.value == 1, "the start fails an attach parked for it; the route must not answer before it")
    }

    @Test("paused maps to Docker's paused state")
    func mobyState() {
        #expect(RuntimeStatus.paused.mobyState == "paused")
    }

    @Test("exec into a paused container gets moby's message")
    func execMessage() throws {
        let container = try makeContainerSnapshot(nativeId: "exec-paused", ip: "192.168.65.90", network: "default", labels: [:], status: .paused)
        #expect(
            ExecRoute.pausedReason(container)
                == "Container \(DockerContainerID.hexId(for: container)) is paused, unpause the container before exec")
    }
}

@Suite("kill on a paused container")
struct PausedKillTests {
    @Test("without its own stop signal, a paused container takes any signal, as in moby")
    func anySignal() throws {
        let running = try makeContainerSnapshot(nativeId: "k0", ip: "192.168.65.3", network: "default", labels: [:], status: .running)
        let paused = ContainerSnapshot(configuration: running.configuration, status: .paused, networks: [], startedDate: nil)
        try ClientContainerService.checkKillable(paused, signal: "SIGUSR1")
    }

    @Test(
        "with a stop signal, SIGKILL and it are delivered, another is refused, and a bad one is left to the runtime",
        arguments: [("SIGKILL", true), ("9", true), ("SIGTERM", true), ("TERM", true), ("SIGUSR1", false), ("HUP", false), ("BOGUS", true)])
    func signals(signal: String, allowed: Bool) throws {
        let running = try makeContainerSnapshot(nativeId: "k", ip: "192.168.65.3", network: "default", labels: [:], status: .running)
        var config = running.configuration
        config.stopSignal = "SIGTERM"
        let paused = ContainerSnapshot(configuration: config, status: .paused, networks: [], startedDate: nil)
        if allowed {
            try ClientContainerService.checkKillable(paused, signal: signal)
        } else {
            #expect(throws: ClientContainerError.self) { try ClientContainerService.checkKillable(paused, signal: signal) }
        }
        try ClientContainerService.checkKillable(running, signal: "SIGUSR1")
    }
}

@Suite("paused races and side effects")
struct PausedRaceTests {
    private func app(_ register: (Application) throws -> Void, _ test: (Application) async throws -> Void) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try register(app)
            try await test(app)
        }
    }

    struct RuntimePaused: Error, CustomStringConvertible {
        let description = "invalidState: \"container race-p is paused, unpause it instead\""
    }

    @Test(
        "a container paused between the check and the start is moby's 409, not an already-running start",
        arguments: [ClientContainerError.paused(id: "race-p") as any Error, RuntimePaused()])
    func pausedDuringStart(error: any Error) async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "race-p", ip: "192.168.65.4", network: "default", labels: [:], status: .stopped)
        let mock = StaticSnapshotClientMock(snapshot: snapshot, startError: error)
        try await app({ try $0.register(collection: ContainerStartRoute(client: mock)) }) { app in
            try await app.testing().test(.POST, "/v1.51/containers/race-p/start") { res async in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("try unpause instead"))
            }
        }
    }

    @Test("the image's STOPSIGNAL counts as the stop signal for a paused kill")
    func imageStopSignal() throws {
        let record = #"{"Entrypoint":[],"Cmd":[],"ExposedPorts":[],"Volumes":[],"ImageLabels":{},"ImageStopSignal":"SIGQUIT"}"#
        let running = try makeContainerSnapshot(
            nativeId: "k2", ip: "192.168.65.7", network: "default", labels: [CommitImageConfig.CreateRecord.label: record], status: .running)
        let paused = ContainerSnapshot(configuration: running.configuration, status: .paused, networks: [], startedDate: nil)
        try ClientContainerService.checkKillable(paused, signal: "SIGQUIT")
        #expect(throws: ClientContainerError.self) { try ClientContainerService.checkKillable(paused, signal: "SIGTERM") }
    }

    @Test("attaching to a paused container is moby's 409")
    func attachPaused() async throws {
        let running = try makeContainerSnapshot(nativeId: "att-p", ip: "192.168.65.6", network: "default", labels: [:], status: .running)
        let paused = ContainerSnapshot(configuration: running.configuration, status: .paused, networks: [], startedDate: nil)
        do {
            _ = try await ContainerAttachRoute.preparedContainer(id: "att-p", client: StaticSnapshotClientMock(snapshot: paused))
            Issue.record("expected a conflict")
        } catch let abort as Abort {
            #expect(abort.status == .conflict)
            #expect(abort.reason == "You cannot attach to a paused container, unpause it first")
        }
    }

    @Test("the builder is used when running, resumed when paused, started otherwise")
    func builderAction() {
        #expect(ClientBuilderService.builderAction(for: .running) == .use)
        #expect(ClientBuilderService.builderAction(for: .paused) == .resume)
        #expect(ClientBuilderService.builderAction(for: .stopped) == .start)
    }

    /// ContainerClient wraps the runtime's refusal, e.g. `invalidState`, in an internalError.
    private static let wrapped = ContainerizationError(
        .internalError, message: "failed to pause container", cause: ContainerizationError(.invalidState, message: "container x is stopped, not running"))

    @Test("a failed pause or unpause is mapped by the state read again, as the runtime's error comes wrapped")
    func pauseErrorRereadsState() async throws {
        let running = try makeContainerSnapshot(nativeId: "pause-race", ip: "192.168.65.7", network: "default", labels: [:], status: .running)
        func state(_ status: RuntimeStatus) -> ContainerSnapshot {
            ContainerSnapshot(configuration: running.configuration, status: status, networks: [], startedDate: nil)
        }
        func mapped(pause: Bool, now: ContainerSnapshot?) async -> (any Error) {
            await ClientContainerService.pauseError(Self.wrapped, id: "pause-race", pause: pause) { now }
        }
        if case ClientContainerError.alreadyPaused = await mapped(pause: true, now: state(.paused)) {} else { Issue.record("alreadyPaused") }
        if case ClientContainerError.notRunning = await mapped(pause: true, now: state(.stopped)) {} else { Issue.record("notRunning") }
        if case ClientContainerError.notFound = await mapped(pause: true, now: nil) {} else { Issue.record("notFound") }
        if case ClientContainerError.notPaused = await mapped(pause: false, now: state(.running)) {} else { Issue.record("notPaused") }
        if case ClientContainerError.notFound = await mapped(pause: false, now: nil) {} else { Issue.record("notFound on unpause") }
        // Still pausable: the runtime's own failure stands.
        #expect(await mapped(pause: true, now: state(.running)) is ContainerizationError)
    }
}

@Suite("HealthCheckManager while paused")
struct HealthCheckPauseTests {
    @Test("a probe that fails because /pause froze the VM mid-probe does not count, even after an unpause")
    func failureDuringPause() async throws {
        let count = CallCounter()
        let box = ManagerBox()
        let mgr = HealthCheckManager(
            probe: { id, _, _ in
                await count.increment()
                guard await count.value == 2 else { return 0 }
                await box.manager?.recordPause(containerId: id)  // /pause while this probe runs
                return 1
            }, intervalFloorNs: 1_000_000)
        await box.set(mgr)
        let cfg = HealthcheckConfig(Test: ["CMD", "true"], Interval: 10_000_000, Timeout: 1_000_000_000, Retries: 1, StartPeriod: nil)
        await mgr.start(containerId: "hc-mid", config: cfg)
        defer { Task { await mgr.stop(containerId: "hc-mid") } }
        #expect(try await pollUntil(timeoutSeconds: 120) { await count.value >= 3 })
        let health = await mgr.currentHealth(for: "hc-mid")
        #expect(health?.Status == "healthy")
        #expect(health?.FailingStreak == 0)
    }

    @Test("a container paused by another client keeps its status: no failing streak")
    func pausedElsewhere() async throws {
        let mgr = HealthCheckManager(probe: { _, _, _ in HealthCheckManager.pausedProbe }, intervalFloorNs: 1_000_000)
        let cfg = HealthcheckConfig(Test: ["CMD", "true"], Interval: 10_000_000, Timeout: 1_000_000_000, Retries: 1, StartPeriod: nil)
        await mgr.start(containerId: "hc-elsewhere", config: cfg)
        defer { Task { await mgr.stop(containerId: "hc-elsewhere") } }
        try await Task.sleep(nanoseconds: 100_000_000)
        let health = await mgr.currentHealth(for: "hc-elsewhere")
        #expect(health?.Status == "starting")
        #expect(health?.FailingStreak == 0)
    }

    @Test("a probe whose start finds the container paused reports pausedProbe")
    func skippedStart() async {
        let code = await HealthCheckManager.runProbe(containerId: "c1", timeoutNs: 50_000_000, inFlight: HealthCheckManager.ProbesInFlight()) {
            throw HealthCheckManager.ProbeSkipped()
        }
        #expect(code == HealthCheckManager.pausedProbe)
    }
}

private actor ManagerBox {
    private(set) var manager: HealthCheckManager?
    func set(_ manager: HealthCheckManager) { self.manager = manager }
}
