struct TarManifest: Codable {
    let config: String?
    let repoTags: [String]?
    let layers: [String]?

    enum CodingKeys: String, CodingKey {
        case config = "Config"
        case repoTags = "RepoTags"
        case layers = "Layers"
    }
}

struct OCILayoutIndex: Codable {
    let schemaVersion: Int
    let manifests: [OCILayoutDescriptor]
}

struct OCILayoutDescriptor: Codable {
    let mediaType: String
    let digest: String
    let size: Int
}

struct OCILayoutManifest: Codable {
    let schemaVersion: Int
    let config: OCILayoutDescriptor
    let layers: [OCILayoutDescriptor]
}

extension OCILayoutManifest {
    /// buildkitd writes `"layers": null` for an image without layers.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        config = try container.decode(OCILayoutDescriptor.self, forKey: .config)
        layers = try container.decodeNil(forKey: .layers) ? [] : container.decode([OCILayoutDescriptor].self, forKey: .layers)
    }
}
