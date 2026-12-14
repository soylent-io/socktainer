import ContainerResource
import Vapor

/// `POST /containers/{id}/pause` and `/unpause`: freeze and thaw the container's VM.
struct ContainerPauseRoute: RouteCollection {
    let client: ClientContainerProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/pause", use: Self.handler(client: client, pause: true))
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/unpause", use: Self.handler(client: client, pause: false))
    }

    static func handler(client: ClientContainerProtocol, pause: Bool) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }
            let container: ContainerSnapshot
            do {
                guard let found = try await client.getContainer(id: id) else {
                    throw Abort(.notFound, reason: "No such container: \(id)")
                }
                container = found
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matches.joined(separator: ", "))")
            }
            let hexId = DockerContainerID.hexId(for: container)

            // moby's messages (daemon/pause.go, daemon/unpause.go).
            do {
                if pause {
                    try await client.pause(id: container.id)
                } else {
                    try await client.unpause(id: container.id)
                }
            } catch ClientContainerError.notRunning {
                throw Abort(.conflict, reason: "Container \(hexId) is not running")
            } catch ClientContainerError.alreadyPaused {
                throw Abort(.conflict, reason: "Container \(hexId) is already paused")
            } catch ClientContainerError.notPaused {
                throw Abort(.conflict, reason: "Container \(hexId) is not paused")
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch {
                req.logger.error("Failed to \(pause ? "pause" : "unpause") container \(id): \(error)")
                throw Abort(.internalServerError, reason: "Cannot \(pause ? "pause" : "unpause") container \(hexId): \(error)")
            }

            await req.application.storage[HealthCheckManagerKey.self]?.setPaused(pause, containerId: container.id)
            await req.application.storage[EventBroadcasterKey.self]?.broadcast(
                DockerEvent.containerEvent(pause ? "pause" : "unpause", container: container))
            return Response(status: .noContent)
        }
    }
}
