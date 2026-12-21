import ContainerResource
import Testing

@testable import socktainer

@Suite("ContainerStartRoute — waiting for network addresses after start")
struct ContainerStartAttachmentWaitTests {
    private func snapshot(status: RuntimeStatus, configured: Bool, live: Bool, pod: String? = nil) throws -> ContainerSnapshot {
        var snapshot = try makeContainerSnapshot(nativeId: "c", ip: "192.168.64.9", network: "default", labels: [:], status: status)
        if configured {
            snapshot.configuration.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "c"))]
        }
        if !live { snapshot.networks = [] }
        snapshot.configuration.networkContainer = pod
        return snapshot
    }

    @Test("only a running container without its addresses yet is waited for")
    func awaitsAttachments() throws {
        #expect(ContainerStartRoute.awaitsAttachments(try snapshot(status: .running, configured: true, live: false)))
        // `docker run --rm alpine true`: exited before the first probe; waiting cost up to 500 ms.
        #expect(!ContainerStartRoute.awaitsAttachments(try snapshot(status: .stopped, configured: true, live: false)))
        #expect(!ContainerStartRoute.awaitsAttachments(try snapshot(status: .running, configured: true, live: true)))
        #expect(!ContainerStartRoute.awaitsAttachments(try snapshot(status: .running, configured: false, live: false)))
        #expect(!ContainerStartRoute.awaitsAttachments(try snapshot(status: .running, configured: false, live: false, pod: "pod")))
    }
}
