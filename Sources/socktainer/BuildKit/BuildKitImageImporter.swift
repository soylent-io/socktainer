import ContainerAPIClient
import ContainerPersistence
import ContainerizationOCI
import CryptoKit
import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import Vapor

/// Reads blobs from buildkitd's content store (`Content.Read` on the control socket).
enum BuildKitContent {
    /// Streams the blob to `file`, checking its digest.
    static func read(digest: String, to file: URL, connection: BuildKitConnection) async throws {
        guard digest.hasPrefix("sha256:") else { throw BuildKitImportError("unsupported digest \(digest)") }
        let stream = try await connection.openStream()
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        try await stream.executeThenClose { inbound, outbound in
            try await outbound.write(GRPCFrames.requestHeaders(path: BuildKitMessages.contentReadPath))
            try await outbound.write(
                GRPCFrames.data(GRPCFraming.frame(BuildKitMessages.readContentRequest(digest: digest)), endStream: true))
            var buffer = Data()
            for try await frame in inbound {
                switch frame {
                case .data(let data):
                    buffer += GRPCFrames.bytes(of: data)
                    for message in try GRPCFraming.takeMessages(from: &buffer) {
                        let chunk = try BuildKitMessages.readContentResponse(message)
                        hasher.update(data: chunk)
                        try handle.write(contentsOf: chunk)
                    }
                case .headers(let headers):
                    if let status = GRPCFrames.status(of: headers.headers), status.code != 0 {
                        throw GRPCCallError(code: status.code, message: status.message)
                    }
                    if headers.endStream { return }
                default:
                    continue
                }
            }
            throw BuildKitImportError("content read of \(digest) ended early")
        }
        let actual = "sha256:" + hasher.finalize().hexString
        guard actual == digest else { throw BuildKitImportError("blob \(digest) read as \(actual)") }
    }

    static let indexTypes: Set<String> = [MediaTypes.index, MediaTypes.dockerManifestList]
    static let manifestTypes: Set<String> = [MediaTypes.imageManifest, MediaTypes.dockerManifest]

    /// Copies the tree under `root` (index, manifests, configs, layers) into the OCI layout
    /// at `layout`, one blob at a time.
    static func copyTree(root: Descriptor, into layout: URL, connection: BuildKitConnection) async throws {
        let blobs = layout.appendingPathComponent("blobs/sha256")
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        var pending = [root]
        var seen = Set<String>()
        while let descriptor = pending.popLast() {
            guard seen.insert(descriptor.digest).inserted else { continue }
            let file = blobs.appendingPathComponent(String(descriptor.digest.dropFirst("sha256:".count)))
            try await read(digest: descriptor.digest, to: file, connection: connection)
            pending += try children(of: descriptor, blob: file)
        }
    }

    static func children(of descriptor: Descriptor, blob: URL) throws -> [Descriptor] {
        if indexTypes.contains(descriptor.mediaType) {
            return try JSONDecoder().decode(Index.self, from: Data(contentsOf: blob)).manifests
        }
        if manifestTypes.contains(descriptor.mediaType) {
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: blob))
            return [manifest.config] + manifest.layers
        }
        return []
    }

    /// `oci-layout` and an `index.json` naming `root` `name` (or nothing: `untagged@<digest>`).
    static func writeLayoutMetadata(root: Descriptor, name: String?, into layout: URL) throws {
        try Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8).write(to: layout.appendingPathComponent("oci-layout"))
        var descriptor = root
        if let name {
            descriptor.annotations = (descriptor.annotations ?? [:]).merging([AnnotationKeys.containerdImageName: name]) { $1 }
        }
        let index = Index(schemaVersion: 2, manifests: [descriptor])
        try JSONEncoder().encode(index).write(to: layout.appendingPathComponent("index.json"))
    }
}

/// The image a rewritten `Solve` exported, into container's image store.
struct BuildKitImageImporter: BuildKitImageImporting {
    let containerSystemConfig: ContainerSystemConfig

    /// The names as the image store keeps them: `x` is `docker.io/library/x:latest`.
    static func storeNames(_ names: [String], containerSystemConfig: ContainerSystemConfig) throws -> [String] {
        var result: [String] = []
        for name in names {
            let normalized = try ClientImage.normalizeReference(name, containerSystemConfig: containerSystemConfig)
            if !result.contains(normalized) { result.append(normalized) }
        }
        return result
    }

    func importImage(descriptorJSON: Data, exportedAs requested: [String], connection: BuildKitConnection, logger: Logger) async throws {
        let root = try JSONDecoder().decode(Descriptor.self, from: descriptorJSON)
        let names = try Self.storeNames(requested, containerSystemConfig: containerSystemConfig)

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("socktainer-buildkit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let layout = work.appendingPathComponent("layout")
        let tar = work.appendingPathComponent("image.tar")

        try await BuildKitContent.copyTree(root: root, into: layout, connection: connection)
        try BuildKitContent.writeLayoutMetadata(root: root, name: names.first, into: layout)
        try ArchiveUtility.create(tarPath: tar, from: layout)
        try? FileManager.default.removeItem(at: layout)

        let loaded = try await ClientImage.load(from: tar.path).images
        guard let image = loaded.first(where: { $0.digest == root.digest }) ?? loaded.first else {
            throw BuildKitImportError("container loaded no image")
        }
        for name in names.dropFirst() {
            _ = try await image.tag(new: name)
        }
        for platform in try await Self.platforms(of: image) {
            try await image.unpack(platform: platform, progressUpdate: { _ in })
        }
        logger.info("BuildKit: imported \(root.digest) as \(names.isEmpty ? image.reference : names.joined(separator: ", "))")
    }

    /// Runnable platforms of the image; attestation manifests (`unknown/unknown`) are skipped.
    static func platforms(of image: ClientImage) async throws -> [Platform?] {
        let index = try await image.index()
        let platforms = index.manifests.compactMap(\.platform).filter { $0.os != "unknown" && $0.architecture != "unknown" }
        return platforms.isEmpty ? [nil] : platforms
    }
}
