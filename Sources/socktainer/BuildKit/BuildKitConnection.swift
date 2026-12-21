import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Vapor

typealias H2Stream = NIOAsyncChannel<HTTP2Frame.FramePayload, HTTP2Frame.FramePayload>

/// HTTP/2 (h2c) to buildkitd over a `BuildKitStream`.
final class BuildKitConnection: Sendable {
    let channel: Channel
    private let multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<Void>
    private let finish: @Sendable () async -> Void

    private init(channel: Channel, multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<Void>, finish: @escaping @Sendable () async -> Void) {
        self.channel = channel
        self.multiplexer = multiplexer
        self.finish = finish
    }

    typealias Pipeline = (Channel, NIOHTTP2Handler.AsyncStreamMultiplexer<Void>)

    static func open(dialer: BuildKitDialer, eventLoop: EventLoop, logger: Logger) async throws -> BuildKitConnection {
        try await open(stream: dialer.dial(logger: logger), eventLoop: eventLoop)
    }

    /// `configure` and `closeDescriptor` are for tests.
    static func open(
        stream: BuildKitStream, eventLoop: EventLoop,
        configure: @escaping @Sendable (Channel) -> EventLoopFuture<Pipeline> = { channel in
            channel.configureAsyncHTTP2Pipeline(mode: .client) { streamChannel in
                streamChannel.eventLoop.makeSucceededVoidFuture()
            }.map { (channel, $0) }
        },
        closeDescriptor: (CInt) -> Void = { Darwin.close($0) }
    ) async throws -> BuildKitConnection {
        // NIO owns the fds once it made the channel, the only one `configure` gets, and
        // closes them with it on a later failure.
        let taken = Taken()
        do {
            let (channel, multiplexer) = try await NIOPipeBootstrap(group: eventLoop).takingOwnershipOfDescriptors(
                input: stream.input,
                output: stream.output
            ) { channel in
                taken.value.store(true, ordering: .relaxed)
                return configure(channel)
            }
            return BuildKitConnection(channel: channel, multiplexer: multiplexer, finish: stream.finish)
        } catch {
            if !taken.value.load(ordering: .relaxed) {
                closeDescriptor(stream.input)
                closeDescriptor(stream.output)
            }
            await stream.finish()
            throw BuildKitUnavailable(underlying: "\(error)")
        }
    }

    private final class Taken: Sendable {
        let value = Atomic<Bool>(false)
    }

    func openStream() async throws -> H2Stream {
        try await multiplexer.openStream { channel in
            channel.eventLoop.makeCompletedFuture {
                try H2Stream(wrappingChannelSynchronously: channel)
            }
        }
    }

    /// A unary call whose response is not needed; throws its status if it isn't 0. The call is
    /// reset once `resetWhen` completes.
    func call(_ path: String, metadata: [(String, String)], message: Data, resetWhen: EventLoopFuture<Void>) async throws {
        let stream = try await openStream()
        resetWhen.whenComplete { _ in stream.channel.close(promise: nil) }
        try await stream.executeThenClose { inbound, outbound in
            try await outbound.write(GRPCFrames.requestHeaders(path: path, metadata: metadata))
            try await outbound.write(GRPCFrames.data(GRPCFraming.frame(message), endStream: true))
            for try await frame in inbound {
                guard case .headers(let headers) = frame, let status = GRPCFrames.status(of: headers.headers) else { continue }
                guard status.code == 0 else { throw GRPCCallError(code: status.code, message: status.message) }
                return
            }
            throw CancellationError()
        }
    }

    /// Closes the connection and reaps its carrier.
    func close() async {
        try? await channel.close()
        await finish()
    }
}

/// One `BuildKitConnection` per client connection, dialed on first use. A failed dial is
/// kept, so the streams of one connection do not each start the builder.
actor BuildKitConnectionHolder {
    private let dialer: BuildKitDialer
    private let eventLoop: EventLoop
    private let logger: Logger
    private let client: Channel?
    private var task: Task<BuildKitConnection, Error>?
    private var closed = false

    /// `client`, if given, is closed when buildkitd goes away, so that buildx dials again.
    init(dialer: BuildKitDialer, eventLoop: EventLoop, logger: Logger, closing client: Channel? = nil) {
        self.dialer = dialer
        self.eventLoop = eventLoop
        self.logger = logger
        self.client = client
    }

    func get() async throws -> BuildKitConnection {
        if closed { throw BuildKitUnavailable(underlying: "connection closed") }
        if let task { return try await task.value }
        let task = Task { [dialer, eventLoop, logger, client] in
            let connection = try await BuildKitConnection.open(dialer: dialer, eventLoop: eventLoop, logger: logger)
            if let client {
                connection.channel.closeFuture.whenComplete { _ in client.close(promise: nil) }
            }
            return connection
        }
        self.task = task
        return try await task.value
    }

    func close() async {
        closed = true
        if let connection = try? await task?.value {
            await connection.close()
        }
    }
}

/// gRPC helpers on HTTP/2 frames.
enum GRPCFrames {
    static func requestHeaders(path: String, metadata: [(String, String)] = []) -> HTTP2Frame.FramePayload {
        var headers = HPACKHeaders()
        headers.add(name: ":method", value: "POST")
        headers.add(name: ":scheme", value: "http")
        headers.add(name: ":path", value: path)
        headers.add(name: ":authority", value: "buildkitd")
        headers.add(name: "content-type", value: "application/grpc")
        headers.add(name: "te", value: "trailers")
        for (name, value) in metadata {
            headers.add(name: name.lowercased(), value: value)
        }
        return .headers(.init(headers: headers))
    }

    static func data(_ bytes: Data, endStream: Bool = false) -> HTTP2Frame.FramePayload {
        .data(.init(data: .byteBuffer(ByteBuffer(bytes: bytes)), endStream: endStream))
    }

    /// A trailers-only response: the whole answer to a call that failed before it started.
    static func errorResponse(code: Int, message: String) -> HTTP2Frame.FramePayload {
        var headers = HPACKHeaders()
        headers.add(name: ":status", value: "200")
        headers.add(name: "content-type", value: "application/grpc")
        headers.add(contentsOf: statusHeaders(code: code, message: message))
        return .headers(.init(headers: headers, endStream: true))
    }

    static func errorTrailers(code: Int, message: String) -> HTTP2Frame.FramePayload {
        .headers(.init(headers: statusHeaders(code: code, message: message), endStream: true))
    }

    private static func statusHeaders(code: Int, message: String) -> HPACKHeaders {
        HPACKHeaders([("grpc-status", "\(code)"), ("grpc-message", percentEncode(message))])
    }

    /// gRPC's grpc-message encoding: printable ASCII except `%` stays, the rest is %XX.
    static func percentEncode(_ message: String) -> String {
        var out = ""
        for byte in message.utf8 {
            if byte >= 0x20 && byte <= 0x7e && byte != 0x25 {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func percentDecode(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }

    static func isEndStream(_ payload: HTTP2Frame.FramePayload) -> Bool {
        switch payload {
        case .headers(let h): return h.endStream
        case .data(let d): return d.endStream
        default: return false
        }
    }

    static func bytes(of payload: HTTP2Frame.FramePayload.Data) -> Data {
        switch payload.data {
        case .byteBuffer(var buffer): return buffer.readData(length: buffer.readableBytes) ?? Data()
        case .fileRegion: return Data()
        }
    }

    /// grpc-status of trailers (or a trailers-only response); nil if absent.
    static func status(of headers: HPACKHeaders) -> (code: Int, message: String)? {
        guard let code = headers.first(name: "grpc-status").flatMap(Int.init) else { return nil }
        return (code, percentDecode(headers.first(name: "grpc-message") ?? ""))
    }
}

struct GRPCCallError: Error, CustomStringConvertible {
    let code: Int
    let message: String
    var description: String { "gRPC status \(code): \(message)" }
}
