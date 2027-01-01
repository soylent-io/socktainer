import ContainerResource
import Containerization
import ContainerizationError
import Vapor

struct ContainerUpdateRequest: Content {
    let RestartPolicy: RestartPolicy?
    let Memory: Int64?
    let MemorySwap: Int64?
    let MemoryReservation: Int64?
    let NanoCpus: Int64?
    let CpuShares: Int64?
    let CpuPeriod: Int64?
    let CpuQuota: Int64?
    let CpusetCpus: String?
    let PidsLimit: Int64?
    let BlkioWeight: Int?
}

struct ContainerUpdateResponse: Content {
    let Warnings: [String]
}

struct ContainerUpdateRoute: RouteCollection {
    let client: ClientContainerProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/update", use: ContainerUpdateRoute.handler(client: client))
    }

    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let containerId = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }
            let container: ContainerSnapshot
            do {
                guard let found = try await client.getContainer(id: containerId) else {
                    throw Abort(.notFound, reason: "No such container: \(containerId)")
                }
                container = found
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
            }

            let body = try req.content.decode(ContainerUpdateRequest.self)
            let fixedResources = Self.requestedFixedResources(body)
            let memory = body.Memory.flatMap { $0 != 0 ? $0 : nil }
            let policy = body.RestartPolicy.flatMap { $0.Name.isEmpty ? nil : $0 }

            guard policy != nil || memory != nil else {
                guard fixedResources.isEmpty else {
                    throw Abort(
                        .badRequest,
                        reason: "Cannot update \(fixedResources.joined(separator: ", ")): Apple Container VM resources are fixed at create time")
                }
                throw Abort(.badRequest, reason: "Nothing to update: no updatable fields in request")
            }

            if let policy, let error = RestartPolicyManager.validatePolicy(policy, supported: req.application.enforcesRestartPolicies) {
                throw Abort(.badRequest, reason: error)
            }

            var warnings: [String] = []
            let hexId = DockerContainerID.hexId(for: container)
            if let memory {
                let bytes = try Self.checkMemory(memory, swap: body.MemorySwap ?? 0, container: container, hexId: hexId)
                // A stopped container's next start boots with its start size, so asking for it changes nothing.
                if container.status.isActive || bytes != container.configuration.resources.memoryInBytes {
                    do {
                        try client.enforceContainerRunning(container: container)
                        try await Self.setMemory(bytes, of: container, hexId: hexId, client: client)
                    } catch ClientContainerError.paused {
                        throw Abort(.conflict, reason: "Cannot update container \(hexId): container is paused, unpause it to change its memory")
                    } catch ClientContainerError.notRunning {
                        throw Abort(
                            .conflict,
                            reason:
                                "Cannot update container \(hexId): Memory can only change while the container runs, its VM size is fixed at create time")
                    } catch ClientContainerError.conflict(_, let reason) {
                        throw Abort(.conflict, reason: "Cannot update container \(hexId): \(reason)")
                    } catch ClientContainerError.notFound {
                        throw Abort(.notFound, reason: "No such container: \(containerId)")
                    } catch {
                        req.logger.error("Failed to set the memory of container \(containerId): \(error)")
                        throw Abort(.internalServerError, reason: "Cannot update container \(hexId): \(error)")
                    }
                }
                if let swap = body.MemorySwap, swap > memory {
                    warnings.append("Ignored MemorySwap: swap limits are not supported, memory is limited without swap")
                }
            }

            if let policy {
                await RestartPolicyOverrideStore.shared.set(id: hexId, policy: policy)
            }

            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                await broadcaster.broadcast(
                    DockerEvent.simpleEvent(
                        id: hexId,
                        type: "container",
                        status: "update",
                        image: container.configuration.image.reference,
                        name: container.id,
                        labels: LabelNormalization.restore(container.configuration.labels)
                    ))
            }

            if !fixedResources.isEmpty {
                warnings.append("Ignored \(fixedResources.joined(separator: ", ")): Apple Container VM resources are fixed at create time")
            }
            return try await ContainerUpdateResponse(Warnings: warnings).encodeResponse(status: .ok, for: req)
        }
    }

    /// Sets the memory limit of `container`, seen running, and records it.
    private static func setMemory(_ bytes: UInt64, of container: ContainerSnapshot, hexId: String, client: ClientContainerProtocol) async throws {
        try await MemoryLimitStore.shared.serialized(hexId: hexId) {
            do {
                try await client.holding(container) { nativeId in
                    try await client.setMemory(id: nativeId, bytes: bytes)
                }
            } catch let error as ClientContainerError where error.isConflict {
                throw error  // refused before any change
            } catch {
                await MemoryLimitStore.shared.remove(id: hexId)  // the limit in force is unknown
                throw error
            }
            // Recorded only for the run `container` was seen in: it may have restarted meanwhile.
            let now = try? await client.getContainer(hexId: hexId, nativeId: container.id)
            if let now, now.status.isActive, now.startedDate == container.startedDate {
                await MemoryLimitStore.shared.set(bytes, hexId: hexId, startedDate: container.startedDate)
            } else {
                await MemoryLimitStore.shared.remove(id: hexId)  // the limit in force is unknown
            }
        }
    }

    /// moby's checks (daemon/daemon_unix.go verifyPlatformContainerResources), then what
    /// `setMemory` allows: no more than the container started with, container's minimum.
    static func checkMemory(_ memory: Int64, swap: Int64, container: ContainerSnapshot, hexId: String) throws -> UInt64 {
        guard memory >= Int64(6.mib()) else {
            throw Abort(.badRequest, reason: "Minimum memory limit allowed is 6MB")
        }
        if swap > 0, swap < memory {
            throw Abort(.badRequest, reason: "Minimum memoryswap limit should be larger than memory limit, see usage")
        }
        let bytes = UInt64(memory)
        let started = container.configuration.resources.memoryInBytes
        guard bytes <= started else {
            throw Abort(
                .badRequest,
                reason: "Cannot update container \(hexId): Memory \(bytes) is above the \(started) bytes the container started with")
        }
        do {
            try ContainerConfiguration.Resources.validate(memoryInBytes: bytes)
        } catch let error as ContainerizationError {
            throw Abort(.badRequest, reason: "Cannot update container \(hexId): \(error.message)")
        }
        return bytes
    }

    /// Fields that need a new VM. MemorySwap goes with Memory when both are set.
    static func requestedFixedResources(_ body: ContainerUpdateRequest) -> [String] {
        var fields: [String] = []
        if (body.Memory ?? 0) == 0, let value = body.MemorySwap, value != 0 { fields.append("MemorySwap") }
        if let value = body.MemoryReservation, value != 0 { fields.append("MemoryReservation") }
        if let value = body.NanoCpus, value != 0 { fields.append("NanoCpus") }
        if let value = body.CpuShares, value != 0 { fields.append("CpuShares") }
        if let value = body.CpuPeriod, value != 0 { fields.append("CpuPeriod") }
        if let value = body.CpuQuota, value != 0 { fields.append("CpuQuota") }
        if let value = body.CpusetCpus, !value.isEmpty { fields.append("CpusetCpus") }
        // PidsLimit is moby's one pointer resource: 0/-1 mean unlimited, null means no change.
        if body.PidsLimit != nil { fields.append("PidsLimit") }
        if let value = body.BlkioWeight, value != 0 { fields.append("BlkioWeight") }
        return fields
    }
}
