import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite struct VersionRouteTests {

    private func withRoute(_ test: @escaping (Application) async throws -> Void) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: VersionRoute())
            try await test(app)
        }
    }

    @Test("Arch is the host's architecture in GOARCH naming")
    func archIsHostArchitecture() async throws {
        #if arch(x86_64)
        let expected = "amd64"
        #elseif arch(arm64)
        let expected = "arm64"
        #endif
        try await withRoute { app in
            try await app.testing().test(.GET, "/version") { res async throws in
                #expect(res.status == .ok)
                let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                #expect(json?["Arch"] as? String == expected)
                #expect(json?["Os"] as? String == "macOS")
            }
        }
    }
}
