import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import Synchronization
import Vapor

/// Imports the image a rewritten `Solve` exported.
protocol BuildKitImageImporting: Sendable {
    func importImage(descriptorJSON: Data, exportedAs names: [String], connection: BuildKitConnection, logger: Logger) async throws
}

/// `/grpc`: serves HTTP/2 on the hijacked connection and forwards every stream to
/// buildkitd, rewriting `Solve` and importing its image before it answers. BuildKit leaves the
/// layers of an unused base image in the registry and exports the image without them, so the
/// proxy has them fetched when the client returns the build's result (`returnResult`).
struct BuildKitGRPCProxy: Sendable {
    let dialer: BuildKitDialer
    let importer: BuildKitImageImporting
    let logger: Logger

    /// Installs HTTP/2 on `channel` (raw bytes after the 101) and serves it until it closes.
    func serve(channel: Channel) -> EventLoopFuture<Void> {
        channel.configureAsyncHTTP2Pipeline(mode: .server) { stream in
            stream.eventLoop.makeCompletedFuture {
                try stream.pipeline.syncOperations.addHandler(EndStreamWritten())
                return try H2Stream(wrappingChannelSynchronously: stream)
            }
        }.map { multiplexer in
            let holder = BuildKitConnectionHolder(dialer: dialer, eventLoop: channel.eventLoop, logger: logger, closing: channel)
            Task {
                await serve(streams: multiplexer.inbound, holder: holder)
            }
        }
    }

    func serve(streams: NIOHTTP2AsyncSequence<H2Stream>, holder: BuildKitConnectionHolder) async {
        let builds = ImageBuilds()
        await withDiscardingTaskGroup { group in
            do {
                for try await stream in streams {
                    group.addTask {
                        await proxy(stream: stream, holder: holder, builds: builds)
                    }
                }
            } catch {
                logger.debug("BuildKit proxy: client connection ended: \(error)")
            }
            // The client is gone: cancel what is still running and close buildkitd's side.
            group.cancelAll()
            await holder.close()
        }
    }

    private func proxy(stream: H2Stream, holder: BuildKitConnectionHolder, builds: ImageBuilds) async {
        do {
            let ended = try await stream.channel.pipeline.handler(type: EndStreamWritten.self).get()
            try await stream.executeThenClose { inbound, outbound in
                var requestFrames = inbound.makeAsyncIterator()
                guard let head = try await requestFrames.next(), case .headers(let headers) = head else { return }
                let path = headers.headers.first(name: ":path") ?? ""

                let connection: BuildKitConnection
                do {
                    connection = try await holder.get()
                } catch {
                    logger.error("BuildKit proxy: \(path): \(error)")
                    try await outbound.write(GRPCFrames.errorResponse(code: 14, message: "\(error)"))
                    await ended.settled(on: stream.channel.eventLoop)
                    return
                }
                let upstream = try await connection.openStream()
                // A client reset (or a closed client) resets the call at buildkitd.
                stream.channel.closeFuture.whenComplete { _ in upstream.channel.close(promise: nil) }
                try await upstream.executeThenClose { upstreamInbound, upstreamOutbound in
                    if path == BuildKitMessages.solvePath {
                        try await solve(
                            head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
                            upstreamOutbound: upstreamOutbound, outbound: outbound, connection: connection, builds: builds)
                    } else if path == BuildKitMessages.gatewayReturnPath,
                        let build = headers.headers.first(name: BuildKitMessages.buildIDKey), builds.contains(build)
                    {
                        try await returnResult(
                            of: build, head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
                            upstreamOutbound: upstreamOutbound, outbound: outbound, connection: connection, builds: builds,
                            clientClosed: stream.channel.closeFuture)
                    } else if path == BuildKitMessages.listWorkersPath {
                        try await listWorkers(
                            head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
                            upstreamOutbound: upstreamOutbound, outbound: outbound)
                    } else {
                        try await upstreamOutbound.write(head)
                        try await withThrowingDiscardingTaskGroup { group in
                            group.addTask {
                                var responseFrames = upstreamInbound.makeAsyncIterator()
                                try await Self.copy(from: &responseFrames, to: outbound)
                                // Once the response is out, stop reading the request.
                                await ended.settled(on: stream.channel.eventLoop)
                                stream.channel.close(promise: nil)
                            }
                            if !GRPCFrames.isEndStream(head) {
                                try await Self.copy(from: &requestFrames, to: upstreamOutbound)
                            }
                        }
                    }
                }
                // Closing resets the stream: the frames that end it must be out by then.
                await ended.settled(on: stream.channel.eventLoop)
            }
        } catch {
            logger.debug("BuildKit proxy: stream ended: \(error)")
        }
    }

    private static func copy(
        from frames: inout NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>.AsyncIterator,
        to writer: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>
    ) async throws {
        while let frame = try await frames.next() {
            switch frame {
            case .headers, .data:
                try await writer.write(frame)
                if GRPCFrames.isEndStream(frame) { return }
            default:
                continue
            }
        }
        throw CancellationError()  // ended without END_STREAM: reset
    }

    /// A unary call whose request (`rewriteRequest`) or response (`rewriteResponse`, given the
    /// framed body of a successful response) socktainer changes. The response is held until
    /// `rewriteResponse` returns; if it throws, the call fails with its status.
    private func unary(
        head: HTTP2Frame.FramePayload,
        requestFrames: inout NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>.AsyncIterator,
        upstreamInbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>,
        upstreamOutbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        outbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        rewriteRequest: (Data) async -> Data,
        rewriteResponse: (Data) async throws -> Data
    ) async throws {
        var body = Data()
        var ended = GRPCFrames.isEndStream(head)
        while !ended, let frame = try await requestFrames.next() {
            guard case .data(let data) = frame else {
                ended = GRPCFrames.isEndStream(frame)
                continue
            }
            body += GRPCFrames.bytes(of: data)
            ended = data.endStream
        }
        guard ended else { throw CancellationError() }

        let request = await rewriteRequest(body)
        try await upstreamOutbound.write(head)
        try await upstreamOutbound.write(GRPCFrames.data(request, endStream: true))

        var responseFrames = upstreamInbound.makeAsyncIterator()
        var responseBody = Data()
        while let frame = try await responseFrames.next() {
            switch frame {
            case .headers(let headers) where !headers.endStream:
                try await outbound.write(frame)
            case .headers(let trailers):
                if GRPCFrames.status(of: trailers.headers)?.code == 0 {
                    do {
                        responseBody = try await rewriteResponse(responseBody)
                    } catch let error as GRPCCallError {
                        try await outbound.write(GRPCFrames.errorTrailers(code: error.code, message: error.message))
                        return
                    }
                }
                if !responseBody.isEmpty {
                    try await outbound.write(GRPCFrames.data(responseBody))
                }
                try await outbound.write(frame)
                return
            case .data(let data):
                responseBody += GRPCFrames.bytes(of: data)
                if data.endStream {
                    // No trailers: not valid gRPC; pass it on.
                    try await outbound.write(GRPCFrames.data(responseBody, endStream: true))
                    return
                }
            default:
                continue
            }
        }
        throw CancellationError()
    }

    /// `Solve`: the request is rewritten and the image imported before the answer.
    private func solve(
        head: HTTP2Frame.FramePayload,
        requestFrames: inout NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>.AsyncIterator,
        upstreamInbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>,
        upstreamOutbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        outbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        connection: BuildKitConnection,
        builds: ImageBuilds
    ) async throws {
        var export: [String]?
        var build: String?
        defer { build.map(builds.remove) }
        try await unary(
            head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
            upstreamOutbound: upstreamOutbound, outbound: outbound,
            rewriteRequest: { body in
                let (rewritten, found) = Self.rewriteSolveBody(body, logger: logger)
                export = found
                if found != nil, let ref = Self.singleMessage(body).flatMap({ try? BuildKitMessages.solveRef($0) }) {
                    build = ref
                    builds.add(ref)
                }
                return rewritten
            },
            rewriteResponse: { body in
                guard let export else { return body }
                do {
                    try await importResult(body, exportedAs: export, connection: connection)
                } catch {
                    logger.error("BuildKit proxy: import failed: \(error)")
                    let fetch = build.flatMap(builds.fetchFailure).map { " (fetching its layers failed: \($0))" } ?? ""
                    throw GRPCCallError(code: 13, message: "socktainer: importing the image failed: \(error)\(fetch)")
                }
                return body
            })
    }

    /// The gateway's `Return`, with which buildx ends an image build: `fetchLayers` first, then
    /// the request as it is. A failed fetch is reported only if the import then fails.
    private func returnResult(
        of build: String,
        head: HTTP2Frame.FramePayload,
        requestFrames: inout NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>.AsyncIterator,
        upstreamInbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>,
        upstreamOutbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        outbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        connection: BuildKitConnection,
        builds: ImageBuilds,
        clientClosed: EventLoopFuture<Void>
    ) async throws {
        try await unary(
            head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
            upstreamOutbound: upstreamOutbound, outbound: outbound,
            rewriteRequest: { body in
                let refs = Self.singleMessage(body).flatMap { try? BuildKitMessages.returnedRefs($0) } ?? []
                await fetchLayers(of: refs, build: build, connection: connection, builds: builds, clientClosed: clientClosed)
                return body
            },
            rewriteResponse: { $0 })
    }

    /// Builds each ref (`Evaluate`), then has buildkitd stat its root. That mounts the ref, which
    /// downloads the layers still in the registry with the client's session, as a `RUN` on them
    /// would; one already unpacked is only mounted. The refs are lazy, so all are requested at
    /// once, as buildkitd builds them after `Return`.
    ///
    /// Resetting a call stops the steps only it waits for, and `Return` would start them over. So
    /// the others are reset only if a ref fails to build: buildkitd keeps that error and fails the
    /// build with it on `Return`. A failed mount leaves them running.
    private func fetchLayers(
        of refs: [String], build: String, connection: BuildKitConnection, builds: ImageBuilds, clientClosed: EventLoopFuture<Void>
    ) async {
        let metadata = [(BuildKitMessages.buildIDKey, build)]
        await withTaskGroup(of: Bool.self) { group in
            for ref in refs {
                group.addTask {
                    do {
                        try await connection.call(
                            BuildKitMessages.gatewayEvaluatePath, metadata: metadata,
                            message: BuildKitMessages.evaluateRequest(ref: ref), resetWhen: clientClosed)
                    } catch {
                        return false
                    }
                    do {
                        try await connection.call(
                            BuildKitMessages.gatewayStatFilePath, metadata: metadata,
                            message: BuildKitMessages.statFileRequest(ref: ref, path: "."), resetWhen: clientClosed)
                    } catch {
                        // Anything but a status: the call was reset, or buildkitd is gone.
                        logger.log(
                            level: error is GRPCCallError ? .warning : .debug,
                            "BuildKit proxy: fetching the layers of build \(build) failed: \(error)")
                        builds.fetchFailed(build, "\(error)")
                    }
                    return true
                }
            }
            for await built in group where !built {
                group.cancelAll()
            }
        }
    }

    /// `ListWorkers`: adds moby's host-gateway label, which buildx's docker driver reads for
    /// `--add-host x:host-gateway`.
    private func listWorkers(
        head: HTTP2Frame.FramePayload,
        requestFrames: inout NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>.AsyncIterator,
        upstreamInbound: NIOAsyncChannelInboundStream<HTTP2Frame.FramePayload>,
        upstreamOutbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>,
        outbound: NIOAsyncChannelOutboundWriter<HTTP2Frame.FramePayload>
    ) async throws {
        let gateway = await dialer.hostGatewayIP(logger: logger)
        try await unary(
            head: head, requestFrames: &requestFrames, upstreamInbound: upstreamInbound,
            upstreamOutbound: upstreamOutbound, outbound: outbound,
            rewriteRequest: { $0 },
            rewriteResponse: { body in
                guard let gateway else { return body }
                return Self.addHostGatewayLabel(body, gateway: gateway, logger: logger)
            })
    }

    static func addHostGatewayLabel(_ body: Data, gateway: String, logger: Logger) -> Data {
        rewriteSingleMessage(body, "ListWorkers response", logger: logger) {
            try BuildKitMessages.addWorkerLabel($0, key: BuildKitMessages.hostGatewayLabel, value: gateway)
        }
    }

    static func rewriteSolveBody(_ body: Data, logger: Logger) -> (body: Data, export: [String]?) {
        var export: [String]?
        let rewritten = rewriteSingleMessage(body, "Solve request", logger: logger) {
            let (request, found) = try BuildKitMessages.rewriteSolveRequest($0)
            export = found
            return request
        }
        return (rewritten, export)
    }

    /// The message in the framed `body`; nil if it isn't exactly one.
    private static func singleMessage(_ body: Data) -> Data? {
        var buffer = body
        guard let messages = try? GRPCFraming.takeMessages(from: &buffer), messages.count == 1, buffer.isEmpty else { return nil }
        return messages[0]
    }

    /// The framed `body` with its message rewritten; unchanged if it isn't a single message or `rewrite` fails.
    private static func rewriteSingleMessage(_ body: Data, _ name: String, logger: Logger, _ rewrite: (Data) throws -> Data) -> Data {
        var buffer = body
        do {
            let messages = try GRPCFraming.takeMessages(from: &buffer)
            guard messages.count == 1, buffer.isEmpty else { return body }
            return GRPCFraming.frame(try rewrite(messages[0]))
        } catch {
            logger.warning("BuildKit proxy: \(name) not rewritten: \(error)")
            return body
        }
    }

    private func importResult(_ responseBody: Data, exportedAs names: [String], connection: BuildKitConnection) async throws {
        var buffer = responseBody
        guard let message = try GRPCFraming.takeMessages(from: &buffer).first else {
            throw BuildKitImportError("empty Solve response")
        }
        let response = try BuildKitMessages.solveExporterResponse(message)
        guard let encoded = response["containerimage.descriptor"], let descriptor = Data(base64Encoded: encoded) else {
            throw BuildKitImportError("no containerimage.descriptor in the exporter response")
        }
        try await importer.importImage(descriptorJSON: descriptor, exportedAs: names, connection: connection, logger: logger)
    }
}

/// The running builds of a client connection whose image socktainer imports, by `Solve` ref,
/// with why fetching their layers failed.
final class ImageBuilds: Sendable {
    private let builds = Mutex<[String: String?]>([:])

    func add(_ ref: String) { builds.withLock { $0[ref] = .some(nil) } }
    func remove(_ ref: String) { builds.withLock { _ = $0.removeValue(forKey: ref) } }
    func contains(_ ref: String) -> Bool { builds.withLock { $0.keys.contains(ref) } }
    func fetchFailed(_ ref: String, _ reason: String) { builds.withLock { _ = $0.updateValue(reason, forKey: ref) } }
    func fetchFailure(_ ref: String) -> String? { builds.withLock { $0[ref] ?? nil } }
}

/// Completes once the frame that ends its stream went out, or the stream closed. HTTP/2 holds
/// frames the peer's flow-control window can't take yet; closing the stream before then resets
/// it and drops them, trailers included. Used on its stream's event loop only.
final class EndStreamWritten: ChannelOutboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias OutboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    private var written: EventLoopPromise<Void>?

    func handlerAdded(context: ChannelHandlerContext) {
        written = context.eventLoop.makePromise()
    }

    /// The stream closed.
    func handlerRemoved(context: ChannelHandlerContext) {
        settle()
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard GRPCFrames.isEndStream(unwrapOutboundIn(data)) else {
            context.write(data, promise: promise)
            return
        }
        let done = context.eventLoop.makePromise(of: Void.self)
        done.futureResult.whenComplete { _ in self.settle() }
        done.futureResult.cascade(to: promise)
        context.write(data, promise: done)
    }

    private func settle() {
        written?.succeed()
        written = nil
    }

    /// Call once a frame ending the stream was handed to the stream's writer.
    func settled(on eventLoop: EventLoop) async {
        try? await eventLoop.flatSubmit { self.written?.futureResult ?? eventLoop.makeSucceededVoidFuture() }.get()
    }
}

struct BuildKitImportError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
