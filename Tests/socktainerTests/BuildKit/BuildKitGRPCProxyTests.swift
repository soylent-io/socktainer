import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Testing
import Vapor

@testable import socktainer

@Suite("BuildKit /grpc proxy")
struct BuildKitGRPCProxyTests {
    typealias W = ProtoWire
    static let logger = Logger(label: "test.buildkit")

    static let descriptor = Data(#"{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"sha256:ab","size":1}"#.utf8)

    static func solveRequest(exporter type: String, name: String = "x") -> Data {
        W.stringField(1, "ref") + W.bytesField(13, W.stringField(1, type) + W.mapEntry(2, key: "name", value: name))
    }

    static func solveResponse() -> Data {
        W.mapEntry(1, key: "containerimage.descriptor", value: descriptor.base64EncodedString())
            + W.mapEntry(1, key: "containerimage.digest", value: "sha256:ab")
    }

    @Test("Solve with moby: buildkitd sees image, the image is imported before the answer")
    func solveImports() async throws {
        let fake = FakeBuildKit(handler: { _ in ([Self.solveResponse()], 0) })
        let importer = RecordingImporter()
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let result = try await client.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby"))
        #expect(result.status == 0)
        #expect(result.messages == [Self.solveResponse()])

        let seen = try #require(fake.calls.first { $0.path == BuildKitMessages.solvePath })
        let message = try #require(seen.messages.first)
        let exporter = try #require(W.fields(message).first { $0.number == 13 }?.bytes)
        let parsed = try BuildKitMessagesTests.attrs(ofExporter: exporter)
        #expect(parsed.type == "image")
        #expect(parsed.attrs == ["name": "x"])
        #expect(importer.imports.count == 1)
        #expect(importer.imports.first?.descriptor == Self.descriptor)
        #expect(importer.imports.first?.names == ["x"])
        await client.close()
    }

    @Test("A failed import fails the Solve with status 13")
    func importFailure() async throws {
        let fake = FakeBuildKit(handler: { _ in ([Self.solveResponse()], 0) })
        let importer = RecordingImporter(failure: "disk full")
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let result = try await client.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby"))
        #expect(result.status == 13)
        #expect(result.message.contains("socktainer: importing the image failed: disk full"))
        #expect(result.messages.isEmpty)
        await client.close()
    }

    @Test("A failed Solve is passed on and nothing is imported")
    func solveFailure() async throws {
        let fake = FakeBuildKit(handler: { _ in ([], 2) })
        let importer = RecordingImporter()
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let result = try await client.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby"))
        #expect(result.status == 2)
        #expect(importer.imports.isEmpty)
        await client.close()
    }

    @Test("Solve with a local exporter and other calls pass unchanged")
    func passThrough() async throws {
        let fake = FakeBuildKit(handler: { call in (call.messages, 0) })
        let importer = RecordingImporter()
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let local = Self.solveRequest(exporter: "local")
        #expect(try await client.call(BuildKitMessages.solvePath, local).messages == [local])
        let workers = Data("list".utf8)
        #expect(try await client.call("/moby.buildkit.v1.Control/ListWorkers", workers).messages == [workers])
        #expect(importer.imports.isEmpty)
        // One buildkitd connection per client connection.
        #expect(fake.dials == 1)
        await client.close()
    }

    @Test("A response the client's flow-control window holds back still ends with its trailers", .timeLimit(.minutes(1)))
    func trailersAfterFlowControl() async throws {
        // Over the client's window, under the proxy's own to the fake buildkitd.
        let large = Data(repeating: 7, count: 16 * 1024)
        let fake = FakeBuildKit(handler: { _ in ([large], 0) })
        var configuration = NIOHTTP2Handler.Configuration()
        configuration.connection.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 100), HTTP2Setting(parameter: .initialWindowSize, value: 1024),
        ]
        configuration.stream.targetWindowSize = 1024
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: fake, importer: RecordingImporter(), logger: Self.logger), configuration: configuration)

        let answer = try await client.call("/moby.buildkit.v1.Control/Status", Data("s".utf8))
        #expect(answer.status == 0)
        #expect(answer.messages == [large])
        await client.close()
    }

    @Test("Two builds at once, on two connections, each import their own image")
    func concurrentBuilds() async throws {
        let fake = FakeBuildKit(handler: { call in
            try? await Task.sleep(for: .milliseconds(100))
            return ([Self.solveResponse()], 0)
        })
        let importer = RecordingImporter()
        let proxy = BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger)
        let a = try await ProxyClient.connect(to: proxy)
        let b = try await ProxyClient.connect(to: proxy)
        async let ra = a.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby", name: "a"))
        async let rb = b.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby", name: "b"))
        let (resultA, resultB) = try await (ra, rb)
        #expect(resultA.status == 0 && resultB.status == 0)
        #expect(Set(importer.imports.flatMap(\.names)) == ["a", "b"])
        #expect(fake.dials == 2)
        await a.close()
        await b.close()
    }

    @Test("A client that goes away mid-Solve cancels it at buildkitd and ends the dial")
    func cancelMidSolve() async throws {
        let fake = FakeBuildKit(handler: { _ in nil })
        let importer = RecordingImporter()
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let call = Task { try await client.call(BuildKitMessages.solvePath, Self.solveRequest(exporter: "moby")) }
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.calls.contains { $0.path == BuildKitMessages.solvePath } })
        await client.close()
        _ = try? await call.value

        #expect(try await pollUntil(timeoutSeconds: 5) { fake.resets.contains(BuildKitMessages.solvePath) })
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.finished == 1 })
        #expect(importer.imports.isEmpty)
    }

    @Test("A stream reset mid-Solve resets the call at buildkitd")
    func resetMidSolve() async throws {
        let fake = FakeBuildKit(handler: { _ in nil })
        let importer = RecordingImporter()
        let client = try await ProxyClient.connect(to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: Self.logger))

        let stream = try await client.openStream()
        let sent = Task {
            try await stream.executeThenClose { inbound, outbound in
                try await outbound.write(GRPCFrames.requestHeaders(path: BuildKitMessages.solvePath))
                try await outbound.write(GRPCFrames.data(GRPCFraming.frame(Self.solveRequest(exporter: "moby")), endStream: true))
                for try await _ in inbound {}
            }
        }
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.calls.contains { $0.path == BuildKitMessages.solvePath } })
        try? await stream.channel.close()
        _ = try? await sent.value

        #expect(try await pollUntil(timeoutSeconds: 5) { fake.resets.contains(BuildKitMessages.solvePath) })
        #expect(importer.imports.isEmpty)
        await client.close()
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.finished == 1 })
    }

    @Test("ListWorkers gets moby's host-gateway label, for --add-host x:host-gateway")
    func hostGatewayLabel() async throws {
        let record =
            W.stringField(1, "w1") + W.mapEntry(2, key: "org.mobyproject.buildkit.worker.snapshotter", value: "overlayfs")
            + W.mapEntry(2, key: BuildKitMessages.hostGatewayLabel, value: "10.0.0.1")
        let response = W.bytesField(1, record)
        let fake = FakeBuildKit(gateway: "192.168.64.1", handler: { _ in ([response], 0) })
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: fake, importer: RecordingImporter(), logger: Self.logger))

        let result = try await client.call(BuildKitMessages.listWorkersPath, Data())
        #expect(result.status == 0)
        let records = try W.fields(try #require(result.messages.first)).filter { $0.number == 1 }
        #expect(records.count == 1)
        var labels: [String: String] = [:]
        var id = ""
        for field in try W.fields(try #require(records.first?.bytes)) {
            if field.number == 1 { id = field.string ?? "" }
            if field.number == 2 {
                let (k, v) = try W.mapEntry(try #require(field.bytes))
                labels[k] = v
            }
        }
        #expect(id == "w1")
        #expect(
            labels == [
                "org.mobyproject.buildkit.worker.snapshotter": "overlayfs",
                BuildKitMessages.hostGatewayLabel: "192.168.64.1",
            ])
        await client.close()
    }

    @Test("Builder unreachable: every call fails with socktainer's hint")
    func unreachable() async throws {
        struct NoBuilder: BuildKitDialer {
            func dial(logger: Logger) async throws -> BuildKitStream {
                throw BuildKitUnavailable(underlying: "builder failed to start")
            }
        }
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: NoBuilder(), importer: RecordingImporter(), logger: Self.logger))
        let result = try await client.call("/moby.buildkit.v1.Control/ListWorkers", Data())
        #expect(result.status == 14)
        #expect(result.message.contains("builder failed to start"))
        #expect(result.message.contains("DOCKER_BUILDKIT=0"))
        await client.close()
    }
}

/// buildkitd building an image `FROM` a base it has not downloaded: `Solve` ends once the
/// gateway's `Return` came, `Evaluate` builds a ref, and the base's layer is readable only if a `StatFile` mounted it.
@Suite("BuildKit lazy base layers")
struct BuildKitLazyLayerTests {
    typealias W = ProtoWire
    static let notFound = GRPCCallError(code: 5, message: "content digest sha256:c69f: not found")

    final class LazyBase: BuildKitImageImporting, Sendable {
        let fetchable: Bool
        private let state = Mutex((fetched: false, returned: false))

        init(fetchable: Bool = true) { self.fetchable = fetchable }

        func answer(_ call: FakeCall) async -> (messages: [Data], status: Int)? {
            switch call.path {
            case BuildKitMessages.gatewayEvaluatePath:
                return ([Data()], 0)
            case BuildKitMessages.gatewayStatFilePath:
                if fetchable { state.withLock { $0.fetched = true } }
                return ([], fetchable ? 0 : 13)
            case BuildKitMessages.gatewayReturnPath:
                state.withLock { $0.returned = true }
                return ([Data()], 0)
            default:
                _ = try? await pollUntil(timeoutSeconds: 5) { self.state.withLock(\.returned) }
                return ([BuildKitGRPCProxyTests.solveResponse()], 0)
            }
        }

        func importImage(descriptorJSON: Data, exportedAs names: [String], connection: BuildKitConnection, logger: Logger) async throws {
            guard state.withLock(\.fetched) else { throw BuildKitLazyLayerTests.notFound }
        }
    }

    static func returnRequest(_ ids: [String]) -> Data {
        let refs = ids.map { W.bytesField(1, W.stringField(1, "platform-\($0)") + W.bytesField(2, W.stringField(1, $0))) }
        return W.bytesField(1, W.bytesField(4, refs.reduce(Data(), +)))
    }

    /// The ref a gateway call is for.
    static func ref(_ call: FakeCall) -> String? {
        call.messages.first.flatMap { try? W.fields($0).first { $0.number == 1 }?.string }
    }

    static func refs(_ fake: FakeBuildKit, _ path: String) -> [String] {
        fake.calls.filter { $0.path == path }.compactMap(ref).sorted()
    }

    /// Runs a build as buildx does: `Solve`, and the gateway's `Return` for its ref while it runs.
    static func build(
        _ fake: FakeBuildKit, importer: BuildKitImageImporting, exporter: String = "moby", returning request: Data
    ) async throws -> (messages: [Data], status: Int, message: String) {
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: fake, importer: importer, logger: BuildKitGRPCProxyTests.logger))
        async let solve = client.call(BuildKitMessages.solvePath, BuildKitGRPCProxyTests.solveRequest(exporter: exporter))
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.calls.contains { $0.path == BuildKitMessages.solvePath } })
        let returned = try await client.call(
            BuildKitMessages.gatewayReturnPath, metadata: [(BuildKitMessages.buildIDKey, "ref")], request)
        #expect(returned.status == 0)
        let result = try await solve
        await client.close()
        return result
    }

    @Test("The returned refs are mounted before the result is, so the import finds the base's layers")
    func fetched() async throws {
        let base = LazyBase()
        let fake = FakeBuildKit(handler: base.answer)
        let request = Self.returnRequest(["a", "b"])
        let result = try await Self.build(fake, importer: base, returning: request)
        #expect(result.status == 0)
        #expect(result.messages == [BuildKitGRPCProxyTests.solveResponse()])

        #expect(fake.calls.count == 6)
        #expect(Self.refs(fake, BuildKitMessages.gatewayEvaluatePath) == ["a", "b"])
        #expect(Self.refs(fake, BuildKitMessages.gatewayStatFilePath) == ["a", "b"])
        let stats = fake.calls.filter { $0.path == BuildKitMessages.gatewayStatFilePath }
        #expect(stats.allSatisfy { $0.messages.first?.suffix(3) == W.stringField(2, ".") })
        #expect(stats.allSatisfy { $0.headers.first(name: BuildKitMessages.buildIDKey) == "ref" })
        #expect(fake.calls.last?.path == BuildKitMessages.gatewayReturnPath)
        #expect(fake.calls.last?.messages == [request])
    }

    @Test("Each platform is built and mounted without waiting for another")
    func concurrent() async throws {
        let fakes = Mutex<FakeBuildKit?>(nil)
        let base = LazyBase()
        // Answers a gateway call only once both refs have it open.
        let fake = FakeBuildKit(handler: { call in
            if [BuildKitMessages.gatewayEvaluatePath, BuildKitMessages.gatewayStatFilePath].contains(call.path) {
                let both = try? await pollUntil(timeoutSeconds: 5) {
                    fakes.withLock { $0 }.map { fake in fake.calls.filter { $0.path == call.path }.count == 2 } ?? false
                }
                guard both == true else { return ([], 4) }
            }
            return await base.answer(call)
        })
        fakes.withLock { $0 = fake }
        defer { fakes.withLock { $0 = nil } }
        let result = try await Self.build(fake, importer: base, returning: Self.returnRequest(["a", "b"]))
        #expect(result.status == 0)
        #expect(fake.calls.last?.path == BuildKitMessages.gatewayReturnPath)
    }

    @Test("A platform that fails to build: Return goes out while the other still builds", arguments: ["a", "b"])
    func buildFailure(failing: String) async throws {
        let base = LazyBase()
        let fake = FakeBuildKit(handler: { call in
            guard [BuildKitMessages.gatewayEvaluatePath, BuildKitMessages.gatewayStatFilePath].contains(call.path) else {
                return await base.answer(call)
            }
            return Self.ref(call) == failing ? ([], 2) : nil
        })
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: fake, importer: RecordingImporter(), logger: BuildKitGRPCProxyTests.logger))
        let solve = Task { try await client.call(BuildKitMessages.solvePath, BuildKitGRPCProxyTests.solveRequest(exporter: "moby")) }
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.calls.contains { $0.path == BuildKitMessages.solvePath } })
        let returned = Task {
            try await client.call(
                BuildKitMessages.gatewayReturnPath, metadata: [(BuildKitMessages.buildIDKey, "ref")], Self.returnRequest(["a", "b"]))
        }
        #expect(try await pollUntil(timeoutSeconds: 4) { fake.calls.contains { $0.path == BuildKitMessages.gatewayReturnPath } })
        #expect(try await pollUntil(timeoutSeconds: 4) { fake.resets.count == 1 })
        #expect(Self.refs(fake, BuildKitMessages.gatewayStatFilePath).isEmpty)
        await client.close()
        _ = try? await returned.value
        _ = try? await solve.value
    }

    @Test("A platform that fails to mount does not stop the other")
    func mountFailure() async throws {
        let base = LazyBase()
        let fake = FakeBuildKit(handler: { call in
            guard call.path == BuildKitMessages.gatewayStatFilePath else { return await base.answer(call) }
            if Self.ref(call) == "a" { return ([], 13) }
            try? await Task.sleep(for: .milliseconds(300))
            return await base.answer(call)
        })
        let result = try await Self.build(fake, importer: base, returning: Self.returnRequest(["a", "b"]))
        #expect(result.status == 0)
        #expect(fake.resets.isEmpty)
    }

    @Test("Layers that can't be fetched: the import's error, with the reason")
    func notFetched() async throws {
        let base = LazyBase(fetchable: false)
        let fake = FakeBuildKit(handler: base.answer)
        let result = try await Self.build(fake, importer: base, returning: Self.returnRequest(["a"]))
        #expect(result.status == 13)
        #expect(
            result.message
                == "socktainer: importing the image failed: \(Self.notFound) (fetching its layers failed: gRPC status 13: )")
    }

    @Test("A failed fetch alone does not fail the build")
    func fetchFailureIgnored() async throws {
        let base = LazyBase(fetchable: false)
        let fake = FakeBuildKit(handler: base.answer)
        let result = try await Self.build(fake, importer: RecordingImporter(), returning: Self.returnRequest(["a"]))
        #expect(result.status == 0)
    }

    @Test("Nothing is mounted for a scratch image, a failed build or another exporter")
    func nothingToFetch() async throws {
        let failed = W.bytesField(2, W.varintField(1, 2) + W.stringField(2, "failed"))
        for (exporter, request) in [("moby", W.bytesField(1, W.bytesField(3, Data()))), ("moby", failed), ("local", Self.returnRequest(["a"]))] {
            let base = LazyBase()
            let fake = FakeBuildKit(handler: base.answer)
            _ = try await Self.build(fake, importer: RecordingImporter(), exporter: exporter, returning: request)
            #expect(fake.calls.map(\.path) == [BuildKitMessages.solvePath, BuildKitMessages.gatewayReturnPath])
            #expect(fake.calls.last?.messages == [request])
        }
    }

    @Test(
        "A Return reset by the client during the fetch resets every open call",
        arguments: [BuildKitMessages.gatewayEvaluatePath, BuildKitMessages.gatewayStatFilePath])
    func cancelled(during path: String) async throws {
        let fake = FakeBuildKit(handler: { call in
            call.path == BuildKitMessages.gatewayEvaluatePath && call.path != path ? ([Data()], 0) : nil
        })
        let client = try await ProxyClient.connect(
            to: BuildKitGRPCProxy(dialer: fake, importer: RecordingImporter(), logger: BuildKitGRPCProxyTests.logger))
        let solve = Task { try await client.call(BuildKitMessages.solvePath, BuildKitGRPCProxyTests.solveRequest(exporter: "moby")) }
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.calls.contains { $0.path == BuildKitMessages.solvePath } })

        let stream = try await client.openStream()
        let returned = Task {
            try await stream.executeThenClose { inbound, outbound in
                try await outbound.write(
                    GRPCFrames.requestHeaders(
                        path: BuildKitMessages.gatewayReturnPath, metadata: [(BuildKitMessages.buildIDKey, "ref")]))
                try await outbound.write(GRPCFrames.data(GRPCFraming.frame(Self.returnRequest(["a", "b"])), endStream: true))
                for try await _ in inbound {}
            }
        }
        #expect(try await pollUntil(timeoutSeconds: 5) { Self.refs(fake, path) == ["a", "b"] })
        try? await stream.channel.close()
        _ = try? await returned.value
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.resets.filter { $0 == path }.count == 2 })

        await client.close()
        _ = try? await solve.value
        #expect(!fake.calls.contains { $0.path == BuildKitMessages.gatewayReturnPath })
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.finished == 1 })
    }
}

@Suite("BuildKit /session proxy")
struct BuildKitSessionProxyTests {
    @Test("Bytes go both ways as BytesMessages, with the session headers as metadata")
    func echo() async throws {
        let fake = FakeBuildKit(handler: { _ in nil })
        var a: [CInt] = [0, 0]
        var b: [CInt] = [0, 0]
        #expect(Darwin.pipe(&a) == 0 && Darwin.pipe(&b) == 0)
        let serverSide = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .takingOwnershipOfDescriptors(input: a[0], output: b[1]).get()
        let proxy = BuildKitSessionProxy(dialer: fake, logger: Logger(label: "test.session"))
        try await serverSide.eventLoop.flatSubmit {
            proxy.serve(channel: serverSide, metadata: [("x-docker-expose-session-uuid", "u1")])
        }.get()

        let client = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .takingOwnershipOfDescriptors(input: b[0], output: a[1]) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
            }
        let echoed = try await client.executeThenClose { inbound, outbound in
            try await outbound.write(ByteBuffer(string: "hello"))
            var received = ""
            for try await chunk in inbound {
                received += String(buffer: chunk)
                if received.count >= 5 { break }
            }
            return received
        }
        #expect(echoed == "hello")
        #expect(try await pollUntil(timeoutSeconds: 5) { fake.finished == 1 })
        let call = try #require(fake.calls.first { $0.path == BuildKitMessages.sessionPath })
        #expect(call.headers.first(name: "x-docker-expose-session-uuid") == "u1")
        #expect(call.messages == [BuildKitMessages.bytesMessage(Data("hello".utf8))])
    }
}
