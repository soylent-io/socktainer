import Vapor

/// `/grpc`: BuildKit's control API, from the builder VM's BuildKit.
struct GRPCRoute: RouteCollection {
    let dialer: BuildKitDialer
    let importer: BuildKitImageImporting

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/grpc", use: handler)
    }

    func handler(_ req: Request) async throws -> Response {
        let proxy = BuildKitGRPCProxy(dialer: dialer, importer: importer, logger: req.application.logger)
        return try H2CUpgrader.response(for: req) { channel in proxy.serve(channel: channel) }
    }
}
