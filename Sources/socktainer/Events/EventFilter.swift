import Foundation

/// The `filters` of `GET /events`, as moby applies them (daemon/events/filter.go): an event
/// passes when it satisfies every filter key given, and a key is satisfied by any one of its
/// values, `label` by all of them. Keys moby knows but that cannot match anything here (`daemon`, `node`, `plugin`, …)
/// and unknown keys are accepted and ignored, as dockerd does.
struct EventFilter: Sendable {
    let filters: [String: [String]]

    /// Decodes the `filters` query parameter. Malformed JSON or values are a 400.
    init(param: String?) throws {
        // Every key is allowed: dockerd does not refuse an unknown event filter.
        let keys = param.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?.keys
        filters = try DockerFilterParser.parse(param, allowedKeys: Set(keys.map(Array.init) ?? []))
    }

    init(_ filters: [String: [String]]) { self.filters = filters }

    func matches(_ event: DockerEvent) -> Bool {
        let name = event.Actor.Attributes["name"] ?? ""
        return any("type") { $0 == event.Type }
            && any("event") { $0 == event.Action || event.Action.hasPrefix("\($0):") }  // "exec_start: sh" matches exec_start
            && any("container") {
                // A long name is stored shortened.
                event.Type == "container"
                    && (Self.names($0, id: event.Actor.ID, name: name) || Self.names(ContainerNameUtility.sanitize($0), id: event.Actor.ID, name: name))
            }
            && any("network") { event.Type == "network" && Self.names($0, id: event.Actor.ID, name: name) }
            && any("volume") { event.Type == "volume" && Self.names($0, id: event.Actor.ID, name: name) }
            && any("image") { wanted in
                switch event.Type {
                case "image": return Self.sameImage(wanted, event.Actor.ID) || Self.sameImage(wanted, name)
                case "container": return Self.sameImage(wanted, event.Actor.Attributes["image"] ?? "")
                default: return false
                }
            }
            && (filters["label"] ?? []).allSatisfy { label in
                // `key` or `key=value`, looked up in the event's attributes, where labels are.
                guard let separator = label.firstIndex(of: "=") else { return event.Actor.Attributes[label] != nil }
                return event.Actor.Attributes[String(label[..<separator])] == String(label[label.index(after: separator)...])
            }
    }

    /// True when the filter `key` is absent, or one of its values satisfies `predicate`.
    private func any(_ key: String, _ predicate: (String) -> Bool) -> Bool {
        guard let values = filters[key], !values.isEmpty else { return true }
        return values.contains(where: predicate)
    }

    /// moby's fuzzy match of an object: its id or name, in full or by prefix.
    private static func names(_ wanted: String, id: String, name: String) -> Bool {
        !wanted.isEmpty && (id.hasPrefix(wanted) || name.hasPrefix(wanted))
    }

    /// Whether `wanted` and `actual` name the same image: compared in Docker's short form
    /// (`docker.io/library/alpine` is `alpine`), with or without the tag and digest, as moby does.
    private static func sameImage(_ wanted: String, _ actual: String) -> Bool {
        guard !wanted.isEmpty, !actual.isEmpty, let wanted = ImageListFilter.familiarForms(wanted).first else { return false }
        return ImageListFilter.familiarForms(actual).contains(wanted)
    }
}
