import ContainerAPIClient
import ContainerPersistence
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Every image route taking `platform`, with Docker-shaped errors.
private func withImageRoutesApp(_ test: @escaping (Application) async throws -> Void) async throws {
    let client = RecordingImageClient(digest: nil)
    try await withApp(configure: { _ in }) { app in
        app.middleware.use(DockerErrorMiddleware(), at: .beginning)
        let regexRouter = app.regexRouter(with: app.logger)
        app.setRegexRouter(regexRouter)
        regexRouter.installMiddleware(on: app)
        app.storage[AppleContainerAppSupportUrlKey.self] = FileManager.default.temporaryDirectory
        let systemConfig = ContainerSystemConfig()
        try app.register(collection: ImageCreateRoute(client: client))
        try app.register(collection: ImagePushRoute(client: client))
        try app.register(collection: ImagesGetRoute(client: client))
        try app.register(collection: ImagesLoadRoute(client: client))
        try app.register(collection: ImageInspectRoute(systemConfig: systemConfig))
        try app.register(collection: ImageHistoryRoute(systemConfig: systemConfig))
        try await test(app)
    }
}

private func percentEncoded(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
}

/// moby's `httputils.DecodePlatform`: JSON with both OS and Architecture.
@Suite("mobyJSONPlatform")
struct MobyJSONPlatformTests {
    @Test(
        "Bad platforms are a 400 with moby's text",
        arguments: [
            (#"{"os":"linux"}"#, "both OS and Architecture must be provided"),
            (#"{"architecture":"arm64"}"#, "both OS and Architecture must be provided"),
            (#"{"variant":"v8"}"#, "optional platform fields provided, but OS and Architecture are missing"),
            (#"{"os.version":"10.0"}"#, "optional platform fields provided, but OS and Architecture are missing"),
            (#"{"os":"#, "failed to parse platform: "),
            (#"{"os":1}"#, "failed to parse platform: "),
            ("foo", #""foo": unknown operating system or architecture: invalid argument"#),
        ])
    func rejects(value: String, message: String) {
        #expect {
            try mobyJSONPlatform(value)
        } throws: { error in
            let abort = error as? Abort
            return abort?.status == .badRequest && abort?.reason.hasPrefix(message) == true
        }
    }

    @Test("JSON and text platforms parse")
    func parses() throws {
        let json = try mobyJSONPlatform(#" {"os":"linux","architecture":"arm64","variant":"v8"}"#)
        #expect(json == Platform(arch: "arm64", os: "linux", variant: "v8"))
        let empty = try mobyJSONPlatform(#"{"os":"linux","architecture":"amd64","variant":""}"#)
        #expect(empty.variant == nil)
        #expect(try mobyJSONPlatform("linux/amd64") == Platform(arch: "amd64", os: "linux"))
        #expect(try mobyJSONPlatform(query: nil) == nil)
        #expect(try mobyJSONPlatform(query: "") == nil)
    }
}

/// Every route taking `platform` answers a bad one with 400 and moby's text:
/// images/create (pull and import) with containerd's text parser, the others with JSON.
@Suite("Image routes — platform query")
struct ImagePlatformQueryRouteTests {
    static let textError = #"\"foo\": unknown operating system or architecture: invalid argument"#
    static let jsonError = "both OS and Architecture must be provided"
    static let jsonPlatform = percentEncoded(#"{"os":"linux"}"#)

    @Test(
        "A bad platform is a 400 with moby's text",
        arguments: [
            (HTTPMethod.POST, "/v1.51/images/create?fromImage=alpine&platform=foo", textError),
            (.POST, "/v1.51/images/create?fromSrc=-&repo=UPPERCASE&platform=foo", textError),
            (.POST, "/v1.51/images/alpine/push?platform=\(jsonPlatform)", jsonError),
            (.GET, "/v1.51/images/get?names=alpine&platform=\(jsonPlatform)", jsonError),
            (.GET, "/v1.51/images/alpine/get?platform=\(jsonPlatform)", jsonError),
            (.POST, "/v1.51/images/load?platform=\(jsonPlatform)", jsonError),
            (.POST, "/v1.51/images/load?platform=foo", textError),
            (.GET, "/v1.51/images/alpine/json?platform=\(jsonPlatform)", jsonError),
            (.GET, "/v1.51/images/alpine/history?platform=\(jsonPlatform)", jsonError),
        ])
    func rejects(method: HTTPMethod, path: String, message: String) async throws {
        try await withImageRoutesApp { app in
            try await app.testing().test(method, path) { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains(message), "\(res.body.string)")
            }
        }
    }

    @Test("Save refuses repeated platforms, as moby does")
    func saveRejectsRepeatedPlatform() async throws {
        let platforms = ["amd64", "arm64"].map { "platform=" + percentEncoded(#"{"os":"linux","architecture":"\#($0)"}"#) }
        try await withImageRoutesApp { app in
            try await app.testing().test(.GET, "/v1.51/images/alpine/get?\(platforms.joined(separator: "&"))") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("multiple platform parameters not supported"), "\(res.body.string)")
            }
        }
    }

    @Test("A JSON platform with a comma survives query decoding")
    func validJSONPlatform() async throws {
        try await withImageRoutesApp { app in
            let platform = percentEncoded(#"{"os":"linux","architecture":"arm64"}"#)
            try await app.testing().test(.POST, "/v1.51/images/alpine/push?platform=\(platform)") { res async in
                #expect(res.status == .ok)
            }
        }
    }
}
