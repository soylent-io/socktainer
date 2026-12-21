import Vapor

/// `/session`: the build session, carried to the builder VM's BuildKit.
struct SessionRoute: RouteCollection {
    let dialer: BuildKitDialer

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/session", use: handler)
    }

    func handler(_ req: Request) async throws -> Response {
        let proxy = BuildKitSessionProxy(dialer: dialer, logger: req.logger)
        let metadata = BuildKitSessionProxy.metadata(from: req.headers)
        return try H2CUpgrader.response(for: req) { channel in proxy.serve(channel: channel, metadata: metadata) }
    }
}
