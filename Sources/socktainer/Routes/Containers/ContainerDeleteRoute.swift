import ContainerAPIClient
import ContainerResource
import Vapor

struct ContainerDeleteRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(
            .DELETE, pattern: "/containers/{id}", use: ContainerDeleteRoute.handler(client: client))
    }

}

struct ContainerDeleteQuery: Content {
    var force: Bool?
    var v: Bool?
}

extension ContainerDeleteRoute {
    static func handler(
        client: ClientContainerProtocol,
        removeVolumes: @escaping @Sendable ([String], Logger) async -> Void = { names, logger in
            await ContainerAnonymousVolumes.remove(names: names, logger: logger)
        }
    ) -> @Sendable (Request) async throws -> HTTPStatus {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            let query = try req.query.decode(ContainerDeleteQuery.self)
            let force = query.force ?? false

            let snapshot = try? await client.getContainer(id: id)
            let cached = await ContainerInfoCache.shared.get(id: id)

            let eventImage = snapshot?.configuration.image.reference ?? cached?.image ?? ""
            let eventName = snapshot?.id ?? cached?.nativeId ?? id
            let eventLabels =
                snapshot.map { LabelNormalization.restore($0.configuration.labels) }
                ?? cached?.labels ?? [:]
            // Use the canonical 64-char Docker ID so the destroy event matches the id
            // carried by create/start/die — derived from the snapshot, then the cache,
            // falling back to the request reference only when neither is available.
            let eventId = snapshot.map { DockerContainerID.hexId(for: $0) } ?? cached?.hexId ?? id

            func broadcastRemove() async {
                await ContainerInfoCache.shared.remove(id: id)
                // Prevents a container recreated under the same name from inheriting this one's restart-attempt count.
                await ContainerRestartState.shared.reset(id: eventName)
                await RestartPolicyOverrideStore.shared.remove(id: eventId)
                // removeInstance drops the execs of a container this delete removes; this covers one already gone
                // natively, whose cache entry still carries the instance's ID. Purging twice is harmless.
                await ExecManager.shared.removeAll(forContainerHexId: eventId)
                // Releases this container's die-event bookkeeping and refuses later claims: an
                // exit monitor still resolving the exit of a container that is now gone would
                // otherwise find no record of the run and emit a `die` for it a second time.
                await DieEventOwnership.shared.forget(id: eventName)
                guard let broadcaster = req.application.storage[EventBroadcasterKey.self] else { return }
                await broadcaster.broadcast(
                    DockerEvent.simpleEvent(
                        id: eventId, type: "container", status: "destroy",
                        image: eventImage, name: eventName, labels: eventLabels
                    ))
            }

            do {
                let container = try await client.getContainer(id: id)

                // Docker Engine API: removing a running container requires force=true.
                // Checked before any side effect (healthcheck stop, DNS cleanup) so a
                // rejected delete leaves the container fully intact. A container still
                // shutting down (.stopping) counts as running, as it does in moby.
                if let container, container.status == .paused, !force {
                    throw Abort(
                        .conflict,
                        reason:
                            "cannot remove container \"\(id)\": container is paused: unpause and then stop the container before removing or force remove"
                    )
                }
                if let container, container.status == .running || container.status == .stopping, !force {
                    throw Abort(
                        .conflict,
                        reason: "cannot remove container \"\(id)\": container is running: stop the container before removing or force remove")
                }
                // `replace` has taken the containers in its VM out to rebuild it.
                if let container, await RebuildingContainers.shared.contains(container.id) {
                    throw Abort(.conflict, reason: "cannot remove container \"\(id)\": it is being rebuilt, try again")
                }
                // container refuses to remove it while others share its network; stopping it first
                // would stop them too.
                if let container, force, container.status.isActive, container.configuration.networkContainer == nil {
                    let guests = NetworkContainerMode.guests(of: container.id, in: try await client.list(showAll: true, filters: [:]))
                    if !guests.isEmpty {
                        throw Abort(
                            .conflict,
                            reason: "cannot remove container \"\(id)\": containers \(guests.joined(separator: ", ")) share its network namespace")
                    }
                }

                if let healthManager = req.application.storage[HealthCheckManagerKey.self] {
                    if container == nil {
                        req.logger.warning("healthcheck stop: container not found for id \(id), falling back — loop may be orphaned")
                    }
                    await healthManager.stop(containerId: container?.id ?? id)
                }

                if let container,
                    let dnsServer = req.application.storage[SocktainerDNSServerKey.self]
                {
                    // Prefer the cached IP — reliable even once the container has genuinely
                    // stopped and Apple Container reports an empty live network list — falling
                    // back to the live snapshot for a container never observed via /start.
                    let containerIP = ContainerStartRoute.dnsAttachmentIP(in: container)
                    ContainerAliasCleanup.unregisterAllAliases(
                        nativeId: container.id,
                        labels: cached?.labels ?? LabelNormalization.restore(container.configuration.labels),
                        cachedIP: cached?.ip ?? containerIP,
                        dnsServer: dnsServer
                    )
                }

                // The runtime resumes a paused container before stopping it.
                if let container, container.status.isActive {
                    try await client.stop(id: id, signal: nil, timeout: nil)
                }
                let pod = await Self.autoRemovedPodCandidate(of: container, client: client)
                try await client.delete(id: id)
                if query.v == true {
                    await removeVolumes(
                        ContainerAnonymousVolumes.names(labels: container?.configuration.labels ?? eventLabels), req.logger)
                }
                if let pod { await Self.cleanUpAutoRemovedPod(pod, client: client, req: req) }
            } catch ClientContainerError.notFound {
                if snapshot != nil || cached != nil {
                    await broadcastRemove()
                }
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                let matchList = matches.joined(separator: ", ")
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matchList)")
            } catch ClientContainerError.conflict(_, let reason) {
                throw Abort(.conflict, reason: "cannot remove container \"\(id)\": \(reason)")
            } catch let abort as Abort {
                // A deliberately-thrown Abort (e.g. the running-container-without-force 409)
                // must propagate as-is, not get rewrapped into a 500 by the catch-all below.
                throw abort
            } catch {
                req.logger.error("Failed to delete container \(id): \(error)")
                throw Abort(.internalServerError, reason: "Failed to delete container: \(error)")
            }

            await broadcastRemove()
            // Docker Engine API: DELETE /containers/{id} returns 204 No Content.
            return .noContent
        }
    }
}

extension ContainerDeleteRoute {
    /// The container whose VM `container` is in, if it never ran; one that ran is left to its exit
    /// observer, whose `die` must come first. Read before `container` is deleted: container then
    /// removes its rootfs, which tells whether it ran.
    static func autoRemovedPodCandidate(of container: ContainerSnapshot?, client: ClientContainerProtocol) async -> ContainerSnapshot? {
        guard let podId = container?.configuration.networkContainer, let pod = try? await client.getContainer(id: podId), pod.hasNeverStarted
        else { return nil }
        return pod
    }

    static func cleanUpAutoRemovedPod(_ pod: ContainerSnapshot, client: ClientContainerProtocol, req: Request) async {
        await cleanUpAutoRemovedPod(
            pod, client: client,
            dnsServer: req.application.storage[SocktainerDNSServerKey.self],
            broadcaster: req.application.storage[EventBroadcasterKey.self])
    }

    /// container removes an `--rm` container with the last container in its VM, even one that
    /// never ran (moby keeps it). The cleanup of such a `pod` is due then.
    static func cleanUpAutoRemovedPod(
        _ pod: ContainerSnapshot, client: ClientContainerProtocol, dnsServer: SocktainerDNSServer?, broadcaster: EventBroadcaster?
    ) async {
        let hexId = DockerContainerID.hexId(for: pod)
        // By exact id: a name that reads as a Docker id prefix would resolve to another.
        guard let listed = try? await client.list(showAll: true, filters: [:]) else { return }
        let state = AutoRemoveGuestProbe.state(pod.id, hexId: hexId, in: listed)
        guard state == .gone || state == .replaced else { return }
        let marked = await ContainerInfoCache.shared.consumeAutoRemove(id: hexId)
        // The mark is in memory; one that never ran has no exit observer to take the recorded option.
        // Kept by name, so a new container's once its name is reused.
        var recorded = false
        if state == .gone { recorded = await PreStartInjectionStore.shared.createOptions(containerId: pod.id).autoRemove }
        guard marked || recorded else { return }
        if state == .gone {
            try? await PreStartInjectionStore.shared.clear(containerId: pod.id)
        }
        await ContainerAutoRemoveCleanup.perform(
            hexId: DockerContainerID.hexId(for: pod),
            nativeId: pod.id,
            fallbackImage: pod.configuration.image.reference,
            fallbackLabels: LabelNormalization.restore(pod.configuration.labels),
            dnsServer: dnsServer,
            broadcaster: broadcaster,
            state: { _, _ in state }
        )
    }
}
