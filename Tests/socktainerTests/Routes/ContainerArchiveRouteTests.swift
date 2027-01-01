import ContainerAPIClient
import ContainerResource
import Foundation
import Synchronization
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("ContainerArchiveRoute")
struct ContainerArchiveRouteTests {

    @Test("GET returns the tar body with the path-stat header")
    func getReturnsTarAndStatHeader() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .ok)
                #expect(res.headers.contentType == HTTPMediaType(type: "application", subType: "x-tar"))
                #expect(res.headers.first(name: "X-Docker-Container-Path-Stat") != nil)
                #expect(Data(buffer: res.body) == Data("fake-tar".utf8))
            }
        }
    }

    @Test("HEAD returns only the path-stat header with an empty body")
    func headReturnsStatHeaderOnly() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.HEAD, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: "X-Docker-Container-Path-Stat") != nil)
                #expect(res.body.readableBytes == 0)
            }
        }
    }

    @Test("GET on an unknown container returns 404")
    func unknownContainer() async throws {
        let archive = FakeArchiveClient(
            getResult: .success(
                (
                    Data("fake-tar".utf8),
                    PathStat(name: "passwd", size: 19, mode: 0o644, mtime: "2026-01-01T00:00:00Z", linkTarget: "")
                )))

        try await withArchiveApp(snapshot: nil, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/ghost/archive?path=/etc/passwd") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("a missing path in the container maps to 404")
    func missingPath() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.pathNotFound(path: "/nonexistent")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/nonexistent") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("a missing rootfs maps to 404")
    func missingRootfs() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.rootfsNotFound(id: "web")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("an unexpected archive failure maps to 500")
    func unexpectedFailure() async throws {
        let archive = FakeArchiveClient(getResult: .failure(.operationFailed(message: "corrupted filesystem")))
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .stopped)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(.GET, "/v1.51/containers/web/archive?path=/etc/passwd") { res async in
                #expect(res.status == .internalServerError)
            }
        }
    }

    @Test(
        "an upload error maps to its HTTP status",
        arguments: [
            (ClientArchiveError.invalidArchive(reason: "truncated gzip input"), HTTPResponseStatus.badRequest),
            (.journalNeedsRecovery(id: "web"), .conflict),
        ])
    func uploadError(error: ClientArchiveError, status: HTTPResponseStatus) async throws {
        let archive = FakeArchiveClient(
            getResult: .failure(.operationFailed(message: "not under test")),
            putError: error)
        let snapshot = try makeContainerSnapshot(nativeId: "web", ip: "192.168.65.2", network: "bridge", labels: [:], status: .running)

        try await withArchiveApp(snapshot: snapshot, archive: archive) { app in
            try await app.testing().test(
                .PUT, "/v1.51/containers/web/archive?path=/tmp",
                beforeRequest: { req in req.body = ByteBuffer(bytes: [0x1f, 0x8b, 0x08, 0x00]) }
            ) { res async in
                #expect(res.status == status)
            }
        }
    }
}

@Suite("PUT archive — one change of a stopped container's filesystem at a time")
struct ContainerArchiveExclusionTests {
    private func put(_ id: String, _ client: ChangingClientMock, _ archive: RecordingArchiveClient) -> Task<HTTPStatus?, any Error> {
        Task {
            var status: HTTPStatus?
            try await withArchiveApp(client: client, archive: archive) { app in
                try await app.testing().test(
                    .PUT, "/v1.51/containers/\(id)/archive?path=/tmp", beforeRequest: { $0.body = ByteBuffer(string: "tar") }
                ) { res async in status = res.status }
            }
            return status
        }
    }

    private func snapshot(_ id: String, _ status: RuntimeStatus = .stopped) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: id, ip: "192.168.65.2", network: "bridge", labels: [:], status: status)
    }

    @Test("a copy waits for a start under way, and then goes through the running container")
    func waitsForStart() async throws {
        let id = "cp-start-\(UUID().uuidString.lowercased())"
        let client = ChangingClientMock(try snapshot(id))
        let archive = RecordingArchiveClient()
        let running = try snapshot(id, .running)

        let copy = try await ContainerLifecycleGate.shared.serialized(id: id) {
            let copy = put(id, client, archive)
            try #require(try await pollUntil(timeoutSeconds: 30) { await ContainerLifecycleGate.shared.waiting(id: id) > 0 })
            #expect(archive.copies.withLock { $0.isEmpty })
            client.now.withLock { $0 = running }
            return copy
        }

        #expect(try await copy.value == .ok)
        #expect(archive.copies.withLock { $0 } == [.running])
    }

    @Test("a start, a delete and a second copy wait for a copy under way")
    func othersWaitForCopy() async throws {
        let id = "cp-busy-\(UUID().uuidString.lowercased())"
        let client = ChangingClientMock(try snapshot(id))
        let archive = RecordingArchiveClient(blocking: true)

        let first = put(id, client, archive)
        try #require(try await pollUntil(timeoutSeconds: 30) { archive.copies.withLock { $0.count } == 1 })
        async let start: Void = ContainerLifecycleGate.shared.serialized(id: id) { #expect(archive.active.withLock { $0 } == 0) }
        async let delete: Void = ClientContainerService.deleteNative(nativeId: id) { #expect(archive.active.withLock { $0 } == 0) }
        let second = put(id, client, archive)
        #expect(
            try await pollUntil(timeoutSeconds: 30) {
                let waiting = await ContainerLifecycleGate.shared.waiting(id: id)
                let deleting = await ContainerLifecycleGate.files.waiting(id: id)
                return waiting == 2 && deleting == 1
            })
        #expect(archive.copies.withLock { $0.count } == 1)

        archive.release()
        try await (start, delete)
        #expect(try await first.value == .ok)
        #expect(try await second.value == .ok)
        #expect(archive.mostAtOnce.withLock { $0 } == 1)
    }

    enum Gone: CaseIterable { case deleted, replaced, ambiguous }

    @Test("a copy into a container deleted while it waited is a 404, also if its name is reused or a prefix of others' ids", arguments: Gone.allCases)
    func deletedMeanwhile(_ gone: Gone) async throws {
        let id = "cp-gone-\(UUID().uuidString.lowercased())"
        let client = ChangingClientMock(try snapshot(id))
        let archive = RecordingArchiveClient()
        let other = try snapshot("\(id)-other")

        let copy = try await ContainerLifecycleGate.shared.serialized(id: id) {
            let copy = put(id, client, archive)
            try #require(try await pollUntil(timeoutSeconds: 30) { await ContainerLifecycleGate.shared.waiting(id: id) > 0 })
            client.now.withLock { $0 = gone == .replaced ? other : nil }
            client.ambiguous.withLock { $0 = gone == .ambiguous }
            return copy
        }

        #expect(try await copy.value == .notFound)
        #expect(archive.copies.withLock { $0.isEmpty })
    }

    @Test("a delete that waited for a copy deletes nothing if the container was replaced meanwhile")
    func deleteAfterReplacement() async throws {
        let id = "cp-replaced-\(UUID().uuidString.lowercased())"
        let (isReplaced, deleted) = (Recorded(false), Recorded(false))

        let delete = await ContainerLifecycleGate.files.serialized(id: id) {
            let delete = Task {
                try await ClientContainerService.deleteNative(nativeId: id, isReplaced: { isReplaced.value }) { deleted.value = true }
            }
            _ = try? await pollUntil(timeoutSeconds: 30) { await ContainerLifecycleGate.files.waiting(id: id) == 1 }
            isReplaced.value = true
            return delete
        }

        await #expect {
            try await delete.value
        } throws: { error in
            // Not `notFound`, for which the route would report the container destroyed again.
            guard case ClientContainerError.conflict = error else { return false }
            return true
        }
        #expect(!deleted.value)
    }

    @Test("a copy into a container that is stopping waits until it has stopped")
    func waitsForStop() async throws {
        let id = "cp-stopping-\(UUID().uuidString.lowercased())"
        let client = ChangingClientMock(try snapshot(id, .stopping))
        let archive = RecordingArchiveClient()
        let stopped = try snapshot(id)

        let copy = put(id, client, archive)
        // The route looks it up three times before the first try, and once in each.
        #expect(try await pollUntil(timeoutSeconds: 30) { client.lookups.withLock { $0 } >= 5 })
        #expect(archive.copies.withLock { $0.isEmpty })
        client.now.withLock { $0 = stopped }

        #expect(try await copy.value == .ok)
        #expect(archive.copies.withLock { $0 } == [.stopped])
    }
}

// MARK: - Helpers

private func withArchiveApp(
    snapshot: ContainerSnapshot?,
    archive: FakeArchiveClient,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withArchiveApp(
        client: ChangingClientMock(snapshot), archive: archive, test: test)
}

private func withArchiveApp(
    client: any ClientContainerProtocol,
    archive: any ClientArchiveProtocol,
    test: @escaping (Application) async throws -> Void
) async throws {
    try await withApp(configure: { _ in }) { app in
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[EventBroadcasterKey.self] = EventBroadcaster()
        try app.register(collection: ContainerArchiveRoute(containerClient: client, archiveClient: archive))
        try await test(app)
    }
}

private struct FakeArchiveClient: ClientArchiveProtocol {
    var getResult: Result<(tarData: Data, stat: PathStat), ClientArchiveError>
    var putError: ClientArchiveError? = nil

    func getRootfsPath(containerId: String) -> URL {
        URL(fileURLWithPath: "/nonexistent/rootfs.ext4")
    }

    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        if case .failure(let error) = getResult { throw error }
        if case .success(let value) = getResult { return value }
        throw ClientArchiveError.operationFailed(message: "unreachable")
    }

    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat {
        if case .failure(let error) = getResult { throw error }
        if case .success(let value) = getResult { return value.stat }
        throw ClientArchiveError.operationFailed(message: "unreachable")
    }

    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws {
        if let putError { throw putError }
    }

    func exportRootfs(container: ContainerSnapshot) async throws -> URL {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }
}

/// Records the state each copy found the container in, and holds copies until `release` if `blocking`.
private final class RecordingArchiveClient: ClientArchiveProtocol {
    let copies = Mutex<[RuntimeStatus]>([])
    let mostAtOnce = Mutex(0)
    let active = Mutex(0)
    private let blocked: Mutex<Bool>

    init(blocking: Bool = false) { blocked = Mutex(blocking) }

    func release() { blocked.withLock { $0 = false } }

    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws {
        let now = active.withLock {
            $0 += 1
            return $0
        }
        defer { active.withLock { $0 -= 1 } }
        mostAtOnce.withLock { $0 = max($0, now) }
        copies.withLock { $0.append(container.status) }
        _ = try await pollUntil(timeoutSeconds: 30) { !blocked.withLock { $0 } }
    }

    func getRootfsPath(containerId: String) -> URL { URL(fileURLWithPath: "/nonexistent/rootfs.ext4") }
    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }
    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }
    func exportRootfs(container: ContainerSnapshot) async throws -> URL {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }
}

private final class Recorded: Sendable {
    private let stored: Mutex<Bool>
    init(_ value: Bool) { stored = Mutex(value) }
    var value: Bool {
        get { stored.withLock { $0 } }
        set { stored.withLock { $0 = newValue } }
    }
}

/// One container, or none, which the test changes.
private final class ChangingClientMock: ClientContainerProtocol {
    let now: Mutex<ContainerSnapshot?>

    let ambiguous = Mutex(false)

    /// Lookups so far.
    let lookups = Mutex(0)

    init(_ snapshot: ContainerSnapshot?) { now = Mutex(snapshot) }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        lookups.withLock { $0 += 1 }
        if ambiguous.withLock({ $0 }) { throw ClientContainerError.ambiguousId(reference: id, matches: []) }
        return now.withLock { $0 }.flatMap { $0.id == id || DockerContainerID.hexId(for: $0) == id ? $0 : nil }
    }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}
