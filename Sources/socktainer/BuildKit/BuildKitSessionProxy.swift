import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import Vapor

/// `/session`: the client's session, as raw bytes after the 101, carried to buildkitd
/// in `Control/Session` as `BytesMessage`s, with its `X-Docker-Expose-Session-*` headers as
/// metadata (moby's `session.Manager.HandleHTTPRequest`, BuildKit's `grpchijack`).
struct BuildKitSessionProxy: Sendable {
    static let headerPrefix = "x-docker-expose-session-"

    let dialer: BuildKitDialer
    let logger: Logger

    static func metadata(from headers: HTTPHeaders) -> [(String, String)] {
        headers.filter { $0.name.lowercased().hasPrefix(headerPrefix) }.map { ($0.name.lowercased(), $0.value) }
    }

    func serve(channel: Channel, metadata: [(String, String)]) -> EventLoopFuture<Void> {
        channel.eventLoop.makeCompletedFuture {
            let client = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            Task {
                await serve(client: client, metadata: metadata, eventLoop: channel.eventLoop)
            }
        }
    }

    func serve(client: NIOAsyncChannel<ByteBuffer, ByteBuffer>, metadata: [(String, String)], eventLoop: EventLoop) async {
        let holder = BuildKitConnectionHolder(dialer: dialer, eventLoop: eventLoop, logger: logger)
        do {
            try await client.executeThenClose { clientInbound, clientOutbound in
                let connection = try await holder.get()
                let upstream = try await connection.openStream()
                try await upstream.executeThenClose { upstreamInbound, upstreamOutbound in
                    try await upstreamOutbound.write(GRPCFrames.requestHeaders(path: BuildKitMessages.sessionPath, metadata: metadata))
                    try await withThrowingDiscardingTaskGroup { group in
                        group.addTask {
                            // buildkitd to the client; its end ends the session.
                            defer { client.channel.close(promise: nil) }
                            var buffer = Data()
                            for try await frame in upstreamInbound {
                                guard case .data(let data) = frame else {
                                    if GRPCFrames.isEndStream(frame) { return }
                                    continue
                                }
                                buffer += GRPCFrames.bytes(of: data)
                                for message in try GRPCFraming.takeMessages(from: &buffer) {
                                    let payload = try BuildKitMessages.bytesMessagePayload(message)
                                    if !payload.isEmpty {
                                        try await clientOutbound.write(ByteBuffer(bytes: payload))
                                    }
                                }
                                if data.endStream { return }
                            }
                        }
                        // The client to buildkitd.
                        for try await bytes in clientInbound {
                            let payload = Data(buffer: bytes)
                            try await upstreamOutbound.write(GRPCFrames.data(GRPCFraming.frame(BuildKitMessages.bytesMessage(payload))))
                        }
                        try await upstreamOutbound.write(GRPCFrames.data(Data(), endStream: true))
                    }
                }
            }
        } catch {
            logger.debug("BuildKit session ended: \(error)")
        }
        await holder.close()
    }
}
