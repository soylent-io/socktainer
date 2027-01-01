import ContainerAPIClient
import ContainerResource
import Foundation
import Vapor

/// Query parameters for GET /containers/{id}/archive
struct ContainerArchiveGetQuery: Content {
    /// Path to a file or directory inside the container
    let path: String
}

/// Query parameters for PUT /containers/{id}/archive
struct ContainerArchivePutQuery: Content {
    /// Path to a directory in the container to extract the archive's contents into
    let path: String
    /// If true, do not overwrite existing directory with non-directory and vice versa
    let noOverwriteDirNonDir: Bool?
    /// If true, copy UID/GID from the source archive
    let copyUIDGID: Bool?
}

struct ContainerArchiveRoute: RouteCollection {
    let containerClient: ClientContainerProtocol
    let archiveClient: ClientArchiveProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(
            .GET,
            pattern: "/containers/{id:.*}/archive",
            use: ContainerArchiveRoute.getHandler(containerClient: containerClient, archiveClient: archiveClient)
        )
        try routes.registerVersionedRoute(
            .PUT,
            pattern: "/containers/{id:.*}/archive",
            use: ContainerArchiveRoute.putHandler(containerClient: containerClient, archiveClient: archiveClient)
        )
        try routes.registerVersionedRoute(
            .HEAD,
            pattern: "/containers/{id:.*}/archive",
            use: ContainerArchiveRoute.headHandler(containerClient: containerClient, archiveClient: archiveClient)
        )
    }

    /// GET /containers/{id}/archive - Get a tar archive of a resource in the filesystem of container id
    static func getHandler(
        containerClient: ClientContainerProtocol,
        archiveClient: ClientArchiveProtocol
    ) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            let query = try req.query.decode(ContainerArchiveGetQuery.self)

            // Verify container exists
            guard let (container, heldKey) = try await containerClient.getContainerHeld(id: id) else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            defer { RenameExclusion.shared.release(heldKey) }

            do {
                let (tarData, stat) = try await archiveClient.getArchive(container: container, path: query.path)

                // Create the path stat header (base64 encoded JSON)
                let statJson = try JSONEncoder().encode(stat)
                let statBase64 = statJson.base64EncodedString()

                var headers = HTTPHeaders()
                headers.add(name: .contentType, value: "application/x-tar")
                headers.add(name: "X-Docker-Container-Path-Stat", value: statBase64)

                // moby emits "archive-path" on a successful GET (daemon/archive_unix.go);
                // HEAD emits nothing.
                if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                    await broadcaster.broadcast(DockerEvent.containerEvent("archive-path", container: container))
                }

                return Response(
                    status: .ok,
                    headers: headers,
                    body: .init(data: tarData)
                )
            } catch let error as ClientArchiveError {
                switch error {
                case .pathNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .rootfsNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .invalidPath:
                    throw Abort(.badRequest, reason: error.localizedDescription)
                case .containerPaused:
                    throw Abort(.conflict, reason: error.localizedDescription)
                default:
                    throw Abort(.internalServerError, reason: error.localizedDescription)
                }
            }
        }
    }

    /// PUT /containers/{id}/archive - Extract an archive of files or folders to a directory in a container
    /// Whether `path` lies on the root filesystem of a container created read-only, and not
    /// under one of its mounts, which stay writable.
    static func isOnReadOnlyRootfs(_ path: String, in container: ContainerSnapshot) -> Bool {
        guard container.configuration.readOnly else { return false }
        let target = path.hasSuffix("/") ? path : path + "/"
        return !container.configuration.mounts.contains { mount in
            let destination = mount.destination.hasSuffix("/") ? mount.destination : mount.destination + "/"
            return target.hasPrefix(destination)
        }
    }

    static func putHandler(
        containerClient: ClientContainerProtocol,
        archiveClient: ClientArchiveProtocol
    ) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            let query = try req.query.decode(ContainerArchivePutQuery.self)

            // Verify container exists
            guard let found = try await containerClient.getContainer(id: id) else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            if Self.isOnReadOnlyRootfs(query.path, in: found) {
                // moby's wording (errdefs.InvalidParameter): refused up front rather than failing mid-extraction with a 500.
                throw Abort(.badRequest, reason: "container rootfs is marked read-only")
            }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let tarPath = tempDir.appendingPathComponent("archive.tar")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            var fileHandle: FileHandle?
            var totalBytesWritten = 0

            do {
                FileManager.default.createFile(atPath: tarPath.path, contents: nil)
                fileHandle = try FileHandle(forWritingTo: tarPath)

                if let bodyData = req.body.data {
                    let data = Data(buffer: bodyData)
                    try fileHandle?.write(contentsOf: data)
                    totalBytesWritten = data.count
                } else {
                    for try await var chunk in req.body {
                        guard let data = chunk.readData(length: chunk.readableBytes) else {
                            continue
                        }
                        try fileHandle?.write(contentsOf: data)
                        totalBytesWritten += data.count
                    }
                }

                try fileHandle?.synchronize()
                try fileHandle?.close()
                fileHandle = nil
            } catch {
                try? fileHandle?.close()
                throw Abort(.badRequest, reason: "Failed to process archive upload: \(error.localizedDescription)")
            }

            guard totalBytesWritten > 0 else {
                throw Abort(.badRequest, reason: "Request body is required")
            }

            // Held only now: the upload may take long.
            guard let (container, heldKey) = try await containerClient.getContainerHeld(id: DockerContainerID.hexId(for: found)) else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            defer { RenameExclusion.shared.release(heldKey) }

            do {
                try await copyingIn(to: container, containerClient: containerClient) { container in
                    try await archiveClient.putArchive(
                        container: container,
                        path: query.path,
                        tarPath: tarPath,
                        noOverwriteDirNonDir: query.noOverwriteDirNonDir ?? false
                    )
                }

                // moby emits "extract-to-dir" after a successful extraction
                // (daemon/archive_unix.go).
                if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                    await broadcaster.broadcast(DockerEvent.containerEvent("extract-to-dir", container: container))
                }

                return Response(status: .ok)
            } catch let error as ClientArchiveError {
                switch error {
                case .pathNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .rootfsNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .invalidPath:
                    throw Abort(.badRequest, reason: error.localizedDescription)
                case .invalidArchive:
                    throw Abort(.badRequest, reason: error.localizedDescription)
                case .containerPaused, .journalNeedsRecovery:
                    throw Abort(.conflict, reason: error.localizedDescription)
                default:
                    throw Abort(.internalServerError, reason: error.localizedDescription)
                }
            }
        }
    }

    /// Runs `copy` with the container as it is now. A copy into a stopped one changes its files on
    /// the host: a start under way would miss them, and another copy meanwhile would be lost.
    private static func copyingIn(
        to container: ContainerSnapshot, containerClient: ClientContainerProtocol,
        _ copy: @escaping @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws {
        let (id, hexId) = (container.id, DockerContainerID.hexId(for: container))
        var container = container
        let deadline = ContinuousClock.now + .seconds(10)
        while !container.status.isActive {
            let changed: ContainerSnapshot? = try await ContainerLifecycleGate.shared.serialized(id: id) {
                try await ContainerLifecycleGate.files.serialized(id: id) {
                    let found: ContainerSnapshot?
                    do {
                        found = try await containerClient.getContainer(hexId: hexId, nativeId: id)
                    } catch ClientContainerError.ambiguousId {
                        found = nil  // It is gone, and its name is now a prefix of others' ids.
                    }
                    guard let now = found else { throw Abort(.notFound, reason: "No such container: \(id)") }
                    guard !now.status.isActiveOrStopping else { return now }
                    try await copy(now)
                    return nil
                }
            }
            guard let changed else { return }
            container = changed
            guard container.status == .stopping else { continue }
            guard ContinuousClock.now < deadline else {
                throw Abort(.conflict, reason: "container \(id) is stopping, try again once it has stopped")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await copy(container)
    }

    /// HEAD /containers/{id}/archive - Get information about files in a container
    static func headHandler(
        containerClient: ClientContainerProtocol,
        archiveClient: ClientArchiveProtocol
    ) -> @Sendable (Request) async throws -> Response {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            let query = try req.query.decode(ContainerArchiveGetQuery.self)

            // Verify container exists
            guard let (container, heldKey) = try await containerClient.getContainerHeld(id: id) else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            defer { RenameExclusion.shared.release(heldKey) }

            do {
                let stat = try await archiveClient.statPath(container: container, path: query.path)

                // Create the path stat header (base64 encoded JSON)
                let statJson = try JSONEncoder().encode(stat)
                let statBase64 = statJson.base64EncodedString()

                var headers = HTTPHeaders()
                headers.add(name: "X-Docker-Container-Path-Stat", value: statBase64)

                return Response(status: .ok, headers: headers)
            } catch let error as ClientArchiveError {
                switch error {
                case .pathNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .rootfsNotFound:
                    throw Abort(.notFound, reason: error.localizedDescription)
                case .invalidPath:
                    throw Abort(.badRequest, reason: error.localizedDescription)
                case .containerPaused:
                    throw Abort(.conflict, reason: error.localizedDescription)
                default:
                    throw Abort(.internalServerError, reason: error.localizedDescription)
                }
            }
        }
    }
}
