import Foundation
import Testing
import Vapor

@testable import socktainer

@Suite("BuildKit wire messages")
struct BuildKitMessagesTests {
    typealias W = ProtoWire

    static func exporter(_ type: String, _ attrs: [(String, String)]) -> Data {
        W.stringField(1, type) + attrs.map { W.mapEntry(2, key: $0.0, value: $0.1) }.reduce(Data(), +)
    }

    static func attrs(ofExporter data: Data) throws -> (type: String, attrs: [String: String]) {
        var type = ""
        var attrs: [String: String] = [:]
        for field in try W.fields(data) {
            if field.number == 1 { type = field.string ?? "" }
            if field.number == 2, let entry = field.bytes {
                let (k, v) = try W.mapEntry(entry)
                attrs[k] = v
            }
        }
        return (type, attrs)
    }

    @Test("Hand-encoded Exporter{Type: moby} parses")
    func handEncoded() throws {
        // SolveRequest{Exporters: [Exporter{Type: "moby"}]}: tag 0x6a, length 6, then 0x0a 0x04 "moby".
        let request = Data([0x6a, 0x06, 0x0a, 0x04]) + Data("moby".utf8)
        let (rewritten, export) = try BuildKitMessages.rewriteSolveRequest(request)
        #expect(export == [])
        let exporter = try #require(W.fields(rewritten).first { $0.number == 13 }?.bytes)
        let parsed = try Self.attrs(ofExporter: exporter)
        #expect(parsed.type == "image")
        #expect(parsed.attrs.isEmpty)
    }

    @Test("moby becomes image; names, push and other fields are kept")
    func rewritesMoby() throws {
        let unknown = W.varintField(99, 7)
        let request =
            W.stringField(1, "ref1")
            + W.bytesField(13, Self.exporter("moby", [("name", "x, docker.io/library/y:2"), ("push", "true"), ("store", "true")]))
            + W.stringField(6, "dockerfile.v0")
            + unknown
        let (rewritten, export) = try BuildKitMessages.rewriteSolveRequest(request)
        #expect(export == ["x", "docker.io/library/y:2"])

        let fields = try W.fields(rewritten)
        #expect(fields.map(\.number) == [1, 13, 6, 99])
        #expect(fields[0].raw == W.stringField(1, "ref1"))
        #expect(fields[2].raw == W.stringField(6, "dockerfile.v0"))
        #expect(fields[3].raw == unknown)
        let parsed = try Self.attrs(ofExporter: try #require(fields[1].bytes))
        #expect(parsed.type == "image")
        #expect(parsed.attrs == ["name": "x, docker.io/library/y:2", "push": "true", "store": "true"])
    }

    @Test("Other exporters pass unchanged")
    func keepsOthers() throws {
        let request =
            W.bytesField(13, Self.exporter("local", [("dest", "out")]))
            + W.bytesField(13, Self.exporter("oci", []))
        let (rewritten, export) = try BuildKitMessages.rewriteSolveRequest(request)
        #expect(export == nil)
        #expect(rewritten == request)
    }

    @Test("Deprecated exporter fields are rewritten too")
    func deprecated() throws {
        let request = W.stringField(3, "moby") + W.mapEntry(4, key: "name", value: "x") + W.mapEntry(4, key: "unpack", value: "true")
        let (rewritten, export) = try BuildKitMessages.rewriteSolveRequest(request)
        #expect(export == ["x"])
        var type = ""
        var attrs: [String: String] = [:]
        for field in try W.fields(rewritten) {
            if field.number == 3 { type = field.string ?? "" }
            if field.number == 4 {
                let (k, v) = try W.mapEntry(try #require(field.bytes))
                attrs[k] = v
            }
        }
        #expect(type == "image")
        #expect(attrs == ["name": "x", "unpack": "true"])
    }

    @Test("Deprecated fields next to Exporters: the export comes from Exporters")
    func deprecatedAndExporters() throws {
        let request =
            W.stringField(3, "moby") + W.mapEntry(4, key: "name", value: "x")
            + W.bytesField(13, Self.exporter("moby", [("name", "x")]))
        let (_, export) = try BuildKitMessages.rewriteSolveRequest(request)
        #expect(export == ["x"])
    }

    @Test("A truncated request is an error")
    func truncated() {
        #expect(throws: ProtoWire.DecodeError.self) {
            try BuildKitMessages.rewriteSolveRequest(Data([0x6a, 0x10, 0x0a]))
        }
    }

    @Test("The refs a gateway Return returns, in each of Result's encodings")
    func returnedRefs() throws {
        func ref(_ id: String) -> Data { W.stringField(1, id) + W.bytesField(2, Data("def".utf8)) }
        func returned(_ result: Data) throws -> [String] { try BuildKitMessages.returnedRefs(W.bytesField(1, result)) }
        let metadata = W.mapEntry(10, key: "k", value: "v")

        #expect(try returned(W.bytesField(3, ref("a")) + metadata) == ["a"])
        let map = [("linux/amd64", "a"), ("linux/arm64", "b")]
        let refs = map.map { W.bytesField(1, W.stringField(1, $0.0) + W.bytesField(2, ref($0.1))) }.reduce(Data(), +)
        #expect(try returned(W.bytesField(4, refs)) == ["a", "b"])
        #expect(try returned(W.stringField(1, "a")) == ["a"])
        #expect(try returned(W.bytesField(2, map.map { W.mapEntry(1, key: $0.0, value: $0.1) }.reduce(Data(), +))) == ["a", "b"])
        // A scratch image, and an error.
        #expect(try returned(W.bytesField(3, Data()) + metadata) == [])
        #expect(try BuildKitMessages.returnedRefs(W.bytesField(2, W.stringField(2, "failed"))) == [])
    }

    @Test("SolveResponse exporter response")
    func solveResponse() throws {
        let response = W.mapEntry(1, key: "containerimage.digest", value: "sha256:ab") + W.mapEntry(1, key: "k", value: "v")
        #expect(try BuildKitMessages.solveExporterResponse(response) == ["containerimage.digest": "sha256:ab", "k": "v"])
    }

    @Test("gRPC framing keeps a partial message for later")
    func framing() throws {
        var buffer = GRPCFraming.frame(Data("one".utf8)) + GRPCFraming.frame(Data("two".utf8))
        let partial = buffer.suffix(4)
        buffer = buffer.dropLast(4)
        #expect(try GRPCFraming.takeMessages(from: &buffer) == [Data("one".utf8)])
        buffer += partial
        #expect(try GRPCFraming.takeMessages(from: &buffer) == [Data("two".utf8)])
        #expect(buffer.isEmpty)
    }

    @Test("Compressed gRPC messages are refused")
    func compressed() {
        var buffer = Data([1, 0, 0, 0, 1, 0])
        #expect(throws: GRPCFraming.FrameError.self) { try GRPCFraming.takeMessages(from: &buffer) }
    }

    @Test("BytesMessage and ReadContent messages")
    func smallMessages() throws {
        #expect(try BuildKitMessages.bytesMessagePayload(BuildKitMessages.bytesMessage(Data("hi".utf8))) == Data("hi".utf8))
        #expect(try BuildKitMessages.bytesMessagePayload(Data()) == Data())
        #expect(BuildKitMessages.readContentRequest(digest: "sha256:ab") == W.stringField(1, "sha256:ab"))
        let response = W.varintField(1, 300) + W.bytesField(2, Data("blob".utf8))
        #expect(try BuildKitMessages.readContentResponse(response) == Data("blob".utf8))
    }

    @Test("grpc-message percent-encoding")
    func percentEncoding() {
        #expect(GRPCFrames.percentEncode("a b%\nü") == "a b%25%0A%C3%BC")
        #expect(GRPCFrames.percentDecode("a b%25%0A%C3%BC") == "a b%\nü")
    }

    @Test("Session metadata: only X-Docker-Expose-Session-* headers, lowercased")
    func sessionMetadata() {
        var headers = HTTPHeaders([
            ("X-Docker-Expose-Session-Uuid", "u1"),
            ("X-Docker-Expose-Session-Grpc-Method", "/a"),
            ("X-Docker-Expose-Session-Grpc-Method", "/b"),
            ("Upgrade", "h2c"),
        ])
        headers.add(name: "Content-Length", value: "0")
        let metadata = BuildKitSessionProxy.metadata(from: headers)
        #expect(metadata.map(\.0) == ["x-docker-expose-session-uuid", "x-docker-expose-session-grpc-method", "x-docker-expose-session-grpc-method"])
        #expect(metadata.map(\.1) == ["u1", "/a", "/b"])
    }
}
