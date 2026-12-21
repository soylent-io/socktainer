import Foundation

/// The BuildKit messages socktainer reads or writes (moby/buildkit v0.34
/// `api/services/control/control.proto`, `frontend/gateway/pb/gateway.proto`, containerd
/// `api/services/content/v1`).
enum BuildKitMessages {
    static let solvePath = "/moby.buildkit.v1.Control/Solve"
    static let sessionPath = "/moby.buildkit.v1.Control/Session"
    static let contentReadPath = "/containerd.services.content.v1.Content/Read"
    static let gatewayReturnPath = "/moby.buildkit.v1.frontend.LLBBridge/Return"
    static let gatewayEvaluatePath = "/moby.buildkit.v1.frontend.LLBBridge/Evaluate"
    static let gatewayStatFilePath = "/moby.buildkit.v1.frontend.LLBBridge/StatFile"
    /// The metadata key that names a gateway call's build: the `Ref` of its `Solve`.
    static let buildIDKey = "buildkit-controlapi-buildid"
    static let listWorkersPath = "/moby.buildkit.v1.Control/ListWorkers"
    /// moby's `builder-next/worker/label.HostGatewayIP`.
    static let hostGatewayLabel = "org.mobyproject.buildkit.worker.moby.host-gateway-ip"

    /// Sets label `key` on each `WorkerRecord` (`Labels = 2`) of a `ListWorkersResponse`
    /// (`record = 1`), keeping every other field.
    static func addWorkerLabel(_ data: Data, key: String, value: String) throws -> Data {
        var out = Data()
        for field in try ProtoWire.fields(data) {
            guard field.number == 1, let record = field.bytes else {
                out += field.raw
                continue
            }
            var rewritten = Data()
            for recordField in try ProtoWire.fields(record) {
                if recordField.number == 2, let entry = recordField.bytes, try ProtoWire.mapEntry(entry).key == key {
                    continue
                }
                rewritten += recordField.raw
            }
            rewritten += ProtoWire.mapEntry(2, key: key, value: value)
            out += ProtoWire.bytesField(1, rewritten)
        }
        return out
    }

    /// Rewrites each `moby` exporter of a `SolveRequest` to BuildKit's `image` exporter,
    /// and returns the image names they asked for. Returns the request unchanged and `nil` if it
    /// has none.
    static func rewriteSolveRequest(_ data: Data) throws -> (request: Data, export: [String]?) {
        // SolveRequest: 3 ExporterDeprecated, 4 ExporterAttrsDeprecated, 13 Exporters.
        let fields = try ProtoWire.fields(data)
        let deprecatedIsMoby = fields.contains { $0.number == 3 && $0.string == "moby" }
        var export: [String]?
        var deprecatedAttrs: [String: String] = [:]
        var out = Data()
        var exportersSeen = false

        for field in fields {
            switch field.number {
            case 3 where deprecatedIsMoby:
                out += ProtoWire.stringField(3, "image")
            case 4 where deprecatedIsMoby:
                try record(field, in: &deprecatedAttrs)
                out += field.raw
            case 13:
                guard let exporter = field.bytes else { throw ProtoWire.DecodeError(reason: "bad exporter") }
                exportersSeen = true
                if let rewritten = try rewriteExporter(exporter) {
                    out += ProtoWire.bytesField(13, rewritten.exporter)
                    export = merge(export, rewritten.names)
                } else {
                    out += field.raw
                }
            default:
                out += field.raw
            }
        }
        // BuildKit uses the deprecated fields only when Exporters is empty.
        if deprecatedIsMoby, !exportersSeen {
            export = merge(export, imageNames(attrs: deprecatedAttrs))
        }
        return (out, export)
    }

    /// Records the exporter attribute `field` in `attrs`.
    private static func record(_ field: ProtoWire.Field, in attrs: inout [String: String]) throws {
        guard let entry = field.bytes else { throw ProtoWire.DecodeError(reason: "bad exporter attrs") }
        let (key, value) = try ProtoWire.mapEntry(entry)
        attrs[key] = value
    }

    private static func rewriteExporter(_ data: Data) throws -> (exporter: Data, names: [String])? {
        // Exporter: 1 Type, 2 Attrs.
        let fields = try ProtoWire.fields(data)
        guard fields.contains(where: { $0.number == 1 && $0.string == "moby" }) else { return nil }
        var attrs: [String: String] = [:]
        var out = Data()
        for field in fields {
            switch field.number {
            case 1:
                out += ProtoWire.stringField(1, "image")
            case 2:
                try record(field, in: &attrs)
                out += field.raw
            default:
                out += field.raw
            }
        }
        return (out, imageNames(attrs: attrs))
    }

    private static func imageNames(attrs: [String: String]) -> [String] {
        (attrs["name"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func merge(_ a: [String]?, _ b: [String]) -> [String] {
        guard let a else { return b }
        return a + b.filter { !a.contains($0) }
    }

    /// `SolveRequest.Ref` (field 1).
    static func solveRef(_ data: Data) throws -> String? {
        try ProtoWire.fields(data).last { $0.number == 1 }?.string
    }

    /// The ids of the refs a gateway `ReturnRequest` (`result = 1`) returns, one per platform;
    /// none for an error or an empty (scratch) result. Attestation refs are left out.
    static func returnedRefs(_ data: Data) throws -> [String] {
        // Result: 1 refDeprecated, 2 refsDeprecated (map to id), 3 ref, 4 refs (map to Ref).
        // Ref: 1 id.
        func id(_ ref: Data?) throws -> String? {
            try ref.flatMap { try ProtoWire.fields($0).last { $0.number == 1 }?.string }
        }
        func mapValues(_ map: Data?) throws -> [ProtoWire.Field] {
            try ProtoWire.fields(map ?? Data()).filter { $0.number == 1 }.compactMap { entry in
                try ProtoWire.fields(entry.bytes ?? Data()).last { $0.number == 2 }
            }
        }
        var ids: [String?] = []
        for result in try ProtoWire.fields(data) where result.number == 1 {
            for field in try ProtoWire.fields(result.bytes ?? Data()) {
                switch field.number {
                case 1: ids.append(field.string)
                case 2: ids += try mapValues(field.bytes).map(\.string)
                case 3: ids.append(try id(field.bytes))
                case 4: ids += try mapValues(field.bytes).map { try id($0.bytes) }
                default: continue
                }
            }
        }
        return ids.compactMap(\.self).filter { !$0.isEmpty }
    }

    /// `EvaluateRequest{Ref = 1}`.
    static func evaluateRequest(ref: String) -> Data {
        ProtoWire.stringField(1, ref)
    }

    /// `StatFileRequest{Ref = 1, Path = 2}`.
    static func statFileRequest(ref: String, path: String) -> Data {
        ProtoWire.stringField(1, ref) + ProtoWire.stringField(2, path)
    }

    /// `SolveResponse.ExporterResponse` (field 1).
    static func solveExporterResponse(_ data: Data) throws -> [String: String] {
        var result: [String: String] = [:]
        for field in try ProtoWire.fields(data) where field.number == 1 {
            guard let entry = field.bytes else { continue }
            let (key, value) = try ProtoWire.mapEntry(entry)
            result[key] = value
        }
        return result
    }

    /// `BytesMessage{Data = 1}`.
    static func bytesMessage(_ payload: Data) -> Data {
        ProtoWire.bytesField(1, payload)
    }

    static func bytesMessagePayload(_ data: Data) throws -> Data {
        try ProtoWire.fields(data).first { $0.number == 1 }?.bytes ?? Data()
    }

    /// `ReadContentRequest{digest = 1, offset = 2, size = 3}`; without the last two, the whole blob.
    static func readContentRequest(digest: String) -> Data {
        ProtoWire.stringField(1, digest)
    }

    /// The data of a `ReadContentResponse{offset = 1, data = 2}`.
    static func readContentResponse(_ data: Data) throws -> Data {
        try ProtoWire.fields(data).last { $0.number == 2 && $0.bytes != nil }?.bytes ?? Data()
    }
}
