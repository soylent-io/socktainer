import ContainerPersistence
import ContainerizationOCI
import CryptoKit
import Foundation
import NIOPosix
import Testing
import Vapor

@testable import socktainer

@Suite("BuildKit content copy")
struct BuildKitContentTests {
    static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func descriptor(_ mediaType: String, _ data: Data, platform: Platform? = nil) -> Descriptor {
        Descriptor(mediaType: mediaType, digest: digest(data), size: Int64(data.count), platform: platform)
    }

    /// Serves `blobs` on Content.Read in 3-byte chunks.
    static func contentStore(_ blobs: [String: Data]) -> FakeHandler {
        { call in
            guard call.path == BuildKitMessages.contentReadPath, let request = call.messages.first,
                let digest = try? ProtoWire.fields(request).first(where: { $0.number == 1 })?.string
            else { return ([], 12) }
            guard let blob = blobs[digest] else { return ([], 5) }
            var messages: [Data] = []
            var offset = 0
            while offset < blob.count {
                let chunk = blob[offset..<min(offset + 3, blob.count)]
                messages.append(ProtoWire.varintField(1, UInt64(offset)) + ProtoWire.bytesField(2, Data(chunk)))
                offset += chunk.count
            }
            return (messages, 0)
        }
    }

    @Test("The tree under an index lands in the OCI layout, blob by blob")
    func copiesTree() async throws {
        let config = Data(#"{"architecture":"amd64","os":"linux"}"#.utf8)
        let layer = Data("layer-bytes".utf8)
        let manifest = try JSONEncoder().encode(
            Manifest(config: Self.descriptor(MediaTypes.imageConfig, config), layers: [Self.descriptor(MediaTypes.imageLayerGzip, layer)]))
        let index = try JSONEncoder().encode(
            Index(manifests: [Self.descriptor(MediaTypes.imageManifest, manifest, platform: Platform(arch: "amd64", os: "linux"))]))
        let blobs = [config, layer, manifest, index].reduce(into: [String: Data]()) { $0[Self.digest($1)] = $1 }

        let fake = FakeBuildKit(handler: Self.contentStore(blobs))
        let connection = try await BuildKitConnection.open(
            dialer: fake, eventLoop: MultiThreadedEventLoopGroup.singleton.next(), logger: Logger(label: "test"))
        let layout = FileManager.default.temporaryDirectory.appendingPathComponent("bk-content-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: layout) }

        let root = Self.descriptor(MediaTypes.index, index)
        try await BuildKitContent.copyTree(root: root, into: layout, connection: connection)
        try BuildKitContent.writeLayoutMetadata(root: root, name: "docker.io/library/x:latest", into: layout)
        await connection.close()

        for (digest, data) in blobs {
            let file = layout.appendingPathComponent("blobs/sha256/\(digest.dropFirst(7))")
            #expect(try Data(contentsOf: file) == data)
        }
        let written = try JSONDecoder().decode(Index.self, from: Data(contentsOf: layout.appendingPathComponent("index.json")))
        #expect(written.manifests.first?.digest == root.digest)
        #expect(written.manifests.first?.annotations?[AnnotationKeys.containerdImageName] == "docker.io/library/x:latest")
        #expect(FileManager.default.fileExists(atPath: layout.appendingPathComponent("oci-layout").path))
        #expect(fake.finished == 1)
    }

    @Test("An image without layers (FROM scratch and metadata only), for which buildkitd writes null, has only its config")
    func nullLayers() throws {
        let config = String(decoding: try JSONEncoder().encode(Self.descriptor(MediaTypes.imageConfig, Data("{}".utf8))), as: UTF8.self)
        let blob = Data(#"{"schemaVersion":2,"mediaType":"\#(MediaTypes.imageManifest)","config":\#(config),"layers":null}"#.utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bk-manifest-\(UUID().uuidString)")
        try blob.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let children = try BuildKitContent.children(of: Self.descriptor(MediaTypes.imageManifest, blob), blob: file)
        #expect(children.map(\.mediaType) == [MediaTypes.imageConfig])
    }

    @Test("A blob that does not match its digest is an error")
    func badDigest() async throws {
        let blob = Data("blob".utf8)
        let wrong = "sha256:" + String(repeating: "0", count: 64)
        let fake = FakeBuildKit(handler: Self.contentStore([wrong: blob]))
        let connection = try await BuildKitConnection.open(
            dialer: fake, eventLoop: MultiThreadedEventLoopGroup.singleton.next(), logger: Logger(label: "test"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bk-blob-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: BuildKitImportError.self) {
            try await BuildKitContent.read(digest: wrong, to: file, connection: connection)
        }
        await connection.close()
    }

    @Test("A blob buildkitd lacks is its gRPC error")
    func missingBlob() async throws {
        let fake = FakeBuildKit(handler: Self.contentStore([:]))
        let connection = try await BuildKitConnection.open(
            dialer: fake, eventLoop: MultiThreadedEventLoopGroup.singleton.next(), logger: Logger(label: "test"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bk-blob-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: GRPCCallError.self) {
            try await BuildKitContent.read(digest: "sha256:" + String(repeating: "1", count: 64), to: file, connection: connection)
        }
        await connection.close()
    }
}

/// buildx sends `-t x` as name `x`; the store keys images by full name, so `docker run x`
/// missed an image stored as `x:latest`.
@Suite("BuildKit import names")
struct BuildKitImportNameTests {
    @Test("Names are stored as docker run looks them up")
    func storeNames() throws {
        let names = try BuildKitImageImporter.storeNames(
            ["x", "x:latest", "docker.io/library/y:2", "reg.example:5000/z"], containerSystemConfig: ContainerSystemConfig())
        #expect(names == ["docker.io/library/x:latest", "docker.io/library/y:2", "reg.example:5000/z:latest"])
    }
}
