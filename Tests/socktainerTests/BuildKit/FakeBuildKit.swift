import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Vapor

@testable import socktainer

/// A gRPC call as the fake buildkitd saw it.
struct FakeCall: Sendable {
    let path: String
    let headers: HPACKHeaders
    let messages: [Data]
}

/// What the fake buildkitd answers: response messages and a grpc-status, or `nil` to never answer.
typealias FakeHandler = @Sendable (FakeCall) async -> (messages: [Data], status: Int)?

/// An in-process buildkitd stand-in behind a `BuildKitDialer`: each dial gets its own HTTP/2
/// server over a pipe pair. `Control/Session` echoes each `BytesMessage`.
final class FakeBuildKit: BuildKitDialer, @unchecked Sendable {
    let handler: FakeHandler
    private let state = Mutex(State())

    struct State {
        var dials = 0
        var finished = 0
        var calls: [FakeCall] = []
        var resets: [String] = []
        var servers: [Channel] = []
    }

    let gateway: String?

    init(gateway: String? = nil, handler: @escaping FakeHandler) {
        self.gateway = gateway
        self.handler = handler
    }

    func hostGatewayIP(logger: Logger) async -> String? { gateway }

    var dials: Int { state.withLock { $0.dials } }
    var finished: Int { state.withLock { $0.finished } }
    var calls: [FakeCall] { state.withLock { $0.calls } }
    /// Paths of calls whose client reset or left them unanswered.
    var resets: [String] { state.withLock { $0.resets } }

    func dial(logger: Logger) async throws -> BuildKitStream {
        let toProxy = try Self.pipe()
        let fromProxy = try Self.pipe()
        let server = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton).takingOwnershipOfDescriptors(
            input: fromProxy.read, output: toProxy.write
        ) { channel in
            channel.configureAsyncHTTP2Pipeline(mode: .server) { stream in
                stream.eventLoop.makeCompletedFuture { try H2Stream(wrappingChannelSynchronously: stream) }
            }.map { (channel, $0) }
        }
        state.withLock {
            $0.dials += 1
            $0.servers.append(server.0)
        }
        Task { await self.serve(server.1.inbound) }
        let serverChannel = server.0
        return BuildKitStream(
            input: toProxy.read, output: fromProxy.write,
            finish: { [self] in
                // The proxy closed its ends; the fake's side closes on EOF.
                try? await serverChannel.closeFuture.get()
                self.state.withLock { $0.finished += 1 }
            })
    }

    private static func pipe() throws -> (read: CInt, write: CInt) {
        var fds: [CInt] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        return (fds[0], fds[1])
    }

    private func serve(_ streams: NIOHTTP2AsyncSequence<H2Stream>) async {
        await withDiscardingTaskGroup { group in
            do {
                for try await stream in streams {
                    group.addTask { await self.handle(stream) }
                }
            } catch {}
        }
    }

    private func handle(_ stream: H2Stream) async {
        var path = ""
        do {
            try await stream.executeThenClose { inbound, outbound in
                var headers = HPACKHeaders()
                var buffer = Data()
                var messages: [Data] = []
                var frames = inbound.makeAsyncIterator()
                while let frame = try await frames.next() {
                    switch frame {
                    case .headers(let h):
                        headers = h.headers
                        path = h.headers.first(name: ":path") ?? ""
                        if path == BuildKitMessages.sessionPath {
                            var responseHeaders = HPACKHeaders()
                            responseHeaders.add(name: ":status", value: "200")
                            responseHeaders.add(name: "content-type", value: "application/grpc")
                            try await outbound.write(.headers(.init(headers: responseHeaders)))
                        }
                    case .data(let d):
                        buffer += GRPCFrames.bytes(of: d)
                        let new = try GRPCFraming.takeMessages(from: &buffer)
                        if path == BuildKitMessages.sessionPath {
                            for message in new {
                                try await outbound.write(GRPCFrames.data(GRPCFraming.frame(message)))
                            }
                        }
                        messages += new
                    default:
                        continue
                    }
                    if GRPCFrames.isEndStream(frame) { break }
                }
                let call = FakeCall(path: path, headers: headers, messages: messages)
                state.withLock { $0.calls.append(call) }
                if path == BuildKitMessages.sessionPath {
                    try await outbound.write(Self.trailers(0))
                    return
                }
                guard let answer = await handler(call) else {
                    // Hold the call until the client resets it.
                    while try await frames.next() != nil {}
                    throw CancellationError()
                }
                var responseHeaders = HPACKHeaders()
                responseHeaders.add(name: ":status", value: "200")
                responseHeaders.add(name: "content-type", value: "application/grpc")
                try await outbound.write(.headers(.init(headers: responseHeaders)))
                for message in answer.messages {
                    try await outbound.write(GRPCFrames.data(GRPCFraming.frame(message)))
                }
                try await outbound.write(Self.trailers(answer.status))
            }
        } catch {
            state.withLock { $0.resets.append(path) }
        }
    }

    static func trailers(_ status: Int) -> HTTP2Frame.FramePayload {
        var trailers = HPACKHeaders()
        trailers.add(name: "grpc-status", value: "\(status)")
        return .headers(.init(headers: trailers, endStream: true))
    }
}

/// A gRPC client of the proxy over a pipe pair, as buildx is over the hijacked connection.
struct ProxyClient: Sendable {
    let channel: Channel
    let multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<Void>

    /// Starts `proxy` on one end of a pipe pair and connects a client to the other.
    static func connect(
        to proxy: BuildKitGRPCProxy, configuration: NIOHTTP2Handler.Configuration = .init()
    ) async throws -> ProxyClient {
        var a: [CInt] = [0, 0]
        var b: [CInt] = [0, 0]
        guard Darwin.pipe(&a) == 0, Darwin.pipe(&b) == 0 else { throw POSIXError(.EMFILE) }
        let server = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .takingOwnershipOfDescriptors(input: a[0], output: b[1]).get()
        try await server.eventLoop.flatSubmit { proxy.serve(channel: server) }.get()
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let acked = eventLoop.makePromise(of: Void.self)
        let (channel, multiplexer) = try await NIOPipeBootstrap(group: eventLoop)
            .takingOwnershipOfDescriptors(input: b[0], output: a[1]) { channel in
                channel.configureAsyncHTTP2Pipeline(mode: .client, streamDelegate: nil, configuration: configuration) {
                    $0.eventLoop.makeSucceededVoidFuture()
                }.flatMapThrowing {
                    try channel.pipeline.syncOperations.addHandler(SettingsAcked(acked))
                    return (channel, $0)
                }
            }
        // On the ACK of a smaller initial window, swift-nio-http2 lowers the target window of the
        // open streams by the difference, below 0 for a small target. They then never send
        // WINDOW_UPDATE, so open streams only after it.
        try await acked.futureResult.get()
        return ProxyClient(channel: channel, multiplexer: multiplexer)
    }

    func openStream() async throws -> H2Stream {
        try await multiplexer.openStream { channel in
            channel.eventLoop.makeCompletedFuture { try H2Stream(wrappingChannelSynchronously: channel) }
        }
    }

    /// A unary call: the response messages and grpc-status (with message).
    func call(_ path: String, metadata: [(String, String)] = [], _ request: Data) async throws -> (messages: [Data], status: Int, message: String) {
        let stream = try await openStream()
        return try await stream.executeThenClose { inbound, outbound in
            try await outbound.write(GRPCFrames.requestHeaders(path: path, metadata: metadata))
            try await outbound.write(GRPCFrames.data(GRPCFraming.frame(request), endStream: true))
            var buffer = Data()
            for try await frame in inbound {
                switch frame {
                case .data(let d):
                    buffer += GRPCFrames.bytes(of: d)
                case .headers(let h):
                    if let status = GRPCFrames.status(of: h.headers) {
                        return (try GRPCFraming.takeMessages(from: &buffer), status.code, status.message)
                    }
                default:
                    continue
                }
            }
            throw CancellationError()
        }
    }

    func close() async {
        try? await channel.close()
    }
}

/// Completes once the peer acknowledged this end's SETTINGS, or the connection closed.
private final class SettingsAcked: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTP2Frame

    private let acked: EventLoopPromise<Void>

    init(_ acked: EventLoopPromise<Void>) {
        self.acked = acked
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .settings(.ack) = unwrapInboundIn(data).payload { acked.succeed() }
        context.fireChannelRead(data)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        acked.fail(ChannelError.eof)
    }
}

/// Records imports; fails when told to.
final class RecordingImporter: BuildKitImageImporting, @unchecked Sendable {
    private let state = Mutex<[(descriptor: Data, names: [String])]>([])
    let failure: String?

    init(failure: String? = nil) {
        self.failure = failure
    }

    var imports: [(descriptor: Data, names: [String])] { state.withLock { $0 } }

    func importImage(descriptorJSON: Data, exportedAs names: [String], connection: BuildKitConnection, logger: Logger) async throws {
        state.withLock { $0.append((descriptorJSON, names)) }
        if let failure { throw BuildKitImportError(failure) }
    }
}

extension ProtoWire {
    static func varintField(_ number: Int, _ value: UInt64) -> Data {
        varint(UInt64(number) << 3) + varint(value)
    }
}
