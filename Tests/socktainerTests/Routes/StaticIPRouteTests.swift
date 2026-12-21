import ContainerResource
import ContainerizationExtras
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// The error a failed bootstrap reaches socktainer as: the runtime's error is text in the cause.
private func bootstrapFailure(_ cause: String) -> String {
    "internalError: \"failed to bootstrap container\" (cause: \"internalError: \"failed to bootstrap container v6 (cause: \"\(cause)\")\"\")"
}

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

    @Test("a restart whose requested address is taken is moby's 403", arguments: [true, false])
    func restartAddressInUse(launched: Bool) async throws {
        struct InUse: Error, CustomStringConvertible {
            let description = "exists: \"the requested address is already in use\""
        }
        let id = "ip-restart-\(launched)"
        let snapshot = try makeContainerSnapshot(nativeId: id, ip: "10.0.0.51", network: "default", labels: [:], status: .running)
        let failed = ClientContainerError.startFailed(underlying: InUse(), stopped: true, codeGeneration: 0)
        let mock = StaticSnapshotClientMock(snapshot: snapshot, restartError: launched ? failed : InUse())
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerRestartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/\(id)/restart") { res async in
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
            // Before container 1.7.1-multiarch.8: moby's IPAM holds the network, gateway and broadcast addresses.
            ("invalidArgument: \"10.0.0.1 is not a usable host address of 10.0.0.0/24 with gateway 10.0.0.1\"", .forbidden),
            ("invalidArgument: \"10.0.0.255 is not a usable host address of 10.0.0.0/24 with gateway 10.0.0.1\"", .forbidden),
            ("invalidArgument: \"10.1.0.5 is not a usable host address of 10.0.0.0/24 with gateway 10.0.0.1\"", .badRequest),
            // IPv6: the subnet and vmnet host addresses are held in moby too, the last one is not.
            ("invalidArgument: \"fd00:1:: is not a usable host address of fd00:1::/64\"", .forbidden),
            ("invalidArgument: \"fd00:1::1 is not a usable host address of fd00:1::/64\"", .forbidden),
            ("invalidArgument: \"fd00:1::ffff:ffff:ffff:ffff is not a usable host address of fd00:1::/64\"", .badRequest),
            ("invalidArgument: \"fd00:2::5 is not a usable host address of fd00:1::/64\"", .badRequest),
            // Outside the subnet altogether, as after the network was recreated.
            ("invalidArgument: \"10.0.0.5 is outside the allocatable range 10.1.0.2-10.1.0.253\"", .badRequest),
            // The code must be the one of the error that says it.
            ("invalidArgument: \"bad option\" (cause: \"internalError: \"10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253\"\")", nil),
            // container 1.7.1-multiarch.8: past the range is invalidArgument, the gateway below it too.
            ("invalidArgument: \"10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253\"", .badRequest),
            (bootstrapFailure("invalidArgument: \"10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253\""), .badRequest),
            (bootstrapFailure("invalidArgument: \"10.0.0.1 is outside the allocatable range 10.0.0.2-10.0.0.253\""), .forbidden),
            ("internalError: \"10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253\"", nil),
            // A network whose guest interface cannot set the requested IPv6 address.
            ("unsupported: \"network mynet cannot set a requested IPv6 address in the guest\"", .badRequest),
            (bootstrapFailure("unsupported: \"network mynet cannot set a requested IPv6 address in the guest\""), .badRequest),
            ("internalError: \"network mynet cannot set a requested IPv6 address in the guest\"", nil),
            (bootstrapFailure("invalidArgument: \"the network has no IPv6 subnet for fd00:1::5\""), .badRequest),
        ] as [(String, HTTPStatus?)])
    func addressErrors(message: String, status: HTTPStatus?) throws {
        let requesting = try requestingSnapshot()
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: message), container: requesting)?.status == status)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: "bind: 127.0.0.1:5432 is already in use"), container: requesting) == nil)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: "exists: \"aa:bb:cc:dd:ee:ff is already in use\""), container: requesting) == nil)
    }

    @Test("a requested IPv6 address the guest cannot take is moby's no-IPv6-subnet 400")
    func ipv6Unsupported() throws {
        let message = bootstrapFailure("unsupported: \"network mynet cannot set a requested IPv6 address in the guest\"")
        let abort = ContainerStartRoute.requestedAddressError(Failure(description: message), container: try requestingSnapshot())
        #expect(abort?.status == .badRequest)
        #expect(abort?.reason == RequestedAddresses.noSubnets.reason)
    }

    @Test("the 400 for an unusable address names only the network's own message")
    func unusableReason() {
        let message = bootstrapFailure("invalidArgument: \"10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253\"")
        let abort = ContainerStartRoute.requestedAddressError(Failure(description: message), container: nil)
        #expect(abort?.reason == "invalid endpoint settings:\n10.0.0.254 is outside the allocatable range 10.0.0.2-10.0.0.253")
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }

    /// A stopped container requesting 10.0.0.1 and fd00:1::5 on mynet.
    private func requestingSnapshot() throws -> ContainerSnapshot {
        let base = try makeContainerSnapshot(nativeId: "v6", ip: "10.0.0.9", network: "mynet", labels: [:], status: .stopped)
        var config = base.configuration
        let options = AttachmentOptions(hostname: "v6", ipv4Address: try IPv4Address("10.0.0.1"), ipv6Address: try IPv6Address("fd00:1::5"))
        config.networks = [AttachmentConfiguration(network: "mynet", options: options)]
        return ContainerSnapshot(configuration: config, status: .stopped, networks: [], startedDate: nil)
    }

    @Test(
        "the subnet's network, gateway and broadcast addresses are moby's 403; the address past the range is 400",
        arguments: [("10.0.0.0", HTTPStatus.forbidden), ("10.0.0.1", .forbidden), ("10.0.0.255", .forbidden), ("10.0.0.254", .badRequest)])
    func outsideRange(ip: String, status: HTTPStatus) throws {
        let message = bootstrapFailure("invalidArgument: \"\(ip) is outside the allocatable range 10.0.0.2-10.0.0.253\"")
        // Without a snapshot too, as a restart whose lookup failed.
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: message), container: nil)?.status == status)
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: message), container: try requestingSnapshot())?.status == status)
    }

    @Test("an address is matched whole, not as the tail of another one in the error")
    func wholeAddress() throws {
        // The address the error names decides, and fd00:1::5 (requested) is only the tail of afd00:1::5.
        let past = bootstrapFailure("invalidArgument: \"11.0.0.254 is outside the allocatable range 11.0.0.2-11.0.0.253\"")
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: past), container: nil)?.status == .badRequest)
        let inUse = "exists: \"afd00:1::5 is already in use\""
        #expect(ContainerStartRoute.requestedAddressError(Failure(description: inUse), container: try requestingSnapshot()) == nil)
    }
}
