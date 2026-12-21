import ContainerAPIClient
import Containerization
import ContainerizationError
import ContainerizationOCI
import Foundation
import Vapor

public typealias Platform = ContainerizationOCI.Platform

public func currentPlatform() -> Platform {
    Platform.current
}

/// Docker's `GET /info` reports `Architecture` in the `uname -m` convention
/// (`aarch64`, `x86_64`), not the OCI/GOARCH convention (`arm64`, `amd64`) that
/// `Platform.current.architecture` returns. Clients that key off `/info`
/// Architecture (e.g. MiniStack's Lambda arch detection) reject `arm64`. Map to the
/// Docker/uname value so socktainer matches real Docker on Apple Silicon.
public func dockerInfoArchitecture(_ ociArchitecture: String) -> String {
    switch ociArchitecture {
    case "arm64", "aarch64": return "aarch64"
    case "amd64", "x86_64": return "x86_64"
    default: return ociArchitecture
    }
}

/// Parses a JSON OCI platform like moby's `httputils.DecodePlatform`, used by
/// push, save, load, inspect and history; a bad value is a 400 with moby's text.
/// Plain text, which moby refuses there, is still taken via `mobyPlatform`.
public func mobyJSONPlatform(_ value: String) throws -> Platform {
    struct Fields: Decodable {
        var os: String?
        var architecture: String?
        var variant: String?
        var osVersion: String?
        var osFeatures: [String]?
        enum CodingKeys: String, CodingKey {
            case os, architecture, variant
            case osVersion = "os.version"
            case osFeatures = "os.features"
        }
    }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.first == "{" else {
        return try mobyPlatform(value)
    }
    let fields: Fields
    do {
        fields = try JSONDecoder().decode(Fields.self, from: Data(trimmed.utf8))
    } catch {
        throw Abort(.badRequest, reason: "failed to parse platform: \(jsonErrorDetail(error))")
    }
    let os = fields.os ?? ""
    let architecture = fields.architecture ?? ""
    let variant = fields.variant ?? ""
    if os.isEmpty && architecture.isEmpty && !(variant.isEmpty && (fields.osVersion ?? "").isEmpty && (fields.osFeatures ?? []).isEmpty) {
        throw Abort(.badRequest, reason: "optional platform fields provided, but OS and Architecture are missing")
    }
    if os.isEmpty || architecture.isEmpty {
        throw Abort(.badRequest, reason: "both OS and Architecture must be provided")
    }
    return Platform(arch: architecture, os: os, variant: variant.isEmpty ? nil : variant)
}

private func jsonErrorDetail(_ error: Error) -> String {
    switch error as? DecodingError {
    case .dataCorrupted(let context), .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context):
        return context.debugDescription
    default:
        return error.localizedDescription
    }
}

private let platformOSPattern = #"^([A-Za-z0-9_-]+)(?:\(([A-Za-z0-9_.-]*)\))?$"#
private let platformComponentPattern = #"^[A-Za-z0-9_.-]+$"#
// `Regex` isn't Sendable for its transform closures; these have none, and matching doesn't change them.
nonisolated(unsafe) private let platformOSRegex = try! Regex(platformOSPattern)
nonisolated(unsafe) private let platformComponentRegex = try! Regex(platformComponentPattern)

/// Parses a platform string like moby's containerd `platforms.Parse`, so a bad
/// value is a 400 with moby's text. An OS or arch alone gets the other filled in.
public func mobyPlatform(_ specifier: String) throws -> Platform {
    func invalid(_ detail: String) -> Abort {
        Abort(.badRequest, reason: "\(detail): invalid argument")
    }
    let quoted = "\"\(specifier)\""
    if specifier.contains("*") {
        throw invalid("\(quoted): wildcards not yet supported")
    }
    var parts = specifier.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
    guard let osMatch = try platformOSRegex.wholeMatch(in: parts[0]), let osName = osMatch.output[1].substring else {
        throw invalid(
            "\"\(parts[0])\" is an invalid OS component of \(quoted): OSAndVersion specifier component must match \"\(platformOSPattern)\"")
    }
    for part in parts.dropFirst() where part.wholeMatch(of: platformComponentRegex) == nil {
        throw invalid("\"\(part)\" is an invalid component of \(quoted): platform specifier component must match \"\(platformComponentPattern)\"")
    }
    // containerd lowercases the architecture and variant too (normalizeArch).
    parts = parts.map { $0.lowercased() }
    parts[0] = osName.lowercased() == "macos" ? "darwin" : osName.lowercased()
    switch parts.count {
    case 1 where knownPlatformOSes.contains(parts[0]):
        parts.append(Arch.hostArchitecture().rawValue)
    case 1 where knownPlatformArchitectures.contains(parts[0]):
        parts.insert("linux", at: 0)
    case 1:
        throw invalid("\(quoted): unknown operating system or architecture")
    case 4:
        throw invalid("\(quoted): cannot parse platform specifier")
    default:
        break
    }
    // containerd's normalizeArch makes `armel` arm/v6, where `Platform(from:)` would make it arm/v7.
    if parts[1] == "armel" {
        parts = [parts[0], "arm", "v6"]
    }
    do {
        return try Platform(from: parts.joined(separator: "/"))
    } catch let error as ContainerizationError {
        throw Abort(.badRequest, reason: "invalid platform \(quoted): \(error.message)")
    }
}

/// `mobyPlatform` for an optional query value; nil or empty means none, as in moby.
public func mobyPlatform(query value: String?) throws -> Platform? {
    try value.flatMap { $0.isEmpty ? nil : try mobyPlatform($0) }
}

/// `mobyJSONPlatform` for an optional query value; nil or empty means none, as in moby.
public func mobyJSONPlatform(query value: String?) throws -> Platform? {
    try value.flatMap { $0.isEmpty ? nil : try mobyJSONPlatform($0) }
}

// containerd's isKnownOS / isKnownArch, plus the arch aliases its normalizeArch maps
// (see also ContainerizationOCI's Platform.normalizeArch).
private let knownPlatformOSes: Set<String> = [
    "aix", "android", "darwin", "dragonfly", "freebsd", "hurd", "illumos", "ios", "js", "linux", "nacl", "netbsd", "openbsd", "plan9",
    "solaris", "windows", "zos",
]
private let knownPlatformArchitectures: Set<String> = [
    "386", "amd64", "amd64p32", "arm", "armbe", "arm64", "arm64be", "ppc64", "ppc64le", "loong64", "mips", "mipsle", "mips64", "mips64le",
    "mips64p32", "mips64p32le", "ppc", "riscv", "riscv64", "s390", "s390x", "sparc", "sparc64", "wasm",
    "i386", "x86_64", "x86-64", "aarch64", "armhf", "armel",
]

public func requestedOrDefaultPlatform(_ requestedPlatform: Platform?) -> Platform {
    requestedPlatform ?? Platform.current
}

public func preferredPlatformMatches(
    _ leftPlatform: Platform?,
    over rightPlatform: Platform?,
    preferredPlatform: Platform
) -> Bool {
    let leftExactMatch = leftPlatform == preferredPlatform
    let rightExactMatch = rightPlatform == preferredPlatform
    if leftExactMatch != rightExactMatch {
        return leftExactMatch
    }

    let leftArchitectureMatch = leftPlatform?.architecture == preferredPlatform.architecture
    let rightArchitectureMatch = rightPlatform?.architecture == preferredPlatform.architecture
    if leftArchitectureMatch != rightArchitectureMatch {
        return leftArchitectureMatch
    }

    let leftOSMatch = leftPlatform?.os == preferredPlatform.os
    let rightOSMatch = rightPlatform?.os == preferredPlatform.os
    if leftOSMatch != rightOSMatch {
        return leftOSMatch
    }

    return false
}
