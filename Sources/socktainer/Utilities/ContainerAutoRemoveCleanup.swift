import ContainerResource
import Foundation
import Logging

/// Performs the full `--rm` cleanup once an exit observer's `claimForExit` grants it
/// (or, after a failed start, the persisted create options say `--rm`):
/// DNS alias unregistration, the `destroy` event, and clearing the cache entry. Shared by the
/// three paths that observe a `--rm` container's exit directly — start, attach, attach-WS —
/// since Apple Container reaps `--rm` containers itself and no DELETE ever reaches
/// `ContainerDeleteRoute`, and by `/start` removing one whose start failed.
enum ContainerAutoRemoveCleanup {
    /// Whether an exit observer cleans up after the exit: it takes the `--rm` mark by `markId`,
    /// unless a failed start holds the recorded `--rm` (`handleFailedStart`), which then does it.
    static func claimForExit(markId: String, nativeId: String) async -> Bool {
        guard let hexId = await ContainerInfoCache.shared.consumeAutoRemove(id: markId, nativeId: nativeId) else {
            return false
        }
        return await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: hexId) != .taken
    }

    /// `exited`: false when the wait for the exit failed, so the container may still run with
    /// its staged files mounted; they are kept.
    static func perform(
        hexId: String,
        nativeId: String,
        fallbackImage: String,
        fallbackLabels: [String: String],
        dnsServer: SocktainerDNSServer?,
        broadcaster: EventBroadcaster?,
        exited: Bool = true,
        removeVolumes: @Sendable ([String], _ owner: String) async -> Void = { names, owner in
            let left = await ContainerAnonymousVolumes.remove(names: names, logger: Logger(label: "socktainer.autoremove"), retries: 30)
            await HeldVolumeRemovals.shared.add(left, owner: owner)
        },
        deferVolumes: @Sendable ([String], _ owner: String) async -> Void = { await HeldVolumeRemovals.shared.add($0, owner: $1) },
        containers: @Sendable () async -> [ContainerSnapshot]? = { await AutoRemoveGuestProbe.shared.containers() }
    ) async {
        let listed = await containers()
        let nameReused = listed.map { AutoRemoveGuestProbe.state(nativeId, hexId: hexId, in: $0) } == .replaced
        let cached = await ContainerInfoCache.shared.get(id: hexId)
        let labels = cached?.labels ?? fallbackLabels

        // Containers sharing its network keep its VM running without it, volumes attached.
        let vmRuns = listed?.contains { $0.configuration.networkContainer == nativeId && $0.status != .stopped } ?? false
        let volumes = ContainerAnonymousVolumes.names(labels: labels)
        if vmRuns { await deferVolumes(volumes, hexId) } else { await removeVolumes(volumes, hexId) }
        // It may still be listed itself. A failed list keeps the file: others may mount it.
        if let listed {
            ExtraHostsFile.remove(labels: labels, unlessMountedBy: listed.filter { DockerContainerID.hexId(for: $0) != hexId })
        }

        if let dnsServer {
            await unregisterAliases(nativeId: nativeId, hexId: hexId, fallbackLabels: fallbackLabels, dnsServer: dnsServer, nameReused: nameReused)
        }
        if let broadcaster {
            await broadcaster.broadcast(
                ContainerAttachRoute.makeAutoRemoveEvent(
                    id: hexId,
                    image: cached?.image ?? fallbackImage,
                    name: cached?.nativeId ?? nativeId,
                    labels: labels
                ))
        }
        if exited { try? await PreStartInjectionStore.shared.clear(containerId: nativeId, hexId: hexId) }
        await ContainerInfoCache.shared.remove(id: hexId)
        await RestartPolicyOverrideStore.shared.remove(id: hexId)
        await ExecManager.shared.removeAll(forContainerHexId: hexId)
        await MemoryLimitStore.shared.remove(id: hexId)
        // `--rm` containers are reaped here instead of through DELETE, so this is where their
        // die-event bookkeeping is released. It also refuses later claims: a second observer
        // still resolving the same exit would otherwise find no record and emit another `die`.
        if !nameReused {
            await DieEventOwnership.shared.forget(id: cached?.nativeId ?? nativeId)
        }
    }

    private static func unregisterAliases(
        nativeId: String, hexId: String, fallbackLabels: [String: String], dnsServer: SocktainerDNSServer, nameReused: Bool
    ) async {
        let cached = await ContainerInfoCache.shared.get(id: hexId)
        // A new container under the name that got the same address holds these names now.
        if nameReused, let current = await ContainerInfoCache.shared.get(id: nativeId), current.hexId != hexId,
            current.ip == cached?.ip
        {
            return
        }
        // A new container under the name may have recorded connect aliases already: only names
        // still on this one's address go.
        if nameReused, let owner = ConnectedNetworkAliases.shared.owner(nativeId: nativeId), owner != cached?.ip {
            guard let ip = cached?.ip else { return }
            for name in ContainerAliasCleanup.configuredNames(nativeId: nativeId, labels: cached?.labels ?? fallbackLabels) {
                dnsServer.unregisterIfOwned(hostname: name, expectedIP: ip)
            }
            return
        }
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: nativeId,
            labels: cached?.labels ?? fallbackLabels,
            cachedIP: cached?.ip,
            dnsServer: dnsServer
        )
        ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
    }
}
