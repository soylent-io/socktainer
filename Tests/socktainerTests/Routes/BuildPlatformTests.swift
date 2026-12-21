import ContainerAPIClient
import ContainerBuild
import ContainerPersistence
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

private struct UnreachableBuilder: ClientBuilderProtocol {
    struct Unreachable: Error {}
    func ensureReachable(timeout: Duration, retryInterval: Duration, logger: Logger) async throws { throw Unreachable() }
    func connect(timeout: Duration, retryInterval: Duration, logger: Logger) async throws -> Builder { throw Unreachable() }
    func prune(_ request: BuilderPruneRequest, logger: Logger) async throws -> BuilderPruneResult { throw Unreachable() }
    func diskUsage(logger: Logger) async throws -> [BuilderCacheRecord] { throw Unreachable() }
}

/// `try! Platform(from:)` on the build `platform` query crashed the daemon on
/// `docker build --platform foo`; moby answers 400.
@Suite("Build platform parsing")
struct BuildPlatformTests {
    @Test(
        "Bad platforms are a 400 with moby's text",
        arguments: [
            ("foo", #""foo": unknown operating system or architecture: invalid argument"#),
            ("linux/*", #""linux/*": wildcards not yet supported: invalid argument"#),
            ("linux/arm64/v8/x", #""linux/arm64/v8/x": cannot parse platform specifier: invalid argument"#),
            (
                "linux/",
                #""" is an invalid component of "linux/": platform specifier component must match "^[A-Za-z0-9_.-]+$": invalid argument"#
            ),
            (
                "/arm64",
                #""" is an invalid OS component of "/arm64": OSAndVersion specifier component must match "^([A-Za-z0-9_-]+)(?:\(([A-Za-z0-9_.-]*)\))?$": invalid argument"#
            ),
        ])
    func rejects(specifier: String, message: String) {
        #expect {
            try mobyPlatform(specifier)
        } throws: { error in
            let abort = error as? Abort
            return abort?.status == .badRequest && abort?.reason == message
        }
    }

    @Test("A platform the Apple parser refuses is a 400")
    func appleParserRefusal() {
        #expect {
            try mobyPlatform("linux/arm64/v9")
        } throws: { error in
            (error as? Abort)?.status == .badRequest
        }
    }

    @Test(
        "Valid platforms parse, filling in what moby fills in",
        arguments: [
            ("linux", "linux/\(Arch.hostArchitecture().rawValue)"),
            ("amd64", "linux/amd64"),
            ("x86_64", "linux/amd64"),
            ("Linux/arm64", "linux/arm64"),
            ("linux/arm64/v8", "linux/arm64"),
            // containerd lowercases the architecture too.
            ("linux/AMD64", "linux/amd64"),
            ("AMD64", "linux/amd64"),
        ])
    func parses(specifier: String, expected: String) throws {
        let platform = try mobyPlatform(specifier)
        let want = try Platform(from: expected)
        #expect(platform.os == want.os)
        #expect(platform.architecture == want.architecture)
    }

    @Test("armel is arm/v6, as containerd's normalizeArch makes it", arguments: ["armel", "linux/armel", "linux/armel/v7"])
    func armel(specifier: String) throws {
        let platform = try mobyPlatform(specifier)
        #expect(platform.architecture == "arm")
        #expect(platform.variant == "v6")
    }

    @Test("A bad platform is refused before the build starts")
    func routeRejects() async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.middleware.use(ErrorMiddleware.default(environment: app.environment))
            try app.register(
                collection: BuildRoute(
                    client: StaticSnapshotClientMock(snapshot: nil), builderClient: UnreachableBuilder(),
                    systemConfig: ContainerSystemConfig()))
            try await app.testing().test(.POST, "/v1.51/build?platform=foo") { res async in
                #expect(res.status == .badRequest)
            }
        }
    }
}
