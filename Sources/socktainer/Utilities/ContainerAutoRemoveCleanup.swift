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
        removeVolumes: @escaping @Sendable ([String]) async -> Void = { names in
            await ContainerAnonymousVolumes.remove(names: names, logger: Logger(label: "socktainer.autoremove"), retries: 30)
        },
        state: @escaping @Sendable (_ nativeId: String, _ hexId: String) async -> AutoRemoveGuestProbe.State = {
            await AutoRemoveGuestProbe.shared.state($0, hexId: $1)
        },
        pollInterval: Duration = .seconds(2),
        maxPollInterval: Duration = .seconds(60),
        leftAfter: Int = 5
    ) async {
        // A rename while it is kept for its guests gives it another native id.
        let current: @Sendable () -> String = { NativeIdStores.nativeId(nativeId, hexId: hexId) }
        let cleanUp = { (nameReused: Bool, namesDropped: Bool) in
            await Self.cleanUp(
                hexId: hexId, nativeId: current(), fallbackImage: fallbackImage, fallbackLabels: fallbackLabels,
                dnsServer: dnsServer, broadcaster: broadcaster, removeVolumes: removeVolumes, nameReused: nameReused,
                namesDropped: namesDropped, exited: exited)
        }
        // container keeps it while others share its network, and removes it with the last of them.
        let first = await state(nativeId, hexId)
        switch first {
        case .gone, .present(_, guests: false): return await cleanUp(false, false)
        case .replaced: return await cleanUp(true, false)
        case .present(_, guests: true), .unknown: break
        }
        // Stopped, so its names go now, as for any container that stays stopped; its connect
        // aliases stay recorded for a next run.
        if let dnsServer {
            await unregisterAliases(nativeId: nativeId, hexId: hexId, fallbackLabels: fallbackLabels, dnsServer: dnsServer, forget: false)
        }
        Task.detached {
            // Its status may still be running until container handles the exit.
            var stopped = false
            // Unknown until a probe succeeds: one without guests is removed by container as usual.
            var kept = first != .unknown
            // container lists it stopped without guests for a while as it removes it, and running
            // for a while after the exit; a run in between may go unseen.
            var leftSamples = 0
            var runningSamples = 0
            // Its guests may stay stopped for good: polled less often while nothing changes.
            var interval = pollInterval
            while true {
                let probed = await state(current(), hexId)
                if case .present(stopped: true, guests: false) = probed, kept {
                    leftSamples += 1
                } else {
                    leftSamples = 0
                }
                if case .present(stopped: false, guests: _) = probed {
                    runningSamples += 1
                } else {
                    runningSamples = 0
                }
                switch probed {
                case .gone:
                    return await cleanUp(false, true)
                case .replaced:
                    return await cleanUp(true, true)
                case .present(_, guests: false) where !kept:
                    return await cleanUp(false, true)
                case .present(stopped: true, guests: false) where leftSamples >= leftAfter,
                    .present(stopped: false, guests: _) where stopped || runningSamples >= leftAfter:
                    // Left in place, or started again: give the mark back for a DELETE or its next exit.
                    return await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: current())
                case .present(stopped: let isStopped, guests: true):
                    kept = true
                    stopped = stopped || isStopped
                case .present, .unknown:
                    break
                }
                if case .present(stopped: true, guests: true) = probed {
                    interval = min(interval * 2, maxPollInterval)
                } else {
                    interval = pollInterval
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    private static func unregisterAliases(
        nativeId: String, hexId: String, fallbackLabels: [String: String], dnsServer: SocktainerDNSServer, nameReused: Bool = false,
        forget: Bool = true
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
        if forget {
            ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
        }
    }

    private static func cleanUp(
        hexId: String,
        nativeId: String,
        fallbackImage: String,
        fallbackLabels: [String: String],
        dnsServer: SocktainerDNSServer?,
        broadcaster: EventBroadcaster?,
        removeVolumes: @Sendable ([String]) async -> Void,
        nameReused: Bool,
        namesDropped: Bool,
        exited: Bool
    ) async {
        let cached = await ContainerInfoCache.shared.get(id: hexId)
        let labels = cached?.labels ?? fallbackLabels

        await removeVolumes(ContainerAnonymousVolumes.names(labels: labels))
        ExtraHostsFile.remove(labels: labels)

        if namesDropped {
            // Its address may be another's by now, names included.
            if !nameReused { ConnectedNetworkAliases.shared.forget(nativeId: nativeId) }
        } else if let dnsServer {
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
}
