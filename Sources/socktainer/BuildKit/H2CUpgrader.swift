import NIOCore
import NIOHTTP1
import Vapor

/// A 101 `Upgrade: h2c` that hands the raw connection to `onUpgrade`, as moby's `/grpc`
/// and `/session` do.
struct H2CUpgrader: Upgrader, Sendable {
    let onUpgrade: @Sendable (Channel) -> EventLoopFuture<Void>

    func applyUpgrade(req: Request, res: Response) -> HTTPServerProtocolUpgrader {
        H2CProtocolUpgrader(onUpgrade: onUpgrade)
    }

    /// Whether the request asks for h2c, as buildx's `DialHijack` does.
    private static func isRequested(_ req: Request) -> Bool {
        req.headers.first(name: "Upgrade")?.lowercased() == "h2c"
            && req.headers.first(name: "Connection")?.lowercased().contains("upgrade") == true
    }

    /// The 101 answer to `req`; a 400 unless it asks for h2c.
    static func response(for req: Request, onUpgrade: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) throws -> Response {
        guard isRequested(req) else {
            throw Abort(.badRequest, reason: "no upgrade proto in request")
        }
        let response = Response(status: .switchingProtocols)
        response.upgrader = H2CUpgrader(onUpgrade: onUpgrade)
        return response
    }
}

private struct H2CProtocolUpgrader: HTTPServerProtocolUpgrader {
    let onUpgrade: @Sendable (Channel) -> EventLoopFuture<Void>

    var supportedProtocol: String { "h2c" }
    var requiredUpgradeHeaders: [String] { [] }

    func buildUpgradeResponse(
        channel: Channel,
        upgradeRequest: HTTPRequestHead,
        initialResponseHeaders: HTTPHeaders
    ) -> EventLoopFuture<HTTPHeaders> {
        var headers = HTTPHeaders()
        headers.add(name: "Connection", value: "Upgrade")
        headers.add(name: "Upgrade", value: "h2c")
        return channel.eventLoop.makeSucceededFuture(headers)
    }

    func upgrade(context: ChannelHandlerContext, upgradeRequest: HTTPRequestHead) -> EventLoopFuture<Void> {
        onUpgrade(context.channel)
    }
}
