import ContainerResource
import Logging
import Vapor

/// Keeps the store alive: `NativeIdStores` holds it weakly.
struct RenamedContainerDNSKey: StorageKey {
    typealias Value = RenamedContainerDNS
}

/// Gives a running container's addresses its new name when it is renamed, as moby does; its aliases stay.
/// Runs inside the rename; the exit observer, which unregisters the names, waits for it.
final class RenamedContainerDNS: NativeIdKeyed {
    private let dnsServer: SocktainerDNSServer
    private let lookup: @Sendable (String) async throws -> ContainerSnapshot
    private let logger: Logger

    /// `lookup` must not wait for the rename (as `ClientContainerService.getContainer` does): it runs inside it.
    init(dnsServer: SocktainerDNSServer, logger: Logger, lookup: @escaping @Sendable (String) async throws -> ContainerSnapshot) {
        self.dnsServer = dnsServer
        self.logger = logger
        self.lookup = lookup
    }

    func renameNativeId(from oldId: String, to newId: String, running: Bool) async {
        guard running else { return }
        let container: ContainerSnapshot
        do {
            container = try await lookup(newId)
        } catch {
            logger.warning("[dns] '\(oldId)' keeps its name in DNS, renamed to '\(newId)': \(error)")
            return
        }
        // One started outside socktainer has no names, nor an exit observer to unregister them.
        guard let ip = ContainerStartRoute.dnsAttachmentIP(in: container), dnsServer.unregisterIfOwned(hostname: oldId, expectedIP: ip)
        else { return }
        // Every name again: an alias may equal the old name, just removed.
        ContainerStartRoute.registerAllDNSNames(container: container, dnsServer: dnsServer, logger: logger)
    }
}
