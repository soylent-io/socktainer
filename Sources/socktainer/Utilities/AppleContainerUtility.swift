import ContainerAPIClient
import Containerization
import ContainerizationError
import Foundation

public func getLinuxDefaultKernelName() async throws -> String {
    let kernel = try await ClientKernel.getDefaultKernel(for: SystemPlatform.current)
    let pathString = kernel.path.path
    let components = pathString.split(separator: "/")
    return components.last.map(String.init) ?? pathString
}

public func stripSubnetFromIP(_ ipAddress: String?) -> String? {
    guard let ipAddress = ipAddress else { return nil }
    return ipAddress.components(separatedBy: "/").first
}

/// Utility for checking Apple Container daemon version compatibility
public struct AppleContainerVersionCheck {

    /// Extracts a semantic version with an optional pre-release (e.g. 0.6.0, 1.7.1-multiarch.1)
    /// from a longer version string
    static func extractSemver(from text: String) -> String? {
        // Look for the first occurrence of X.Y.Z[-pre]
        let pattern = "\\b\\d+\\.\\d+\\.\\d+(?:-[0-9A-Za-z.-]*[0-9A-Za-z])?\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(location: 0, length: text.utf16.count)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        if let range = Range(match.range, in: text) {
            return String(text[range])
        }
        return nil
    }

    /// A parsed `X.Y.Z[-pre]`, ordered by semver 2.0 precedence.
    struct SemanticVersion: Comparable {
        let core: [Int]
        let preRelease: [String]

        init?(_ text: String) {
            let parts = text.split(separator: "-", maxSplits: 1)
            let coreParts = parts.first?.split(separator: ".") ?? []
            let core = coreParts.compactMap { Int($0) }
            guard coreParts.count == 3, core.count == 3 else { return nil }
            self.core = core
            self.preRelease = parts.count > 1 ? parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init) : []
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
            // A release outranks its pre-releases.
            if lhs.preRelease.isEmpty || rhs.preRelease.isEmpty { return !lhs.preRelease.isEmpty && rhs.preRelease.isEmpty }
            for (left, right) in zip(lhs.preRelease, rhs.preRelease) where left != right {
                switch (Int(left), Int(right)) {
                case (let left?, let right?): return left < right
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): return left < right
                }
            }
            return lhs.preRelease.count < rhs.preRelease.count
        }
    }

    /// How an installed Apple Container version relates to the one socktainer was built against.
    enum Compatibility: Equatable {
        /// The same version, or a newer one on the same `X.Y` and pre-release line
        /// (`1.7.1-multiarch.8` for `1.7.1-multiarch.5`).
        case compatible
        /// A local build: `0.0.0` (no RELEASE_VERSION), a `git describe` version
        /// (`<tag>-<n>-g<hash>`, `-dirty`) or no version at all (a bare commit hash).
        case devBuild
        case incompatible
    }

    /// Whether `semver` (as `extractSemver` returns it) is a local build: `0.0.0` or a
    /// `git describe` version.
    static func isDevBuild(_ semver: String) -> Bool {
        semver == "0.0.0" || semver.contains(#/-(\d+-g[0-9a-f]+|dirty)$/#)
    }

    static func compatibility(of detectedText: String, required requiredText: String) -> Compatibility {
        guard let detectedSemver = extractSemver(from: detectedText), !isDevBuild(detectedSemver),
            let detected = SemanticVersion(detectedSemver)
        else {
            return .devBuild
        }
        guard let required = extractSemver(from: requiredText).flatMap(SemanticVersion.init) else {
            return .incompatible
        }
        let sameLine = detected.core.prefix(2) == required.core.prefix(2) && detected.preRelease.first == required.preRelease.first
        return sameLine && detected >= required ? .compatible : .incompatible
    }

    /// Error types for version checking
    public enum VersionCheckError: Error, LocalizedError, Equatable {
        case incompatibleVersion(detected: String, expected: String)
        case devBuild(detected: String, expected: String)
        case versionDetectionFailed(String)
        case appleContainerUnavailable

        public var errorDescription: String? {
            switch self {
            case .incompatibleVersion(let detected, let expected):
                return
                    "Apple Container version mismatch: detected \(detected) but this socktainer binary requires \(expected). This version incompatibility will cause XPC connection errors. Skip the check using --no-check-compatibility flag."
            case .devBuild(let detected, let expected):
                return
                    "Apple Container \(detected.isEmpty ? "(no version)" : detected) is a local build; this socktainer binary was built against \(expected)."
            case .versionDetectionFailed(let reason):
                return "Failed to detect Apple Container version: \(reason)"
            case .appleContainerUnavailable:
                return
                    "Unable to connect to the Apple Container service. Check its status with `container system status` and start it with `container system start` if necessary."
            }
        }

    }

    /// Checks if the installed Apple Container version is compatible.
    /// Returns the version the Apple Container service reported.
    @discardableResult
    public static func checkCompatibility() async throws -> String {
        try await checkCompatibility(fetchAPIServerVersion: pingAPIServerVersion)
    }

    private static func pingAPIServerVersion() async throws -> String {
        try await ClientHealthCheck.ping(timeout: .seconds(2)).apiServerVersion
    }

    @discardableResult
    static func checkCompatibility(
        requiredVersion requiredVersionFull: String = getAppleContainerVersion(),
        fetchAPIServerVersion: @Sendable () async throws -> String
    ) async throws -> String {
        do {
            // Attempt to get version from Apple Container daemon
            let serverVersionFull = try await fetchAPIServerVersion()
            let serverVersion = extractSemver(from: serverVersionFull) ?? serverVersionFull
            let requiredVersion = extractSemver(from: requiredVersionFull) ?? requiredVersionFull
            switch compatibility(of: serverVersionFull, required: requiredVersionFull) {
            case .compatible:
                break
            case .devBuild:
                throw VersionCheckError.devBuild(detected: serverVersionFull, expected: requiredVersion)
            case .incompatible:
                throw VersionCheckError.incompatibleVersion(detected: serverVersion, expected: requiredVersion)
            }

            return serverVersion
        } catch let error as VersionCheckError {
            throw error
        } catch let error as ContainerizationError where isAppleContainerUnavailable(error) {
            throw VersionCheckError.appleContainerUnavailable
        } catch {
            // Other errors are version detection failures
            throw VersionCheckError.versionDetectionFailed(error.localizedDescription)
        }
    }

    private static func isAppleContainerUnavailable(_ error: ContainerizationError) -> Bool {
        if error.isCode(.interrupted) || error.isCode(.timeout) {
            return true
        }

        // XPCClient reports response timeouts as internalError in Apple Container 1.1.0.
        return error.isCode(.internalError) && error.message.hasPrefix("XPC timeout for request")
    }

    /// What to do once a `VersionCheckError` has been classified.
    enum CompatibilityAction: Equatable {
        case proceedWithWarning(String)
        case abort(String)
    }

    static func compatibilityAction(for error: VersionCheckError) -> CompatibilityAction {
        switch error {
        case .incompatibleVersion, .devBuild:
            let note =
                if case .devBuild = error { "Continuing — make sure it includes the changes socktainer needs." } else {
                    "Continuing anyway — most functionality works across nearby versions, but you may hit issues."
                }
            return .proceedWithWarning(
                "⚠️  Apple Container compatibility warning:\n"
                    + "   \(error.localizedDescription)\n"
                    + "   \(note)"
            )
        case .versionDetectionFailed, .appleContainerUnavailable:
            return .abort(
                "❌ Apple Container compatibility check failed:\n"
                    + "   Error: \(error.localizedDescription)"
            )
        }
    }

    /// Performs compatibility check with user-friendly output and exit if it fails
    public static func performCompatibilityCheck() async {
        do {
            let serverVersion = try await checkCompatibility()
            print("✅ Apple Container server \(serverVersion) is compatible with client \(getAppleContainerVersion())")
            print("✅ Apple Container compatibility check passed")
        } catch let error as VersionCheckError {
            switch compatibilityAction(for: error) {
            case .proceedWithWarning(let message):
                print(message)
            case .abort(let message):
                print(message)
                exit(1)
            }
        } catch {
            print("⚠️  Warning: Could not verify Apple Container compatibility: \(error)")
        }
    }

    /// Exit statuses for `--check-compatibility-only`.
    enum CheckOnlyExitCode {
        static let compatible: Int32 = 0
        static let incompatible: Int32 = 1
        static let unavailable: Int32 = 69  // EX_UNAVAILABLE
    }

    /// The report and exit status of a standalone `--check-compatibility-only` run.
    struct CheckOnlyOutcome: Equatable {
        let message: String
        let exitCode: Int32
    }

    static func checkOnlyOutcome(
        fetchAPIServerVersion: @Sendable () async throws -> String
    ) async -> CheckOnlyOutcome {
        let requiredVersion = getAppleContainerVersion()
        do {
            // An empty version is unreadable (exit 69), not a mismatch (exit 1).
            let serverVersion = try await checkCompatibility(fetchAPIServerVersion: {
                let version = try await fetchAPIServerVersion()
                guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw VersionCheckError.versionDetectionFailed("the service reported an empty version")
                }
                return version
            })
            return CheckOnlyOutcome(
                message:
                    "✅ Apple Container is compatible: socktainer requires \(requiredVersion), service reports \(serverVersion)",
                exitCode: CheckOnlyExitCode.compatible
            )
        } catch VersionCheckError.incompatibleVersion(let detected, let expected) {
            return CheckOnlyOutcome(
                message:
                    "❌ Apple Container is not compatible: socktainer requires \(expected), service reports \(detected)",
                exitCode: CheckOnlyExitCode.incompatible
            )
        } catch {
            return CheckOnlyOutcome(
                message:
                    "❌ Could not check Apple Container compatibility (socktainer requires \(requiredVersion)): \(error.localizedDescription)",
                exitCode: CheckOnlyExitCode.unavailable
            )
        }
    }

    /// Runs the check without starting anything and returns the process exit status.
    /// Compatible results go to stdout, failures to stderr.
    public static func runCompatibilityCheckOnly() async -> Int32 {
        let outcome = await checkOnlyOutcome(fetchAPIServerVersion: pingAPIServerVersion)
        if outcome.exitCode == CheckOnlyExitCode.compatible {
            print(outcome.message)
        } else {
            FileHandle.standardError.write(Data((outcome.message + "\n").utf8))
        }
        return outcome.exitCode
    }

}
