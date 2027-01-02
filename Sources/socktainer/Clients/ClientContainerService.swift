import ContainerAPIClient
import ContainerResource
import Containerization
import ContainerizationError
import Foundation
import Logging

// Stores the exit code for each container's init process once it terminates.
// Both ClientContainerService.start() and the stdin-attach bootstrap path
// call process.wait() concurrently; whichever path runs will record the code
// here so ContainerWaitRoute can return the real exit status.
actor ContainerExitCodeStore {
    static let shared = ContainerExitCodeStore()

    /// An exit code and the generation of the run it ended.
    private struct Exit {
        let generation: Int
        let code: Int32
        let at = Date()
    }

    private var generations: [String: Int] = [:]
    /// The latest run's exit known; an earlier generation's until the current run ends.
    private var exits: [String: Exit] = [:]
    /// The generation of the run last launched or adopted.
    private var runs: [String: Int] = [:]
    /// The generations of the runs whose exit is not recorded yet; an entry, maybe empty, from the
    /// container's create or first launch on. Only their codes are taken: a deleted container that
    /// had the name may still record one.
    private var openRuns: [String: Set<Int>] = [:]
    /// Those awaiting an exit of a generation from `since` on.
    private var waiters: [String: [(since: Int, continuation: CheckedContinuation<Int32, Never>)]] = [:]
    /// Generations come from one counter, so a renamed container's never matches what a
    /// container that had its new name left behind.
    private var lastGeneration = 0

    private func nextGeneration() -> Int {
        lastGeneration += 1
        return lastGeneration
    }

    /// `id`'s exit-code generation token, from the counter once handed out, so it can go with a rename.
    func currentGeneration(id: String) -> Int {
        if let generation = generations[id] { return generation }
        let generation = nextGeneration()
        generations[id] = generation
        return generation
    }

    /// Records the exit of the run of `generation`. Returns whether that run is the current one;
    /// a replaced run's code only reaches those who waited for it, and a failed start (`lastCode`).
    /// `alias` gets the current run's code too.
    @discardableResult
    func set(id: String, code: Int32, generation: Int, alias: String? = nil) -> Bool {
        guard generation == currentGeneration(id: id) else {
            if openRuns[id]?.contains(generation) == true, generation > exits[id]?.generation ?? -1 {
                record(id: id, Exit(generation: generation, code: code))
            }
            return false
        }
        set(id: id, code: code)
        if let alias { set(id: alias, code: code) }
        return true
    }

    func set(id: String, code: Int32) {
        record(id: id, Exit(generation: currentGeneration(id: id), code: code))
    }

    private func record(id: String, _ exit: Exit) {
        exits[id] = exit
        openRuns[id]?.remove(exit.generation)
        resume(id: id, exit)
    }

    private func resume(id: String, _ exit: Exit) {
        // Resume anyone awaiting this container's exit code (e.g. the die-event observer),
        // delivering the authoritative recorded value rather than a timed-poll fallback.
        guard let waiting = waiters.removeValue(forKey: id) else { return }
        let left = waiting.filter { $0.since > exit.generation }
        if !left.isEmpty { waiters[id] = left }
        for waiter in waiting where waiter.since <= exit.generation { waiter.continuation.resume(returning: exit.code) }
    }

    /// The current run's code.
    func get(id: String) -> Int32? {
        get(id: id, since: currentGeneration(id: id))
    }

    /// The code of a run of generation `since` (`waitBaseline`) or later.
    func get(id: String, since: Int) -> Int32? {
        exits[id].flatMap { $0.generation >= since ? $0.code : nil }
    }

    /// Moves a renamed container's codes to its new native id, its generation too, so a
    /// `waitBaseline` still holds. The old name gets a new generation.
    func move(from oldId: String, to newId: String) {
        exits[newId] = exits.removeValue(forKey: oldId)
        runs[newId] = runs.removeValue(forKey: oldId)
        openRuns[newId] = openRuns.removeValue(forKey: oldId)
        let generation = currentGeneration(id: oldId)
        generations[newId] = generation
        generations[oldId] = nextGeneration()
        // Those already waiting under the new name get its next code too.
        let waiting = waiters.removeValue(forKey: newId) ?? []
        waiters[newId] = waiting.map { (min($0.since, generation), $0.continuation) } + (waiters.removeValue(forKey: oldId) ?? [])
        // One that came under the new name while the exit was still under the old one.
        if let exit = exits[newId] { resume(id: newId, exit) }
    }

    func waiterCount(id: String) -> Int {
        waiters[id]?.count ?? 0
    }

    /// The generation from which on an exit answers a wait beginning now: a run a new start
    /// replaces meanwhile still does. `next-exit` skips a code already recorded.
    func waitBaseline(id: String, nextExit: Bool) -> Int {
        currentGeneration(id: id) + (nextExit && get(id: id) != nil ? 1 : 0)
    }

    /// The last run's code, also while a start launches the next one.
    func lastCode(id: String) -> Int32? {
        get(id: id, since: runs[id] ?? 0)
    }

    /// Opens a new generation, which hides the code recorded.
    func remove(id: String) {
        generations[id] = nextGeneration()
    }

    /// Whether anyone awaits an exit of `id`.
    func isAwaited(id: String) -> Bool {
        waiters[id] != nil
    }

    /// Drops everything recorded for `id`: a new container reusing a deleted one's name gets
    /// its native id, and must not report that container's exit code.
    func forget(id: String) {
        exits.removeValue(forKey: id)
        runs.removeValue(forKey: id)
        openRuns[id] = []
        generations[id] = nextGeneration()
    }

    /// Records the code of a stopped container's last run in an earlier daemon, unless it was
    /// started since.
    func restore(id: String, code: Int32) {
        if openRuns[id] == nil, exits[id] == nil { set(id: id, code: code) }
    }

    /// Opens a generation for a run about to launch and returns it. The previous code is hidden
    /// at once: a wait must not take it for the new run's.
    func beginLaunch(id: String, hexId: String) -> Int {
        NativeIdStores.runBegins(id, hexId: hexId)
        remove(id: id)
        // The attach monitor also records under the hex id, so a next-exit wait by it needs a new generation too.
        remove(id: hexId)
        if openRuns[id] == nil { openRuns[id] = [] }
        return currentGeneration(id: id)
    }

    /// The run of the current generation began.
    func started(id: String) {
        runs[id] = currentGeneration(id: id)
        openRuns[id, default: []].insert(currentGeneration(id: id))
    }

    /// Whether the current run was launched or adopted and has not recorded its exit.
    func isLive(id: String) -> Bool {
        runs[id] == currentGeneration(id: id) && get(id: id) == nil
    }

    /// How a container Apple reports running relates to the run last launched or adopted.
    enum RunningRun { case tracked, exiting, untracked }

    /// `startedAt`: when Apple started the running container. Apple reports one running for a
    /// moment after its exit was recorded (`exiting`). One started later, or since a start that
    /// failed, was started outside socktainer.
    func runningRun(id: String, startedAt: Date?) -> RunningRun {
        if isLive(id: id) { return .tracked }
        guard runs[id] == currentGeneration(id: id), let startedAt, let code = get(id: id), code != Self.waitFailureSentinel, let exit = exits[id] else {
            return .untracked
        }
        return startedAt <= exit.at ? .exiting : .untracked
    }

    /// Records a failed start's exit code as moby's `containerStart` does: 127 and 126 always,
    /// a generic failure only over no earlier code or 0, else the earlier code stays. Returns the
    /// recorded code, or nil when `generation`, which the start opened, is no longer current.
    func recordFailedStart(id: String, code: Int32, generation: Int, alias: String? = nil) -> Int32? {
        var recorded = code
        // Not the wait-failure sentinel (-1): it stands for an unknown code, as 128 does.
        if code == ContainerStartRoute.unknownExitCode, let earlier = lastCode(id: id), earlier > 0 {
            recorded = earlier
        }
        return set(id: id, code: recorded, generation: generation, alias: alias) ? recorded : nil
    }

    /// Suspends until the exit code for `id` is recorded, returning the exact recorded value.
    /// If a code is already present it returns immediately. This avoids the grace-poll/`?? 0`
    /// race that `wait(condition:)` is subject to under load — the recorder calls `set(id:)`
    /// with the real code once the init process exits, which resumes the waiter deterministically.
    /// With `hexId`, `id` may be an earlier name of the container.
    func waitForCode(id: String, hexId: String? = nil) async -> Int32 {
        // Read here, not by the caller: a rename either moves the waiter below or shows here.
        let id = NativeIdStores.nativeId(id, hexId: hexId)
        if let code = get(id: id) { return code }
        return await withCheckedContinuation { continuation in
            waiters[id, default: []].append((currentGeneration(id: id), continuation))
        }
    }

    /// Sentinel recorded when the init process's exit code could not be obtained after retries.
    /// Distinguishes "wait failed" from a genuine exit code of 0.
    static let waitFailureSentinel: Int32 = -1

    /// Resolves a process's exit code with bounded retry before it is recorded.
    ///
    /// `ClientProcess.wait()` is an XPC round-trip to the Apple Container daemon; under
    /// concurrent load (many containers exiting at once) that round-trip can throw a transient
    /// connection error. The previous recorder collapsed any such throw into `?? 0`, recording
    /// a fake exit code of 0 that then surfaced in the container `die` event (issue #90:
    /// expected 7, observed 0). Retrying the wait yields the authoritative code; a process that
    /// has already exited answers the re-issued wait immediately. After `maxAttempts` failures we
    /// record `waitFailureSentinel` so observers can tell a failed wait from a real exit-0.
    static func resolveExitCode(
        maxAttempts: Int = 5,
        retryDelayNs: UInt64 = 100_000_000,
        logger: Logger? = nil,
        wait: () async throws -> Int32
    ) async -> Int32 {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await wait()
            } catch {
                logger?.warning("exit-code wait() threw on attempt \(attempt)/\(maxAttempts): \(error)")
                if attempt >= maxAttempts { return waitFailureSentinel }
                if retryDelayNs > 0 { try? await Task.sleep(nanoseconds: retryDelayNs) }
            }
        }
    }
}

extension ContainerExitCodeStore: NativeIdKeyed {
    func renameNativeId(from oldId: String, to newId: String, running: Bool) { move(from: oldId, to: newId) }
}

protocol ClientContainerProtocol: Sendable {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot]
    func getContainer(id: String) async throws -> ContainerSnapshot?
    func enforceContainerRunning(container: ContainerSnapshot) throws

    func prepareForStart(container: ContainerSnapshot) async throws
    func start(id: String, detachKeys: String?) async throws
    /// Starts the container of native id `id` created as `hexId`, telling how that ended. Only
    /// the start that gets `.started` sets the run up.
    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome
    func stop(id: String, signal: String?, timeout: Int?) async throws
    func restart(id: String, signal: String?, timeout: Int?) async throws
    /// Restarts the container of native id `id` created as `hexId`, returning the new run's
    /// generation (`ContainerRestartState`).
    func restartRun(id: String, hexId: String, signal: String?, timeout: Int?) async throws -> Int
    func kill(id: String, signal: String?) async throws
    func pause(id: String) async throws
    func unpause(id: String) async throws
    /// Sets a running container's memory limit, up to the memory it started with, until it stops.
    func setMemory(id: String, bytes: UInt64) async throws
    func delete(id: String) async throws
    /// Returns the container as it was before, with its Docker id, which may not be derived from it any
    /// more; nil if it has that name already.
    func rename(id: String, newName: String) async throws -> (container: ContainerSnapshot, hexId: String)?
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64)
}

enum ClientContainerError: Error {
    case notFound(id: String)
    case notRunning(id: String)
    case paused(id: String)
    case notPaused(id: String)
    case alreadyPaused(id: String)
    /// A launch that failed, its exit code recorded; `stopped`: a restart stopped a running
    /// container first. `codeGeneration`: the exit-code generation it opened, current until a
    /// newer start owns the container.
    case startFailed(underlying: any Error, stopped: Bool, codeGeneration: Int)
    case ambiguousId(reference: String, matches: [String])
    case unsupportedCondition(ContainerWaitCondition)
    case invalidName(String)
    case nameConflict(String)
    case renameRequiresUnstarted(id: String)
    case renameBusy(id: String)
    /// The runtime refuses the change in the container's current setup, e.g. while others share its VM.
    case conflict(id: String, reason: String)
    /// The container whose network namespace this one joins (`container:<reference>`) is gone.
    case networkContainerGone(reference: String)
    /// The container whose network namespace this one joins is not running.
    case networkContainerNotRunning(name: String, state: String)
    /// The container whose network namespace this one joins stopped and ran again during the start.
    case networkContainerRestarting(name: String)

    /// The error a failed launch wraps, or `error` itself, and its exit-code generation.
    static func unwrappingFailedStart(_ error: any Error) -> (error: any Error, codeGeneration: Int?) {
        guard case ClientContainerError.startFailed(let underlying, _, let codeGeneration) = error else { return (error, nil) }
        return (underlying, codeGeneration)
    }
}

extension ClientContainerError {
    var isConflict: Bool {
        if case .conflict = self { return true }
        return false
    }

    /// The container whose network namespace this one joins exists but does not run.
    var isNetworkContainerDown: Bool {
        switch self {
        case .networkContainerNotRunning, .networkContainerRestarting: return true
        default: return false
        }
    }
}

/// Runs a lifecycle operation behind a durable intent, so a failed runtime call
/// never leaves recovery with a pending stop/remove and a successful one is
/// always marked complete. Keeping this in one place lets tests exercise the
/// exact production path without an injectable fake runtime client.
enum LifecycleIntent {
    static func run<T>(
        hexId: String,
        store: RestartPolicyOverrideStore = .shared,
        record: () async -> Void,
        operation: () async throws -> T,
        complete: () async -> Void
    ) async throws -> T {
        await record()
        do {
            let value = try await operation()
            await complete()
            return value
        } catch {
            try? await store.clearPendingAction(id: hexId)
            throw error
        }
    }
}

struct ClientContainerService: ClientContainerProtocol {
    private let containerClient = ReconnectingContainerClient(makeClient: { ContainerClient() })

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        return Self.listing(allContainers, showAll: showAll, filters: filters)
    }

    /// The `list(showAll:filters:)` result for `allContainers`, DNS sidecars already removed.
    static func listing(_ allContainers: [ContainerSnapshot], showAll: Bool, filters: [String: [String]]) -> [ContainerSnapshot] {
        let visible = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
        let running = showAll ? visible : visible.filter { $0.status.isActive }
        return applyFilters(running, filters: filters, allContainers: allContainers)
    }

    static func withoutDNSSidecars(_ snapshots: [ContainerSnapshot]) -> [ContainerSnapshot] {
        snapshots.filter { !isDNSSidecar($0) }
    }

    /// Containers owned by an Apple Container plugin (`container k8s` cluster nodes,
    /// `container machine` VMs) are managed through that plugin, and removing one from
    /// under it breaks what it manages, so they stay out of Docker listings and prunes —
    /// much as `container ls` hides machines. A `label` filter that names the plugin
    /// label brings them back. Lookups by name or ID still find them.
    static func isPluginContainer(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[ResourceLabelKeys.plugin] != nil
    }

    static func withoutPluginContainers(_ snapshots: [ContainerSnapshot], unlessLabelFilters labelFilters: [String]?) -> [ContainerSnapshot] {
        guard !namesPluginLabel(labelFilters ?? []) else { return snapshots }
        return snapshots.filter { !isPluginContainer($0) }
    }

    /// Whether any `key`, `key=value` or `key!=value` label filter has the plugin label as its key.
    static func namesPluginLabel(_ labelFilters: [String]) -> Bool {
        labelFilters.contains { filter in
            let key: Substring
            if let notEqual = filter.range(of: "!=") {
                key = filter[..<notEqual.lowerBound]
            } else {
                key = filter.prefix { $0 != "=" }
            }
            return key == ResourceLabelKeys.plugin
        }
    }

    static func isDNSSidecar(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[NetworkDNSManager.roleLabel] == NetworkDNSManager.dnsRole
    }

    /// Applies parsed Docker container filters to a snapshot list.
    /// `allContainers` is the unfiltered set used by `before`/`since` for
    /// relative ordering; defaults to `containers` when not available.
    static func applyFilters(
        _ containers: [ContainerSnapshot],
        filters: [String: [String]],
        allContainers: [ContainerSnapshot] = []
    ) -> [ContainerSnapshot] {
        let referencePool = allContainers.isEmpty ? containers : allContainers
        var result = containers
        for (key, values) in filters {
            switch key {
            case "status":
                result = result.filter { values.contains($0.mobyState) }
            case "exited":
                result = result.filter { container in
                    // A container that never ran has no exit code, and Docker
                    // does not match it on `exited=0`.
                    // Which code it exited with is known to ContainerExitCodeStore only:
                    // ContainerListRoute compares it, as it does for `health`.
                    container.status == .stopped && !container.hasNeverStarted
                }
            case "label":
                result = result.filter { container in
                    let labels = container.configuration.labels.filter { !CommitImageConfig.CreateRecord.isRecordLabel($0.key) }
                    return values.allSatisfy { labelFilter in
                        guard let eqIdx = labelFilter.firstIndex(of: "=") else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                        let k = String(labelFilter.prefix(upTo: eqIdx))
                        let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                        return LabelNormalization.filterValue(in: labels, forKey: k) == v
                    }
                }
            case "name":
                // Docker matches both the API name (with a leading slash)
                // and the familiar name, allowing anchored patterns for either.
                let matcher = DockerContainerNameMatcher(patterns: values)
                result = result.filter { matcher.matches($0.id) }
            case "id":
                result = result.filter { container in
                    values.contains { value in
                        container.id == value || DockerContainerID.hexId(for: container).hasPrefix(value)
                    }
                }
            case "ancestor":
                result = result.filter { container in values.contains { isImage($0, of: container) } }
            case "before":
                result = result.filter { container in
                    for beforeId in values {
                        if let beforeContainer = referencePool.first(where: {
                            $0.id == beforeId || $0.id.hasPrefix(beforeId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(beforeId)
                        }) {
                            if let beforeTimestamp = AppleContainerTimestampResolver.containerCreationDate(beforeContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp < beforeTimestamp
                            }
                            return container.id < beforeContainer.id
                        }
                    }
                    return false
                }
            case "since":
                result = result.filter { container in
                    for sinceId in values {
                        if let sinceContainer = referencePool.first(where: {
                            $0.id == sinceId || $0.id.hasPrefix(sinceId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(sinceId)
                        }) {
                            if let sinceTimestamp = AppleContainerTimestampResolver.containerCreationDate(sinceContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp > sinceTimestamp
                            }
                            return container.id > sinceContainer.id
                        }
                    }
                    return false
                }
            case "health":
                // Health filtering requires the HealthCheckManager (available in
                // ContainerListRoute). The filter is applied there after this call
                // so we skip it here to avoid a stale heuristic.
                break
            case "volume":
                // A volume name or a mount point, as moby matches it.
                result = result.filter { container in
                    container.configuration.mounts.contains { mount in
                        values.contains { $0 == mount.destination || (mount.isVolume && $0 == mount.volumeName) }
                    }
                }
            case "expose":
                result = result.filter { container in
                    let exposedPorts = container.configuration.publishedPorts.map { "\($0.containerPort)/\($0.proto.rawValue)" }
                    return values.allSatisfy { port in exposedPorts.contains { $0.contains(port) } }
                }
            case "isolation":
                result = result.filter { container in
                    let isolation = container.configuration.platform.os == "linux" ? "process" : "hyperv"
                    return values.contains(isolation)
                }
            case "is-task":
                result = result.filter { container in
                    let isTask = container.configuration.labels["com.docker.swarm.task.id"] != nil
                    return values.contains(isTask ? "true" : "false")
                }
            case "network":
                result = result.filter { container in
                    let networkNames = container.networks.map { $0.network }
                    return values.allSatisfy { networkNames.contains($0) }
                }
            case "publish":
                result = result.filter { container in
                    let publishedPorts = container.configuration.publishedPorts.map { "\($0.hostPort):\($0.containerPort)" }
                    return values.allSatisfy { portMapping in publishedPorts.contains { $0.contains(portMapping) } }
                }
            default:
                continue
            }
        }
        return result
    }

    /// Whether `wanted` names the image `container` was created from: its reference in short or
    /// long form (`alpine` is `docker.io/library/alpine:latest`), or its id, in full or by prefix.
    static func isImage(_ wanted: String, of container: ContainerSnapshot) -> Bool {
        let image = container.configuration.image
        let familiar = { (reference: String) -> String in
            for prefix in ["docker.io/library/", "docker.io/"] where reference.hasPrefix(prefix) {
                return String(reference.dropFirst(prefix.count))
            }
            return reference
        }
        let (wantedName, actualName) = (familiar(wanted), familiar(image.reference))
        if wantedName == actualName || "\(wantedName):latest" == actualName { return true }
        let id = image.digest.hasPrefix("sha256:") ? String(image.digest.dropFirst(7)) : image.digest
        // A bare hex string is only taken for an id prefix from four digits on, so that a short
        // name made of hex letters ("abc") is not mistaken for one.
        let explicit = wanted.hasPrefix("sha256:")
        let wantedId = explicit ? String(wanted.dropFirst(7)) : wanted
        return !wantedId.isEmpty && (explicit || wantedId.count >= 4) && wantedId.allSatisfy(\.isHexDigit) && id.hasPrefix(wantedId)
    }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        // A pre-start injection briefly removes the native container. Keep
        // lookups (including /start's lookup) outside that replacement window.
        try await Self.preStartInjectionAdmission.withSlot {
            try await self.getContainerWithoutPreparationWait(id: id)
        }
    }

    private func getContainerWithoutPreparationWait(id: String) async throws -> ContainerSnapshot? {
        let sanitizedId = ContainerNameUtility.sanitize(id)
        do {
            let snapshot = try await containerClient.withClient { try await $0.get(id: sanitizedId) }
            return Self.isDNSSidecar(snapshot) ? nil : snapshot
        } catch let error as ContainerizationError where error.code == .notFound {
            // The reference may be a Docker-shaped hex ID, or a truncated
            // prefix of one fed back from `docker ps` output; resolve it
            // against the derived IDs of all containers. Use the original
            // unsanitized reference: sanitize() mangles 64-char hex IDs into
            // non-hex strings (containing "-"), which breaks hex prefix matching.
            let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
            let entries = allContainers.map { (nativeId: $0.id, hexId: DockerContainerID.hexId(for: $0)) }
            switch DockerContainerID.resolve(reference: id, entries: entries) {
            case .match(let nativeId):
                return allContainers.first { $0.id == nativeId }
            case .ambiguous(let matches):
                throw ClientContainerError.ambiguousId(reference: id, matches: matches)
            case .none:
                return nil
            }
        }
    }

    func enforceContainerRunning(container: ContainerSnapshot) throws {
        if container.status == .paused { throw ClientContainerError.paused(id: container.id) }
        guard container.status == .running else {
            throw ClientContainerError.notRunning(id: container.id)
        }
    }

    // Apple Container's Virtualization.framework has been observed to fail to service
    // virtio-net queues promptly (guest kernel NETDEV WATCHDOG timeouts cascading into
    // DNS/connect failures, and in the worst case a guest kernel panic) when many VMs boot
    // or tear down at once — e.g. `docker compose up`/`down` firing many concurrent
    // create+start or stop calls. start/stop/restart all hold a VMLifecycleAdmission slot for
    // their full VM-transition duration; excess calls queue rather than piling onto the storm.

    func start(id: String, detachKeys: String?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        _ = try await startRun(id: container.id, hexId: DockerContainerID.hexId(for: container), reason: .user)
    }

    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome {
        // An attach for a `/start` (`docker run`) parked before it; other starts own none.
        let attach = reason == .user ? await PendingAttachStart.shared.parkedToken(containerId: id) : nil
        return try await Self.startSerialized(
            id: id, hexId: hexId, reason: reason, attach: attach, steps: startSteps(id: id, hexId: hexId))
    }

    private func startSteps(id: String, hexId: String) -> ContainerStartSteps {
        ContainerStartSteps(
            lookup: {
                // Not one created under the name since.
                guard let container = try await self.getContainer(id: id), DockerContainerID.hexId(for: container) == hexId else {
                    return nil
                }
                return container
            },
            checkNetworkContainer: { try await self.checkNetworkContainer(of: $0) },
            prepare: { container in
                try await self.checkNetworkContainer(of: container)
                try await self.prepareForStart(container: container, hexId: hexId, awaitingCopyUp: false)
                try DockerEnvFile.restore(for: container.configuration.mounts)
                try GeneratedFileMount.refuseReplaced(container.configuration.mounts)
            },
            bootstrap: { stdio in
                do {
                    return try await self.containerClient.withClient { try await $0.bootstrap(id: id, stdio: stdio) }
                } catch {
                    guard let container = try? await self.getContainer(id: id) else { throw error }
                    throw await Self.bootstrapFailure(of: container, error: error, lookup: { try await self.joinedContainer($0, of: container) }) ?? error
                }
            },
            stopBooted: { run in
                // Not `withClient`, whose retry could stop a later run if an older API server told no `run`.
                // SIGKILL: nothing runs yet, and the runtime refuses a stop signal it does not know.
                try await ContainerClient().stop(id: id, opts: ContainerStopOptions(timeoutInSeconds: 0, signal: "SIGKILL"), run: run)
            })
    }

    /// Fails the attach parked as `token` for a start that launched nothing; none without a token.
    /// Apple never got its fds, so all of them are closed here.
    private static func failParkedAttach(containerId: String, token: UUID?, error: any Error) async {
        guard let token, let attached = await PendingAttachStart.shared.claim(containerId: containerId, parkedAs: token) else { return }
        Logger(label: "socktainer.attach").warning("failing the attach to \(containerId): \(error)")
        attached.closeAll()
        await PendingAttachStart.shared.finish(containerId: containerId, result: .failure(error))
    }

    /// Runs `body`, which starts `container`, in a VM slot. Copy-ups are waited for before
    /// taking the slot, so that a long one holds back only the containers on its volume.
    static func withStartSlot<T: Sendable>(
        _ container: ContainerSnapshot,
        gate: VolumeImageGate = .shared,
        admission: VMLifecycleAdmission = .shared,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        // Before the gate, which knows of a copy-up only once it has begun.
        await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        return try await gate.whileStarting(container) {
            try await admission.withSlot(body)
        }
    }

    /// Rebuild a container so it carries the files copied into it before it was
    /// ever started.
    ///
    /// There is no API to add a mount to a container that already exists, so the
    /// only way to put the files where the guest will see them is to create it
    /// again with the mounts included. The name is kept, and the creation
    /// timestamp travels in a label, so the id the client holds does not change.
    static let preStartInjectionAdmission = VMLifecycleAdmission(limit: 1)

    func prepareForStart(container: ContainerSnapshot) async throws {
        try await prepareForStart(container: container, hexId: nil, awaitingCopyUp: true)
    }

    private func prepareForStart(container: ContainerSnapshot, hexId: String?, awaitingCopyUp: Bool) async throws {
        let staged = try await PreStartInjectionStore.shared.mounts(containerId: container.id)
        guard !staged.isEmpty else { return }
        try await rebuild(container: container, staged: staged, hexId: hexId, awaitingCopyUp: awaitingCopyUp)
    }

    /// A start passes false for `awaitingCopyUp`: it has waited already, and now holds the
    /// `VolumeImageGate` that the copy-up of a new container with the same name may be waiting for.
    /// Its `hexId` keeps it from recreating a container that took the name since.
    func rebuild(container: ContainerSnapshot, staged: [Filesystem], hexId: String? = nil, awaitingCopyUp: Bool = true) async throws {
        if awaitingCopyUp {
            await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        }
        try await Self.withStoppedContainer(id: container.id, hexId: hexId) {
            try await self.getContainerWithoutPreparationWait(id: container.id)
        } _: {
            try await self.applyPreStartInjections(container: $0, staged: staged)
        }
    }

    /// Runs `body`, which recreates the container, one at a time, unless it is not stopped.
    static func withStoppedContainer(
        id: String, hexId: String?, admission: VMLifecycleAdmission = preStartInjectionAdmission,
        lookup: @escaping @Sendable () async throws -> ContainerSnapshot?,
        _ body: @escaping @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws {
        try await admission.withSlot {
            // Docker can issue /start while attach is preparing the same container.
            // Refresh under the gate so a stale snapshot cannot recreate it twice.
            guard let current = try await lookup(), hexId == nil || DockerContainerID.hexId(for: current) == hexId else {
                throw ClientContainerError.notFound(id: id)
            }
            guard current.status == .stopped else { return }
            try await body(current)
        }
    }

    /// The mounts for a container rebuilt to carry `staged`, or nil when every staged file
    /// is already mounted. A staged file never replaces a mount the client asked for, but
    /// it does replace the generated `/.dockerenv` marker. Destinations are compared
    /// normalized, so a client mount at `/.dockerenv/` still counts as `/.dockerenv`.
    static func mountsWithPreStartInjections(_ mounts: [Filesystem], staged: [Filesystem]) -> [Filesystem]? {
        let mounts = DockerEnvFile.yielding(mounts, to: staged)
        let additions = uncovered(staged, by: mounts)
        guard !additions.isEmpty else { return nil }
        return mounts + additions
    }

    /// The staged files an export or commit holds with `mounts`, which may already hold
    /// the staged mounts themselves: those at or under no mount the client asked for.
    /// moby copies a file under a volume into the volume, which a commit leaves out.
    static func exportedPreStartInjections(_ mounts: [Filesystem], staged: [Filesystem]) -> [Filesystem] {
        let covering = clientMountDestinations(mounts, staged: staged)
        return staged.filter { file in
            let destination = DockerEnvFile.normalized(file.destination)
            return !covering.contains { destination == $0 || destination.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        }
    }

    /// The destinations, normalized, of the mounts in `mounts` the client asked for.
    /// tmpfs mounts are left out: moby copies a file under one into the layer.
    static func clientMountDestinations(_ mounts: [Filesystem], staged: [Filesystem]) -> [String] {
        func key(_ mount: Filesystem) -> [String] { [mount.source, DockerEnvFile.normalized(mount.destination)] }
        let own = Set(staged.map(key))
        let clientMounts = DockerEnvFile.yielding(mounts, to: staged).filter { !$0.isTmpfs && !own.contains(key($0)) }
        return clientMounts.map { DockerEnvFile.normalized($0.destination) }
    }

    private static func uncovered(_ staged: [Filesystem], by mounts: [Filesystem]) -> [Filesystem] {
        let existing = Set(mounts.map { DockerEnvFile.normalized($0.destination) })
        return staged.filter { !existing.contains(DockerEnvFile.normalized($0.destination)) }
    }

    /// `container`'s configuration with its creation time in a label: without it, the time is
    /// read from the container's directory, which a rebuild replaces, and its Docker id with it.
    static func pinningCreation(_ container: ContainerSnapshot) -> ContainerConfiguration {
        var configuration = container.configuration
        let label = AppleContainerTimestampResolver.legacyCreationTimestampLabel
        if configuration.labels[label] == nil, let created = AppleContainerTimestampResolver.containerCreationDate(container) {
            configuration.labels[label] = String(created.timeIntervalSince1970)
        }
        return configuration
    }

    /// The mounts to rebuild `container` with, or nil to leave it as it is. One that ran is left
    /// alone: a rebuild would discard its rootfs. Files are staged only before the first start,
    /// so they are an earlier container's, or came while that start was under way.
    static func mountsForRebuild(of container: ContainerSnapshot, staged: [Filesystem]) -> [Filesystem]? {
        guard let mounts = mountsWithPreStartInjections(container.configuration.mounts, staged: staged) else { return nil }
        guard container.hasNeverStarted else {
            Logger(label: "socktainer.prestart").warning(
                "files copied into \(container.id) before its first start are left out: it has run since")
            return nil
        }
        return mounts
    }

    private func applyPreStartInjections(container: ContainerSnapshot, staged: [Filesystem]) async throws {
        // Pinned: the Docker id derives from the creation time, and the containers in its VM name it.
        var configuration = Self.pinningCreation(container)
        guard let mounts = Self.mountsForRebuild(of: container, staged: staged) else { return }
        configuration.mounts = mounts
        let rebuilt = configuration

        try await replace(
            container, with: rebuilt, options: await Self.createOptions(of: container.id), before: "rebuilt with the files copied into it")
    }

    /// Starts a container under its gate. Apple's bootstrap of a booted container and start of a
    /// running one succeed without doing anything, so the state is read before the launch. A
    /// container that runs is left alone, as in moby: not even an explicit stop in progress is
    /// forgotten. The attach parked for this start (`attach`) fails unless the run gets its stdio.
    static func startSerialized(
        id: String, hexId: String, reason: ContainerStartReason, attach: UUID?, steps: ContainerStartSteps
    ) async throws -> ContainerStartOutcome {
        do {
            return try await ContainerLifecycleGate.shared.serialized(id: id) {
                let gate = ContainerLifecycleGate.shared
                // 10s for a run that exited to be reported stopped.
                var tries = 100
                var foundStopped = false
                while true {
                    // Before the lookup: a stop that ended since shows in it.
                    let stopping = await gate.isStopping(id: id)
                    let container = try await steps.lookupForStart(id: id)
                    guard container.status.isActiveOrStopping else {
                        // Before the attempt is counted and a slot taken: the policy tries again until that one runs.
                        if case .restartPolicy = reason { try await steps.checkNetworkContainer(container) }
                        if let outcome = try await launchStopped(id: id, hexId: hexId, reason: reason, steps: steps) { return outcome }
                        foundStopped = true
                        continue
                    }
                    if container.status == .paused { throw ClientContainerError.paused(id: id) }
                    // What runs after it was found stopped was started outside socktainer: the gate is held.
                    let run = foundStopped ? .untracked : await ContainerExitCodeStore.shared.runningRun(id: id, startedAt: container.startedDate)
                    if run == .exiting, tries > 0 {
                        tries -= 1
                        try? await Task.sleep(nanoseconds: steps.retryDelayNs)
                        continue
                    }
                    await failParkedAttach(containerId: id, token: attach, error: StartRaceLostError(containerId: id))
                    // A stop in progress wins, as in moby. Should it fail, a run not observed yet stays so
                    // until the next start.
                    if run == .tracked || stopping { return .alreadyRunning }
                    // Still running: started outside socktainer just before the last exit was recorded, or
                    // about to end, which its new observer sees.
                    guard let attempts = await ContainerRestartState.shared.beginLaunch(id: id, reason: reason) else {
                        return .superseded
                    }
                    let adopted = await adoptRun(id: id, hexId: hexId, attempts: attempts, waitForExit: steps.waitForExit)
                    // A stop that began meanwhile.
                    if await gate.isStopping(id: id) { await ContainerRestartState.shared.markExplicitlyStopped(id: id) }
                    return .started(generation: adopted.generation)
                }
            }
        } catch {
            // A launch claimed it and reported the failure already.
            await failParkedAttach(containerId: id, token: attach, error: error)
            throw error
        }
    }

    /// Launches a container found stopped, once its last run, its copy-up and the stops in progress
    /// are done and it has a VM slot; nil if it was started outside socktainer meanwhile.
    private static func launchStopped(
        id: String, hexId: String, reason: ContainerStartReason, steps: ContainerStartSteps
    ) async throws -> ContainerStartOutcome? {
        await awaitLastExit(id: id)
        await ContainerLifecycleGate.shared.stopsFinished(id: id)
        // For its volumes, which a container keeps for good.
        let found = try await steps.lookupForStart(id: id)
        return try await withStartSlot(found, admission: steps.admission) {
            // It may have been removed, started, or its name reused, during these waits.
            let container = try await steps.lookupForStart(id: id)
            guard !container.status.isActiveOrStopping else { return nil }
            guard let attempts = await ContainerRestartState.shared.beginLaunch(id: id, reason: reason) else {
                return .superseded
            }
            // A stop that began while this waited for the slot, and may wait for one itself.
            if await ContainerLifecycleGate.shared.isStopping(id: id) { await ContainerRestartState.shared.markExplicitlyStopped(id: id) }
            return .started(generation: try await launch(container, hexId: hexId, attempts: attempts, steps: steps))
        }
    }

    /// Stops a running container and launches it again under its gate, returning the new run's
    /// generation (`ContainerRestartState`).
    static func restartSerialized(
        id: String, hexId: String, steps: ContainerStartSteps, stop: @escaping @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws -> Int {
        try await ContainerLifecycleGate.shared.serialized(id: id) {
            // Before taking a slot: a stop in progress may be waiting for one.
            await ContainerLifecycleGate.shared.stopsFinished(id: id)
            let found = try await steps.lookupForStart(id: id)
            // Hold a single slot across stop+start: acquiring separately would let other queued
            // work run in between, leaving the container stopped longer than necessary.
            return try await withStartSlot(found, admission: steps.admission) {
                // It may have been removed, or its name reused, during these waits.
                let container = try await steps.lookupForStart(id: id)
                let wasRunning = container.status.isActiveOrStopping
                if wasRunning {
                    // The stopped run's observer must not act on its exit, but goes on if the stop fails.
                    await ContainerRestartState.shared.suspendRun(id: id)
                    do {
                        try await stop(container)
                    } catch {
                        await ContainerRestartState.shared.resumeRun(id: id)
                        throw error
                    }
                }
                await awaitLastExit(id: id)
                // The observer of a run that ended before left its DNS names for the restart it awaits.
                let awaitedRestart = await ContainerRestartState.shared.isPendingRestart(id: id)
                // Also forgets an explicit stop that came meanwhile, as moby does.
                await ContainerRestartState.shared.reset(id: id)
                return try await launch(container, hexId: hexId, attempts: 0, stoppedRun: wasRunning || awaitedRestart, looksUpAgain: true, steps: steps)
            }
        }
    }

    /// Takes over observing a run that no socktainer start launched, or whose exit wait failed.
    /// Call under the container's gate. `attempts`: what the run counts against the retry
    /// budget; nil keeps the recorded count. `exit` ends once the run's exit is recorded.
    private static func adoptRun(
        id: String, hexId: String, attempts: Int?, store: RestartPolicyOverrideStore = .shared,
        waitForExit: @escaping ContainerRestartRecovery.ExitWaiter
    ) async -> (generation: Int, exit: Task<Void, Never>) {
        // Either clears the intent of a start that lost to this run.
        if let attempts {
            try? await store.recordStarted(id: hexId, attempts: attempts)
        } else {
            try? await store.recordObservedRunning(id: hexId)
        }
        let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: id, hexId: hexId)
        await ContainerExitCodeStore.shared.started(id: id)
        let exit = ContainerRestartRecovery.observeExistingProcess(
            nativeId: id, hexId: hexId, codeGeneration: codeGeneration, logger: Logger(label: "socktainer.exitcode"),
            waitForExit: waitForExit)
        return (await ContainerRestartState.shared.newRun(id: id), exit)
    }

    /// Adopts the container's run under its gate, for recovery; nil when `lookup` no longer finds
    /// it running or paused, or a start has launched or adopted the run, which may have exited.
    static func adoptIfRunning(
        id: String, hexId: String, store: RestartPolicyOverrideStore = .shared,
        waitForExit: @escaping ContainerRestartRecovery.ExitWaiter, lookup: @escaping @Sendable () async throws -> ContainerSnapshot?
    ) async throws -> (generation: Int, exit: Task<Void, Never>)? {
        try await ContainerLifecycleGate.shared.serialized(id: id) {
            guard let container = try await lookup(), container.status.isActive,
                await ContainerExitCodeStore.shared.runningRun(id: id, startedAt: container.startedDate) == .untracked
            else { return nil }
            return await adoptRun(id: id, hexId: hexId, attempts: nil, store: store, waitForExit: waitForExit)
        }
    }

    /// Waits for the last run's exit code, which may still be on its way, 2s at most. Call under the
    /// container's gate, before `launch`: the code then reaches those awaiting it before the next
    /// run's can, and stays if the start fails.
    private static func awaitLastExit(id: String) async {
        for _ in 0..<20 {
            guard await ContainerExitCodeStore.shared.isLive(id: id) else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Records the exit code of a launch that failed, under the container's gate: no newer start
    /// can have replaced it.
    static func recordFailedLaunch(id: String, hexId: String, error: any Error, codeGeneration: Int) async {
        let code = ContainerStartRoute.startFailureExitCode(error)
        guard
            let recorded = await ContainerExitCodeStore.shared.recordFailedStart(
                id: id, code: code, generation: codeGeneration, alias: hexId)
        else { return }
        // Survives a daemon restart, as a run's exit code does.
        try? await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: recorded)
    }

    /// Boots and starts a stopped container, returning the run's generation
    /// (`ContainerRestartState`); its caller holds the gate and a VM slot. An attach waiting to
    /// start it (`docker run`, `docker start -a`, attached `docker compose up`) gets the run's
    /// stdio and records its exit; otherwise a background waiter does. `attempts`: what the run
    /// counts against the restart policy's retry budget. `stoppedRun`: a restart stopped it, or
    /// replaces one the restart policy owes it. `looksUpAgain`: the caller has waited since it
    /// looked the container up, so it may have been removed or its name reused.
    private static func launch(
        _ container: ContainerSnapshot, hexId: String, attempts: Int, stoppedRun: Bool = false, looksUpAgain: Bool = false,
        steps: ContainerStartSteps
    ) async throws -> Int {
        let containerId = container.id
        let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: containerId, hexId: hexId)
        // Claimed before anything can fail, so every failure below reaches the waiting attach.
        let attached = await PendingAttachStart.shared.claim(containerId: containerId)

        var booted: (any ClientProcess)?
        var bootedWithoutProcess = false
        do {
            let container = looksUpAgain ? try await steps.lookupForStart(id: containerId) : container
            try await steps.prepare(container)
            try? await RestartPolicyOverrideStore.shared.recordStartIntent(id: hexId)
            let process = try await (attached ?? StdioPipes(stdin: nil, stdout: nil, stderr: nil)).handOff { stdio in
                try await steps.bootstrap(stdio)
            }
            booted = process
            bootedWithoutProcess = true
            await VolumeImageGate.shared.bootedWithoutProcess(hexId: hexId)
            try await steps.beforeStart(containerId)
            await VolumeImageGate.shared.clearBooted(hexId: hexId)
            bootedWithoutProcess = false
            try await process.start()
        } catch {
            // Only what runs now counts, e.g. when Apple's reply was lost, or `container start` won.
            var runs = isBenignStartRace(error)
            if !runs { runs = await steps.runsAfterFailure(id: containerId) }
            if !runs || booted == nil, let attached {
                // `handOff` closed them all if `bootstrap` failed; closing them again does nothing.
                if booted == nil { attached.closeAll() } else { attached.closeAfterHandoff() }
                await PendingAttachStart.shared.finish(containerId: containerId, result: .failure(error))
            }
            guard runs else {
                var error = error
                // container stops the VM itself when the process fails to start.
                if bootedWithoutProcess, await steps.cleanUpBooted(id: containerId, hexId: hexId, run: booted?.run), ContainerStartRoute.isNotFound(error) {
                    error = BootedStartError(underlying: error)
                }
                await recordFailedLaunch(id: containerId, hexId: hexId, error: error, codeGeneration: codeGeneration)
                throw ClientContainerError.startFailed(underlying: error, stopped: stoppedRun, codeGeneration: codeGeneration)
            }
        }
        guard let booted else {
            return await adoptRun(id: containerId, hexId: hexId, attempts: attempts, waitForExit: steps.waitForExit).generation
        }

        await ContainerExitCodeStore.shared.started(id: containerId)
        try? await RestartPolicyOverrideStore.shared.recordStarted(id: hexId, attempts: attempts)
        let generation = await ContainerRestartState.shared.newRun(id: containerId)

        if attached != nil {
            // The attach stream takes it from here, including recording the exit code.
            await PendingAttachStart.shared.finish(
                containerId: containerId, result: .success(.init(process: booted, codeGeneration: codeGeneration)))
            return generation
        }

        // Wait for the init process in the background so we can capture its
        // real exit code without blocking the /start response.
        let exitLogger = Logger(label: "socktainer.exitcode")
        Task.detached {
            let code = await ContainerExitCodeStore.resolveExitCode(logger: exitLogger) {
                try await booted.wait()
            }
            let containerId = await RenameExclusion.shared.holding(hexId, nativeId: containerId)
            defer { RenameExclusion.shared.release(hexId) }
            // A newer run of this container may have started while the wait was in
            // flight; its exit code must not be clobbered by this run's late one.
            guard await ContainerExitCodeStore.shared.set(id: containerId, code: code, generation: codeGeneration) else {
                return
            }
            try? await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: code)
        }
        return generation
    }

    private func checkNetworkContainer(of container: ContainerSnapshot) async throws {
        // Waits out a rebuild of that one, which takes it out for a moment.
        try await Self.checkNetworkContainer(of: container) { reference in
            try await ContainerStartSteps.retrying { try await self.joinedContainer(reference, of: container) }
        }
    }

    /// The container `reference` (`NetworkContainerMode.reference(of:)`) names, by its pod's name
    /// first: that is the one, unless `container` joined another guest.
    private func joinedContainer(_ reference: String, of container: ContainerSnapshot) async throws -> ContainerSnapshot? {
        let hasHexId = container.configuration.labels[NetworkContainerMode.label] != nil
        return try await getContainer(hexId: reference, nativeId: hasHexId ? container.configuration.networkContainer : nil)
    }

    /// What a failed bootstrap of `container` throws; nil if it was booted by another request.
    static func bootstrapFailure(
        of container: ContainerSnapshot, error: any Error, lookup: (String) async throws -> ContainerSnapshot?
    ) async -> (any Error)? {
        if isBenignStartRace(error) { return nil }
        guard let reference = NetworkContainerMode.reference(of: container) else { return error }
        // The joined container stopped meanwhile: container says it must be running.
        // A failed lookup keeps the bootstrap error.
        let joined: ContainerSnapshot?
        do { joined = try await lookup(reference) } catch _ { return error }
        do {
            try await checkNetworkContainer(of: container, bootstrapError: error) { _ in joined }
        } catch let checked {
            return checked
        }
        return error
    }

    /// moby's checks on the container whose network namespace `container` joins
    /// (daemon/container_operations.go getNetworkedContainer). container runs a
    /// container only in a running VM, so a paused one is refused too. A bootstrap that
    /// container refused because that one was not running, while it runs again now, is
    /// moby's restarting conflict.
    static func checkNetworkContainer(
        of container: ContainerSnapshot, bootstrapError: (any Error)? = nil, lookup: (String) async throws -> ContainerSnapshot?
    ) async throws {
        guard let reference = NetworkContainerMode.reference(of: container) else { return }
        // The container named, which may itself be in the VM of another.
        // A failed lookup is that failure, not a missing container.
        guard let joined = try await lookup(reference) else {
            throw ClientContainerError.networkContainerGone(reference: reference)
        }
        guard joined.status == .running else {
            throw ClientContainerError.networkContainerNotRunning(name: joined.id, state: joined.mobyState)
        }
        if let bootstrapError, String(describing: bootstrapError).contains("must be running to share its network") {
            throw ClientContainerError.networkContainerRestarting(name: joined.id)
        }
    }

    /// Deletes `container` and creates `replacement` in its place, or puts it back if that fails,
    /// then throws. The containers in its VM are deleted first and created again in the new one;
    /// they never ran, as it never did. One that ran has a rootfs this would lose, which is a 409.
    private func replace(
        _ container: ContainerSnapshot, with replacement: ContainerConfiguration, options: ContainerCreateOptions,
        before operation: String
    ) async throws {
        let all = try await containerClient.withClient { try await $0.list() }
        let guests = NetworkContainerMode.guestSnapshots(of: container.id, in: all)
        if let started = guests.first(where: { !$0.hasNeverStarted }) {
            throw ClientContainerError.conflict(
                id: container.id, reason: "container \(started.id) ran in its network namespace, so \(container.id) can't be \(operation)")
        }
        let owner = try await Self.owner(of: container, in: all, before: operation) { await Self.createOptions(of: $0).autoRemove }
        let rebuilt = [container.id, replacement.id] + guests.map(\.id) + [owner].compactMap { $0 }
        await RebuildingContainers.shared.insert(rebuilt)
        do {
            try await rebuild(container, guests: guests, with: replacement, options: options, before: operation)
        } catch {
            await RebuildingContainers.shared.remove(rebuilt)
            throw error
        }
        await RebuildingContainers.shared.remove(rebuilt)
    }

    /// The container whose VM `container` is in, if any. Without it `container` could not be created
    /// again: a DELETE of it waits for the rebuild, but the exit of an `--rm` one can't.
    static func owner(
        of container: ContainerSnapshot, in all: [ContainerSnapshot], before operation: String, autoRemove: (String) async -> Bool
    ) async throws -> String? {
        guard let owner = container.configuration.networkContainer else { return nil }
        guard all.contains(where: { $0.id == owner }) else {
            throw ClientContainerError.conflict(id: container.id, reason: "\(container.id) can't be \(operation): container \(owner), whose network it shares, is gone")
        }
        guard await !autoRemove(owner) else {
            throw ClientContainerError.conflict(
                id: container.id, reason: "\(container.id) shares the network of --rm container \(owner), which may exit meanwhile, so it can't be \(operation)")
        }
        return owner
    }

    private func rebuild(
        _ container: ContainerSnapshot, guests: [ContainerSnapshot], with replacement: ContainerConfiguration,
        options: ContainerCreateOptions, before operation: String
    ) async throws {
        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        // Pinned before anything is deleted, as the guests are below.
        let original = Self.pinningCreation(container)

        var detached: [(configuration: ContainerConfiguration, options: ContainerCreateOptions)] = []
        do {
            for guest in guests {
                let options = await Self.createOptions(of: guest.id)
                // Pinned first: the delete takes the directory its creation time is read from.
                let pinned = Self.pinningCreation(guest)
                try await containerClient.withClient { try await $0.delete(id: guest.id, force: true) }
                detached.append((pinned, options))
            }
            try await containerClient.withClient { try await $0.delete(id: container.id, force: true) }
        } catch {
            if let lost = await reattach(detached, to: container.id, kernel: kernel) { throw lost }
            // e.g. a container that joined it meanwhile.
            throw ClientContainerError.conflict(id: container.id, reason: "\(container.id) can't be \(operation): \(error)")
        }

        do {
            try await containerClient.withClient { try await $0.create(configuration: replacement, options: options, kernel: kernel) }
        } catch {
            guard (try? await containerClient.withClient { try await $0.create(configuration: original, options: options, kernel: kernel) }) != nil
            else {
                // The container is gone and could not be put back. Say so plainly:
                // a client told only that start failed would look everywhere else.
                Logger(label: "socktainer.containers").error("\(container.id) is gone with the containers in its VM: \(detached.map(\.configuration.id))")
                throw ClientContainerError.notFound(id: container.id)
            }
            if let lost = await reattach(detached, to: container.id, kernel: kernel) { throw lost }
            throw error
        }
        // Replaced: the rename or start it was for goes on, so a loss is only logged.
        if case .conflict(_, let reason)? = await reattach(detached, to: replacement.id, kernel: kernel) {
            Logger(label: "socktainer.containers").error("\(reason)")
        }
    }

    /// Creates the containers `replace` deleted again, in the VM of `pod`; the error names
    /// those it can't (`lostGuestsError`).
    private func reattach(
        _ guests: [(configuration: ContainerConfiguration, options: ContainerCreateOptions)], to pod: String, kernel: Kernel
    ) async -> ClientContainerError? {
        let lost = await Self.reattach(guests, to: pod) { guest, options in
            try await self.containerClient.withClient { try await $0.create(configuration: guest, options: options, kernel: kernel) }
        }
        return Self.lostGuestsError(lost, pod: pod)
    }

    /// Creates `guests` in the VM of `pod` with `create`; returns those it could not.
    static func reattach(
        _ guests: [(configuration: ContainerConfiguration, options: ContainerCreateOptions)], to pod: String,
        create: (ContainerConfiguration, ContainerCreateOptions) async throws -> Void
    ) async -> [String] {
        var lost: [String] = []
        for (configuration, options) in guests {
            var guest = configuration
            guest.networkContainer = pod
            do {
                try await create(guest, options)
            } catch {
                Logger(label: "socktainer.containers").error("could not create \(guest.id) again in the VM of \(pod): \(error)")
                lost.append(guest.id)
            }
        }
        return lost
    }

    /// The error for guests a replacement lost; nil for none.
    static func lostGuestsError(_ lost: [String], pod: String) -> ClientContainerError? {
        guard !lost.isEmpty else { return nil }
        return .conflict(
            id: pod,
            reason: "containers \(lost.joined(separator: ", ")) in the network namespace of \(pod) are lost: they could not be created again")
    }

    /// `id`'s create options: container's own, else socktainer's record.
    private static func createOptions(of id: String) async -> ContainerCreateOptions {
        if let recorded = recordedByContainer(id) { return recorded }
        return await PreStartInjectionStore.shared.createOptions(containerId: id)
    }

    /// The create options container keeps in `id`'s bundle; socktainer's record of them may be missing.
    static func recordedByContainer(_ id: String, root: URL = AppleContainerTimestampResolver.appSupportURL) -> ContainerCreateOptions? {
        let url = root.appendingPathComponent("containers").appendingPathComponent(id).appendingPathComponent("options.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ContainerCreateOptions.self, from: $0) }
    }

    func stop(id: String, signal: String?, timeout: Int?) async throws {
        guard let (container, heldKey) = try await getContainerHeld(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        defer { RenameExclusion.shared.release(heldKey) }
        try await stopping(container) {
            try await Self.withStopSlot(id: container.id) {
                try await self.stopInternal(container: container, signal: signal, timeout: timeout)
            }
        }
    }

    /// Runs `body`, a stop of `id`, in a VM slot. A restart that held the slot has forgotten the
    /// explicit stop, which now stops the run it launched.
    static func withStopSlot(
        id: String, admission: VMLifecycleAdmission = .shared, _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await admission.withSlot {
            await ContainerRestartState.shared.markExplicitlyStopped(id: id)
            try await body()
        }
    }

    /// Runs `operation`, a stop or kill, with its intent recorded, for a launch to wait for.
    private func stopping(_ container: ContainerSnapshot, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        let hexId = DockerContainerID.hexId(for: container)
        try await ContainerLifecycleGate.shared.stopping(id: container.id) {
            try await LifecycleIntent.run(
                hexId: hexId,
                record: {
                    // Mark before the runtime call: a stop that throws because the VM
                    // already died on its own still suppresses auto-restart for that exit.
                    try? await RestartPolicyOverrideStore.shared.recordStopIntent(id: hexId, hasStarted: container.status.isActiveOrStopping)
                    await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
                },
                operation: operation,
                complete: {
                    try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId)
                }
            )
        }
    }

    private func stopInternal(container: ContainerSnapshot, signal: String?, timeout: Int?) async throws {
        let signal = signal ?? "SIGTERM"
        let options = ContainerStopOptions(timeoutInSeconds: Int32(timeout ?? 5), signal: signal)
        try await containerClient.withClient { try await $0.stop(id: container.id, opts: options) }
    }

    func kill(id: String, signal: String?) async throws {
        guard let (container, heldKey) = try await getContainerHeld(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        defer { RenameExclusion.shared.release(heldKey) }

        guard container.status.isActive else {
            throw ClientContainerError.notRunning(id: container.id)
        }

        let signal = signal ?? "SIGKILL"
        try Self.checkKillable(container, signal: signal)
        try await stopping(container) {
            try await self.containerClient.withClient { try await $0.kill(id: container.id, signal: signal) }
        }
    }

    func pause(id: String) async throws { try await setPaused(true, id: id) }

    func unpause(id: String) async throws { try await setPaused(false, id: id) }

    private func setPaused(_ pause: Bool, id: String) async throws {
        guard let (container, heldKey) = try await getContainerHeld(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        defer { RenameExclusion.shared.release(heldKey) }
        try Self.checkPausable(container, pause: pause)
        // Flush first: a paused guest cannot, and commit, export and cp read its rootfs from the host.
        if pause, await !ClientArchiveService.guardedFlush(container, { try await ClientArchiveService.syncGuest(container: container) }) {
            Logger(label: "socktainer.pause").warning(
                "Guest sync before pause did not finish for \(container.id); commit, export and cp may miss its latest writes until it is unpaused")
        }
        do {
            try await containerClient.withClient { client in
                if pause { try await client.pause(id: container.id) } else { try await client.resume(id: container.id) }
            }
        } catch let failure {
            throw await Self.pauseError(failure, id: container.id, pause: pause) { try await self.getContainer(id: id) }
        }
    }

    /// Maps a pause or resume failure. ContainerClient wraps the runtime's errors in an
    /// internalError, so the container's state is read again: removed, or paused, resumed
    /// or stopped by another client meanwhile.
    static func pauseError(
        _ error: any Error, id: String, pause: Bool, lookup: () async throws -> ContainerSnapshot?
    ) async -> any Error {
        if let reason = refusal(error) {
            return ClientContainerError.conflict(id: id, reason: reason)  // containers share its VM
        }
        let now: ContainerSnapshot?
        do {
            now = try await lookup()
        } catch _ {
            return error  // the state is unknown too
        }
        guard let now else { return ClientContainerError.notFound(id: id) }
        do {
            try checkPausable(now, pause: pause)
            return error  // still pausable: the failure is the runtime's own
        } catch let stateError {
            return stateError
        }
    }

    func setMemory(id: String, bytes: UInt64) async throws {
        do {
            try await containerClient.withClient { try await $0.setMemory(id: id, bytes: bytes) }
        } catch let setMemoryFailure {
            // The runtime's own state errors reach us as internalError, so read the state again.
            let now: ContainerSnapshot?
            do {
                now = try await getContainer(id: id)
            } catch {
                throw setMemoryFailure  // the state is unknown too
            }
            throw Self.setMemoryError(setMemoryFailure, id: id, now: now)
        }
    }

    /// Maps a setMemory failure: refused while containers share the VM (`--network container:`),
    /// or by the container's state now: removed, paused or stopped meanwhile.
    static func setMemoryError(_ error: any Error, id: String, now: ContainerSnapshot?) -> any Error {
        if let reason = refusal(error) {
            return ClientContainerError.conflict(id: id, reason: reason)
        }
        guard let now else { return ClientContainerError.notFound(id: id) }
        switch now.status {
        case .running: return error
        case .paused: return ClientContainerError.paused(id: id)
        default: return ClientContainerError.notRunning(id: id)
        }
    }

    /// Why container refused an operation the container's setup does not allow, e.g. while
    /// containers share its VM. ContainerClient wraps the apiserver's error in an internalError.
    static func refusal(_ error: any Error, code: ContainerizationError.Code = .unsupported) -> String? {
        let wrapped = error as? ContainerizationError
        let chain = [wrapped, wrapped?.cause as? ContainerizationError].compactMap { $0 }
        return chain.first { $0.isCode(code) }?.message
    }

    /// The runtime resumes a paused VM to signal it. moby resumes it for any signal unless
    /// the container has its own stop signal; then only for that one or SIGKILL, and it
    /// queues other signals in the frozen task. That last case is refused instead.
    static func checkKillable(_ container: ContainerSnapshot, signal: String) throws {
        // An unparsable signal is left to the runtime to reject.
        guard container.status == .paused, let number = try? parseSignal(signal),
            let configured = container.configuration.stopSignal ?? CommitImageConfig.CreateRecord.read(container)?.ImageStopSignal,
            let stop = try? parseSignal(configured)
        else { return }
        guard number == SIGKILL || number == stop else { throw ClientContainerError.paused(id: container.id) }
    }

    /// Only a running container can be paused, and only a paused one unpaused. One in another's
    /// network namespace runs in that container's VM, which pausing would freeze too.
    static func checkPausable(_ container: ContainerSnapshot, pause: Bool) throws {
        switch (container.status, pause) {
        case (.running, true) where container.configuration.networkContainer != nil:
            throw ClientContainerError.conflict(
                id: container.id, reason: "it shares the network namespace of another container, which pausing it would pause too")
        case (.running, true), (.paused, false): return
        case (.paused, true): throw ClientContainerError.alreadyPaused(id: container.id)
        case (_, true): throw ClientContainerError.notRunning(id: container.id)
        case (_, false): throw ClientContainerError.notPaused(id: container.id)
        }
    }

    func restart(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        _ = try await restartRun(id: container.id, hexId: DockerContainerID.hexId(for: container), signal: signal, timeout: timeout)
    }

    func restartRun(id: String, hexId: String, signal: String?, timeout: Int?) async throws -> Int {
        try await Self.restartSerialized(id: id, hexId: hexId, steps: startSteps(id: id, hexId: hexId)) {
            try await self.stopInternal(container: $0, signal: signal, timeout: timeout)
        }
    }

    func delete(id: String) async throws {
        guard let (container, heldKey) = try await getContainerHeld(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        defer { RenameExclusion.shared.release(heldKey) }
        let hexId = DockerContainerID.hexId(for: container)
        try await Self.removeInstance(hexId: hexId, nativeId: container.id, isReplaced: { try await self.isReplaced(container, hexId: hexId) }) {
            do {
                try await containerClient.withClient { try await $0.delete(id: container.id) }
            } catch {
                // It runs.
                guard let reason = Self.refusal(error, code: .invalidState) else { throw error }
                throw ClientContainerError.conflict(id: container.id, reason: reason)
            }
        }
        // After the delete, and by the native id: the reference a client holds may
        // be a derived Docker id, and a delete that failed leaves a container that
        // still needs its uploads.
        try await PreStartInjectionStore.shared.clear(containerId: container.id, hexId: hexId)
        await removeExtraHosts(of: container)
    }

    /// Whether another container has the name of `container` now; waits for a rebuild under way.
    private func isReplaced(_ container: ContainerSnapshot, hexId: String) async throws -> Bool {
        do {
            guard let now = try await getContainer(id: container.id), now.id == container.id else { return false }
            return DockerContainerID.hexId(for: now) != hexId
        } catch ClientContainerError.ambiguousId {
            return false  // the name is gone, and reads as a Docker id prefix
        }
    }

    /// After `container` was deleted. A failed list keeps the file: others may mount it.
    private func removeExtraHosts(of container: ContainerSnapshot) async {
        guard container.configuration.labels[ExtraHostsFile.label] != nil,
            let others = try? await containerClient.withClient({ try await $0.list() })
        else { return }
        ExtraHostsFile.remove(labels: container.configuration.labels, unlessMountedBy: others)
    }

    /// Removes a container the way `delete(id:)` and `prune(filters:)` both must: the
    /// remove intent precedes the native delete, so a daemon that dies mid-delete can't
    /// let the next startup restore an instance the user asked to remove, and a
    /// successful delete forgets the container's network-connect aliases and drops its
    /// execs. `hexId` must be computed before the native delete, which removes the
    /// timestamp it's derived from.
    static func removeInstance(
        hexId: String,
        nativeId: String,
        store: RestartPolicyOverrideStore = .shared,
        isReplaced: @Sendable () async throws -> Bool = { false },
        _ nativeDelete: @Sendable () async throws -> Void
    ) async throws {
        try await LifecycleIntent.run(
            hexId: hexId,
            store: store,
            record: {
                try? await store.recordRemoveIntent(id: hexId)
            },
            operation: {
                try await deleteNative(nativeId: nativeId, isReplaced: isReplaced, nativeDelete)
                await ExecManager.shared.removeAll(forContainerHexId: hexId)
            },
            complete: {
                await store.remove(id: hexId)
                await MemoryLimitStore.shared.remove(id: hexId)
            }
        )
    }

    /// Runs the native delete once no copy into the container is under way, then forgets its
    /// network-connect aliases, before any later cleanup that can throw. A failed delete keeps them for
    /// the next start. `isReplaced`: asked after the wait, whether another container has the name by then.
    static func deleteNative(
        nativeId: String, isReplaced: @Sendable () async throws -> Bool = { false }, _ nativeDelete: @Sendable () async throws -> Void
    ) async throws {
        try await ContainerLifecycleGate.files.serialized(id: nativeId) {
            guard try await !isReplaced() else {
                throw ClientContainerError.conflict(id: nativeId, reason: "another container has the name \(nativeId) now")
            }
            try await nativeDelete()
        }
        ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
    }

    /// container renames a stopped, running or paused container with an id seed (all created since
    /// container 1.8.0-multiarch.9), keeping its Docker id. Others (`renamePath`) are rebuilt under
    /// the new name, which only one that never booted survives, as Compose's fresh replacement on
    /// recreate: the rebuild discards the rootfs.
    func rename(id: String, newName: String) async throws -> (container: ContainerSnapshot, hexId: String)? {
        let newId = ContainerNameUtility.sanitize(newName)
        guard ManagedContainer.nameValid(newId) else {
            throw ClientContainerError.invalidName(newName)
        }
        return try await Self.admitRename(id, to: newId, lookup: { try await self.getContainer(id: $0) }, admission: Self.preStartInjectionAdmission) { held in
            guard let container = try await self.getContainerWithoutPreparationWait(id: id) else {
                throw ClientContainerError.notFound(id: id)
            }
            let oldId = container.id
            // Renamed or replaced since: only starts of the one looked up before are held off.
            guard oldId == held.id, DockerContainerID.hexId(for: container) == DockerContainerID.hexId(for: held) else { return false }
            guard try await Self.renameNeeded(container, to: newId, lookup: { try await self.getContainerWithoutPreparationWait(id: $0) }) else {
                return true
            }
            // It may have run since the last pass; its observer needs the slot to finish.
            guard try await Self.readyForRename(container) else { return false }
            let staged = Set(try await PreStartInjectionStore.shared.pending(containerId: oldId).map(\.hostPath))
            let path = try Self.renamePath(
                id: oldId, seeded: container.configuration.labels[DockerContainerID.idSeedLabel] != nil,
                stagedMounts: container.configuration.mounts.contains { staged.contains($0.source) },
                ran: !container.hasNeverStarted)
            let hexId = DockerContainerID.hexId(for: container)
            if path == .native {
                try await Self.renaming(from: oldId, to: newId, hexId: hexId, running: container.status.isActive) {
                    do {
                        try await self.containerClient.withClient { try await $0.rename(id: oldId, newId: newId) }
                    } catch {
                        // The API server crashed meanwhile, and finished the rename as it came back.
                        if let now = try? await self.containerClient.withClient({ try await $0.get(id: newId) }), DockerContainerID.hexId(for: now) == hexId {
                            return
                        }
                        throw Self.renameError(error, oldId: oldId, newId: newId)
                    }
                }
                return true
            }

            // Keep the Docker id: clients hold it across the rename (Compose starts by it),
            // and pin the creation time it derives from.
            var configuration = Self.pinningCreation(container)
            configuration.id = newId
            configuration.labels[DockerContainerID.idSeedLabel] = configuration.labels[DockerContainerID.idSeedLabel] ?? oldId
            configuration.mounts = try await PreStartInjectionStore.shared.mounts(configuration.mounts, movedFrom: oldId, to: newId)
            let renamed = configuration

            // Read before the store moves: socktainer's record of them moves with it.
            let options = await Self.createOptions(of: oldId)
            try await Self.renaming(from: oldId, to: newId, hexId: hexId, running: false) {
                try await self.replace(container, with: renamed, options: options, before: "renamed")
            }
            return true
        }
    }

    enum RenamePath: Equatable { case native, rebuild }

    /// How a container is renamed.
    /// container renames keeping the mounts, so a container that mounts its staged files is
    /// rebuilt with them moved, which only one that never ran survives. One that ran keeps
    /// its name: they can't move, and left behind they'd be shared with the next container
    /// staging under that name.
    static func renamePath(id: String, seeded: Bool, stagedMounts: Bool, ran: Bool) throws -> RenamePath {
        if seeded, !stagedMounts { return .native }
        guard !ran else {
            guard seeded else { throw ClientContainerError.renameRequiresUnstarted(id: id) }
            throw ClientContainerError.conflict(
                id: id, reason: "it ran with files copied in before its first start, which it mounts under its name")
        }
        return .rebuild
    }

    /// Renames `id` to `newId` with `body`, a stopped one once its exit is handled. `body` runs under
    /// `admission`: its exit observer looks the container up under it, so that wait is outside. Each
    /// pass looks it up again, and waits for its volume copy-up, which reads the rootfs a rename may
    /// replace. The same name or a taken one answer at once. `body` checks again under `admission`,
    /// given the container whose starts are held off meanwhile (`exclusion`), and returns false to
    /// have a later pass try again. One held by a start, a stop or its exit is waited for; one with
    /// an attach parked for its start is refused. Returns the renamed container as it was before
    /// and its Docker id; nil if it has that name already.
    @discardableResult
    static func admitRename(
        _ id: String, to newId: String, lookup: (String) async throws -> ContainerSnapshot?,
        admission: VMLifecycleAdmission, timeout: Duration = .seconds(10), pollInterval: Duration = .milliseconds(50),
        state: ((String) async -> ContainerRestartState.ExitHandling)? = nil, exclusion: RenameExclusion = .shared,
        copyUps: PendingCopyUps = .shared, _ body: @Sendable (ContainerSnapshot) async throws -> Bool
    ) async throws -> (container: ContainerSnapshot, hexId: String)? {
        var firstDeadline: ContinuousClock.Instant?
        while true {
            guard let found = try await lookup(id) else { throw ClientContainerError.notFound(id: id) }
            guard try await renameNeeded(found, to: newId, lookup: lookup) else { return nil }
            await copyUps.waitUntilFinished(containerId: found.id)
            // Set after the first lookups, which may queue behind another rename or rebuild, and the copy-up.
            let deadline = firstDeadline ?? ContinuousClock.now + timeout
            firstDeadline = deadline
            if try await readyForRename(found, state: state) {
                let hexId = DockerContainerID.hexId(for: found)
                let renamed = try await exclusion.renaming(hexId) {
                    guard await PendingAttachStart.shared.parkedToken(containerId: found.id) == nil else {
                        throw ClientContainerError.renameBusy(id: found.id)
                    }
                    return try await admission.withSlot { try await body(found) }
                }
                if renamed == true { return (found, hexId) }
            }
            guard ContinuousClock.now < deadline else { throw ClientContainerError.renameBusy(id: found.id) }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Whether `container` needs renaming to `newId`; throws if the name is taken, or it runs and
    /// container can't rename it. One stopping is waited for.
    static func renameNeeded(
        _ container: ContainerSnapshot, to newId: String, lookup: (String) async throws -> ContainerSnapshot?
    ) async throws -> Bool {
        guard newId != container.id else { return false }
        if try await lookup(newId)?.id == newId { throw ClientContainerError.nameConflict(newId) }
        switch container.status {
        case .stopped, .stopping: return true
        case .running, .paused:
            guard container.configuration.labels[DockerContainerID.idSeedLabel] != nil else {
                throw ClientContainerError.renameRequiresUnstarted(id: container.id)
            }
            return true
        default: throw ClientContainerError.renameBusy(id: container.id)
        }
    }

    /// Whether `container` runs, or is stopped and its exit handled: its exit observers, which hold
    /// its native id, ended. One with a restart pending is restarting, not stopped.
    static func readyForRename(
        _ container: ContainerSnapshot, state: ((String) async -> ContainerRestartState.ExitHandling)? = nil
    ) async throws -> Bool {
        if container.status.isActive { return true }
        guard container.status == .stopped else { return false }
        let state = state ?? { await ContainerRestartState.shared.exitHandling(id: $0, hexId: DockerContainerID.hexId(for: container)) }
        switch await state(container.id) {
        case .handled: return true
        case .handling: return false
        case .restartPending: throw ClientContainerError.renameBusy(id: container.id)
        }
    }

    /// Renames with `rename`. Staged files and create options move first, while the container
    /// is untouched: a move that fails then fails the rename with nothing changed, where moving
    /// them last would leave a renamed container without them. They move back if the rename
    /// fails, and the new name takes no create meanwhile. What socktainer keeps by native id
    /// follows a rename that succeeded (`NativeIdStores`). `move`, if given, moves both ways.
    static func renaming(
        from oldId: String, to newId: String, hexId: String? = nil, running: Bool = false,
        move: ((String, String) async throws -> Void)? = nil,
        _ rename: () async throws -> Void
    ) async throws {
        let store = PreStartInjectionStore.shared
        let forward = move ?? { try await store.move(from: $0, to: $1) }
        let back = move ?? { try await store.moveBack(from: $0, to: $1) }
        try await forward(oldId, newId)
        do {
            try await rename()
        } catch {
            try? await back(newId, oldId)
            throw error
        }
        await store.release(name: newId)
        await NativeIdStores.rename(from: oldId, to: newId, hexId: hexId, running: running)
    }

    /// container's rename errors as `ClientContainerError`.
    static func renameError(_ error: any Error, oldId: String, newId: String) -> any Error {
        guard let error = error as? ContainerizationError else { return error }
        switch error.code {
        case .notFound: return ClientContainerError.notFound(id: oldId)
        case .exists: return ClientContainerError.nameConflict(newId)
        case .invalidState, .invalidArgument, .unsupported: return ClientContainerError.conflict(id: oldId, reason: error.message)
        default: return error
        }
    }

    // Poll until the container is no longer running, then return the real exit
    // code recorded by the background waiter started in start() (or by the
    // stdin-attach bootstrap path).
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        // Poll by the native ID; the request reference may have been a hex ID
        // or a truncated prefix of one. Followed by its Docker id: a rename changes it.
        let hexId = DockerContainerID.hexId(for: container)
        var id = container.id
        let store = ContainerExitCodeStore.shared
        let baseline = await store.waitBaseline(id: id, nextExit: condition == .nextExit)

        // `docker run` issues /wait BEFORE /start, so the container is still in
        // `.created` state when we arrive here — we must NOT treat "not running"
        // as "exited". Instead poll until the init process actually finishes and
        // its real exit code is recorded by the background waiter in start().
        // The container persists for the duration of /wait (docker removes it
        // only after /wait returns), so disappearing means a race/out-of-band
        // removal and we fall back to the recorded code (or 0).
        switch condition {
        case .healthy:
            // ContainerWaitRoute intercepts condition=healthy and polls HealthCheckManager
            // directly — this branch in the service should never be reached in production.
            throw ClientContainerError.unsupportedCondition(.healthy)

        case .notRunning, .nextExit, .removed:
            // Wait until the init process exits and its code is recorded. For
            // `--rm` the container can be deleted the instant it exits (racing
            // the recorder), so also stop once it's gone, then grace-poll the
            // store below. `next-exit` skips a code an earlier run left.
            while await store.get(id: id, since: baseline) == nil {
                guard let listed = try await listedId(id, hexId: hexId) else {
                    var graceTries = 0
                    while await store.get(id: id, since: baseline) == nil && graceTries < 30 {
                        try await Task.sleep(nanoseconds: 100_000_000)  // 100ms
                        graceTries += 1
                    }
                    break
                }
                id = listed
                try await Task.sleep(nanoseconds: 100_000_000)  // 100ms
            }

            // `removed` must block until the container is actually gone, not just
            // exited — otherwise the requested condition was never satisfied.
            if condition == .removed {
                while let listed = try await listedId(id, hexId: hexId) {
                    id = listed
                    try await Task.sleep(nanoseconds: 200_000_000)  // 200ms
                }
            }
        }

        let code = await store.get(id: id, since: baseline) ?? 0
        return RESTContainerWait(statusCode: Int64(code))
    }

    /// The native id of the container with Docker id `hexId`, last known as `id`, while it is
    /// listed or only missing while `replace` creates it again; nil once it is gone.
    private func listedId(_ id: String, hexId: String) async throws -> String? {
        let before = await RebuildingContainers.shared.state(of: id)
        if before.rebuilding { return id }
        // By its name first: Docker ids are derived, and a list derives every container's.
        do {
            let named = try await containerClient.withClient { try await $0.get(id: id) }
            if DockerContainerID.hexId(for: named) == hexId { return id }
        } catch let error as ContainerizationError where error.code == .notFound {}
        let listed = try await containerClient.withClient({ try await $0.list() })
        if let current = Self.current(id, hexId: hexId, in: listed) { return current }
        // A rebuild may have begun, deleted it and ended around the list.
        let after = await RebuildingContainers.shared.state(of: id)
        return after.rebuilding || after.generation != before.generation ? id : nil
    }

    /// The native id of the container with Docker id `hexId` in `listed`: `id`, or its new
    /// name after a rename. A new container under the old name is not it.
    static func current(_ id: String, hexId: String, in listed: [ContainerSnapshot]) -> String? {
        listed.first { $0.id == id && DockerContainerID.hexId(for: $0) == hexId }?.id
            ?? listed.first { DockerContainerID.hexId(for: $0) == hexId }?.id
    }

    /// The containers `prune(filters:)` deletes from `allContainers`, DNS sidecars already removed.
    static func pruneCandidates(_ allContainers: [ContainerSnapshot], filters: [String: [String]]) -> [ContainerSnapshot] {
        var containersToDelete: [ContainerSnapshot] = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
            .filter { $0.status == .stopped }

        for (key, values) in filters {
            switch key {
            case "until":
                containersToDelete = containersToDelete.filter { container in
                    guard let creationDate = AppleContainerTimestampResolver.containerCreationDate(container) else {
                        // If label is not present or invalid, don't prune
                        return false
                    }

                    for timestamp in values {
                        let untilDate: Date?
                        let dateFormatter = ISO8601DateFormatter()
                        if let date = dateFormatter.date(from: timestamp) {
                            untilDate = date
                        } else if let unixTimestamp = TimeInterval(timestamp) {
                            untilDate = Date(timeIntervalSince1970: unixTimestamp)
                        } else {
                            untilDate = nil
                        }

                        if let untilDate = untilDate {
                            if creationDate < untilDate {
                                return true  // Prune if created before the 'until' timestamp
                            }
                        }
                    }
                    return false
                }
            case "label":
                containersToDelete = containersToDelete.filter { container in
                    let labels = container.configuration.labels.filter { !CommitImageConfig.CreateRecord.isRecordLabel($0.key) }
                    return values.allSatisfy { labelFilter in
                        if labelFilter.contains("!=") {
                            if let eqIdx = labelFilter.range(of: "!=") {
                                let key = String(labelFilter.prefix(upTo: eqIdx.lowerBound))
                                let suffix = String(labelFilter.suffix(from: eqIdx.upperBound))
                                guard suffix.isEmpty else {
                                    return LabelNormalization.filterValue(in: labels, forKey: key) != suffix
                                }
                                return !LabelNormalization.filterContainsKey(key, in: labels)
                            }
                            return false
                        } else if labelFilter.contains("=") {
                            if let eqIdx = labelFilter.firstIndex(of: "=") {
                                let k = String(labelFilter.prefix(upTo: eqIdx))
                                let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                                return LabelNormalization.filterValue(in: labels, forKey: k) == v
                            }
                            return false
                        } else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                    }
                }
            default:
                continue
            }
        }
        // Containers sharing another's network go before that one.
        return containersToDelete.filter { $0.configuration.networkContainer != nil }
            + containersToDelete.filter { $0.configuration.networkContainer == nil }
    }

    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        let containersToDelete = Self.pruneCandidates(allContainers, filters: filters)

        // NOTE: Apple container doesn't return the size of the container, only the
        //       image descriptor size (manifest) is logged.
        //       Perhaps we should fetch the image size ourselves.
        let spaceReclaimed: Int64 = 0

        var deletedIds: [String] = []

        for container in containersToDelete {
            do {
                // A rebuild needs it, as for a DELETE.
                guard await !RebuildingContainers.shared.contains(container.id) else { continue }
                let hexId = DockerContainerID.hexId(for: container)
                try await Self.removeInstance(hexId: hexId, nativeId: container.id, isReplaced: { try await self.isReplaced(container, hexId: hexId) }) {
                    try await containerClient.withClient { try await $0.delete(id: container.id) }
                }
                // Pruning reclaims a container, so it reclaims what was staged for
                // it too: those files are whatever a client uploaded, secrets
                // included.
                try await PreStartInjectionStore.shared.clear(containerId: container.id, hexId: hexId)
                await removeExtraHosts(of: container)
                deletedIds.append(hexId)
            } catch {
                continue
            }
        }

        return (deletedContainers: deletedIds, spaceReclaimed: spaceReclaimed)
    }
}

/// Containers `replace` deleted and is creating again, and the one whose VM they are in: a wait on
/// one keeps waiting, and none can be removed.
actor RebuildingContainers {
    static let shared = RebuildingContainers()
    private var ids: [String: Int] = [:]
    private var generation = 0
    /// The generation of the last rebuild of each id, for `rebuilt(since:)`; the oldest go.
    private var lastRebuild: [String: Int] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func insert(_ list: [String]) {
        generation += 1
        for id in list {
            ids[id, default: 0] += 1
            lastRebuild[id] = generation
        }
        if lastRebuild.count > 256 {
            lastRebuild = lastRebuild.filter { $0.value > generation - 128 }
        }
    }
    func remove(_ list: [String]) {
        for id in list {
            let count = (ids[id] ?? 1) - 1
            ids[id] = count > 0 ? count : nil
        }
        let waiting = waiters
        waiters = []
        for continuation in waiting { continuation.resume() }
    }
    /// Runs `body` once `id` is not being rebuilt, and again if a rebuild of it began meanwhile.
    /// Its caller may hold a volume's gate: a rebuild listed here takes no gate or slot any more.
    func outsideRebuild<T: Sendable>(of id: String, _ body: @Sendable () async -> T) async -> T {
        while true {
            while contains(id) { await withCheckedContinuation { waiters.append($0) } }
            let start = generation
            let result = await body()
            if !rebuilt(since: start).contains(id) { return result }
        }
    }
    var hasWaiters: Bool { !waiters.isEmpty }
    func contains(_ id: String) -> Bool { ids[id] != nil }
    var currentGeneration: Int { generation }
    /// The ids being rebuilt, or whose rebuild began after `since`.
    func rebuilt(since: Int) -> Set<String> {
        Set(ids.keys).union(lastRebuild.filter { $0.value > since }.keys)
    }
    /// Whether `id` is being rebuilt, and a count that changes with every rebuild begun.
    func state(of id: String) -> (rebuilding: Bool, generation: Int) { (ids[id] != nil, generation) }
}
