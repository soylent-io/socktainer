import ContainerizationError
import Foundation
import Synchronization
import Testing

@testable import socktainer

/// After a builder start, buildkitd's socket appears later than the VM; `dial-stdio` before
/// that exits at once and buildx saw EOF. The dialer now retries a probe first.
@Suite("Builder readiness")
struct BuilderReadinessTests {
    @Test("Retries until the probe succeeds")
    func retriesUntilReady() async throws {
        let attempts = Mutex(0)
        try await ClientBuilderService.retry(timeout: .seconds(60), interval: .milliseconds(1)) {
            let n = attempts.withLock {
                $0 += 1
                return $0
            }
            if n < 3 { throw POSIXError(.ECONNREFUSED) }
        }
        #expect(attempts.withLock { $0 } == 3)
    }

    @Test("Gives up after the timeout with a timeout error")
    func timesOut() async {
        await #expect(throws: ContainerizationError.self) {
            try await ClientBuilderService.retry(timeout: .milliseconds(20), interval: .milliseconds(1)) {
                throw POSIXError(.ECONNREFUSED)
            }
        }
    }
}
