import ContainerResource
import ContainerizationExtras
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Static IP: request endpoints and start conflicts")
struct StaticIPRouteTests {
    private func settings(_ json: String) throws -> ContainerNetworkSettings {
        try JSONDecoder().decode(ContainerNetworkSettings.self, from: Data(json.utf8))
    }

    @Test("an empty EndpointsConfig falls back to Networks, keeping its IPAMConfig")
    func emptyEndpointsConfig() throws {
        let config = try settings(#"{"EndpointsConfig": {}, "Networks": {"mynet": {"IPAMConfig": {"IPv4Address": "10.0.0.50"}}}}"#)
        let endpoints = ContainerCreateRoute.requestEndpoints(config)
        #expect(endpoints?["mynet"]?.IPAMConfig?.IPv4Address == "10.0.0.50")
    }

    @Test("EndpointsConfig wins over Networks, and nothing is chosen when both are empty")
    func precedence() throws {
        let both = try settings(#"{"EndpointsConfig": {"a": {}}, "Networks": {"b": {}}}"#)
        #expect(ContainerCreateRoute.requestEndpoints(both).map { Array($0.keys) } == ["a"])
        #expect(ContainerCreateRoute.requestEndpoints(try settings(#"{"EndpointsConfig": {}, "Networks": {}}"#)) == nil)
        #expect(ContainerCreateRoute.requestEndpoints(nil) == nil)
    }

    @Test("a requested address another container holds is moby's 403")
    func addressInUse() async throws {
        struct InUse: Error, CustomStringConvertible {
            let description = "invalidArgument: \"the requested address is already in use: 10.0.0.50\""
        }
        let snapshot = try makeContainerSnapshot(nativeId: "ip-taken", ip: "10.0.0.50", network: "default", labels: [:], status: .stopped)
        let mock = StaticSnapshotClientMock(snapshot: snapshot, startError: InUse())
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerStartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/ip-taken/start") { res async in
                #expect(res.status == .forbidden)
                #expect(res.body.string.contains("Address already in use"))
            }
        }
    }

    @Test("a restart whose requested address is taken is moby's 403")
    func restartAddressInUse() async throws {
        struct InUse: Error, CustomStringConvertible {
            let description = "exists: \"the requested address is already in use\""
        }
        let snapshot = try makeContainerSnapshot(nativeId: "ip-restart", ip: "10.0.0.51", network: "default", labels: [:], status: .running)
        let mock = StaticSnapshotClientMock(snapshot: snapshot, restartError: InUse())
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerRestartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/ip-restart/restart") { res async in
                #expect(res.status == .forbidden)
            }
        }
    }

    @Test(
        "the network's address errors map to moby's statuses",
        arguments: [
            ("exists: \"the requested address is already in use\"", HTTPStatus.forbidden),
            ("exists: \"fd00:1::5 is already in use\"", .forbidden),
            ("fd00:1::5 is already in use", .forbidden),
            ("exists: \"fd00:1::6 is already in use\"", nil),
            ("exists: \"hostname web already has another address\"", .badRequest),
            ("invalidArgument: \"10.0.0.1 is not a usable host address of 10.0.0.0/24 with gateway 10.0.0.1\"", .badRequest),
        ] as [(String, HTTPStatus?)])
    func addressErrors(message: String, status: HTTPStatus?) throws {
        struct Failure: Error, CustomStringConvertible { let description: String }
        let base = try makeContainerSnapshot(nativeId: "v6", ip: "10.0.0.9", network: "mynet", labels: [:], status: .stopped)
        var config = base.configuration
        config.networks = [
            AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "v6", ipv6Address: try IPv6Address("fd00:1::5")))
        ]
        let requesting = ContainerSnapshot(configuration: config, status: .stopped, networks: [], startedDate: nil)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: message), container: requesting)?.status == status)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: "bind: 127.0.0.1:5432 is already in use"), container: requesting) == nil)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: "exists: \"aa:bb:cc:dd:ee:ff is already in use\""), container: requesting) == nil)
    }
}
