import ContainerAPIClient
import ContainerResource
import Foundation
import Logging
import Synchronization
import Vapor

struct HealthCheckManagerKey: StorageKey {
    typealias Value = HealthCheckManager
}

/// A function that runs a healthcheck command inside a container and returns
/// its exit code. Injected so tests can stub the side-effecting exec path.
typealias HealthProbe = @Sendable (_ containerId: String, _ cmd: [String], _ timeoutNs: UInt64) async -> Int32

/// Runs Docker `HEALTHCHECK` probes inside containers and tracks their status.
///
/// Apple Container 1.0.0 has no native runtime healthcheck support, so we
/// implement it here: when a container is started, we periodically exec the
/// configured test command via `ContainerClient.createProcess` and record the
/// outcome. `GET /containers/{id}/json` reads from this manager to populate
/// `.State.Health`, which Docker clients (e.g. Supabase CLI, Compose
/// `depends_on: service_healthy`) gate on.
///
/// The probe config is persisted across `create → start` as a JSON-encoded
/// label (`socktainer.healthcheck`) on the container, so the manager can
/// rebuild the loop on each start without holding pre-start state itself.
actor HealthCheckManager {
    /// The probe loop of a container, whose name a rename changes.
    private final class Loop {
        var containerId: String
        var task: Task<Void, Never>?
        init(containerId: String) { self.containerId = containerId }
    }

    static let healthcheckLabel = "socktainer.healthcheck"

    // Docker's documented defaults when the field is absent from the request.
    // See https://docs.docker.com/reference/dockerfile/#healthcheck.
    static let defaultIntervalNs: UInt64 = 30 * 1_000_000_000
    static let defaultTimeoutNs: UInt64 = 30 * 1_000_000_000
    static let defaultRetries: Int = 3
    static let defaultStartIntervalNs: UInt64 = 5 * 1_000_000_000

    // Lower bounds applied to the user-supplied values. The interval floor is
    // overridable so tests can drive the loop at sub-second cadence; the
    // timeout floor stays fixed because there's no test scenario where we
    // want a sub-second timeout on a real exec.
    static let defaultMinimumIntervalNs: UInt64 = 1_000_000_000
    static let minimumTimeoutNs: UInt64 = 1_000_000_000

    private var statuses: [String: ContainerHealth] = [:]
    /// Counts `/pause` calls per container: a probe that fails while one happened was the
    /// frozen VM's timeout, not the container's health. Probes of a paused container are
    /// skipped (`pausedProbe`) and the status kept, as in moby.
    private var pauses: [String: Int] = [:]
    private var loops: [String: Loop] = [:]
    /// The containers checked, for their `health_status` events.
    private var containers: [String: ContainerInfoCache.Info] = [:]
    private var logs: [String: [HealthLogEntry]] = [:]  // ring buffer, max 5 entries per container
    private let log = Logger(label: "socktainer.healthcheck")
    private let probe: HealthProbe
    private let intervalFloorNs: UInt64
    /// Optional broadcaster for Docker `health_status` events. Nil in tests.
    private let broadcaster: EventBroadcaster?

    private static let maxLogEntries = 5

    private static func formatISO8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    init(probe: @escaping HealthProbe = HealthCheckManager.execProbe, intervalFloorNs: UInt64 = HealthCheckManager.defaultMinimumIntervalNs, broadcaster: EventBroadcaster? = nil) {
        self.probe = probe
        self.intervalFloorNs = intervalFloorNs
        self.broadcaster = broadcaster
    }

    func currentHealth(for id: String) -> ContainerHealth? {
        guard let status = statuses[id] else { return nil }
        return ContainerHealth(Status: status.Status, FailingStreak: status.FailingStreak, Log: logs[id] ?? [])
    }

    /// Start running healthchecks for a container. No-op if already running or if the
    /// test is disabled (`NONE`, empty, or bare `CMD` with no arguments).
    /// `container` gives the `health_status` events its Docker id, image and labels.
    func start(containerId: String, config: HealthcheckConfig, container: ContainerSnapshot? = nil) {
        guard Self.parseTest(config.Test) != nil else { return }
        let info = container.map {
            ContainerInfoCache.Info(
                hexId: DockerContainerID.hexId(for: $0), nativeId: containerId, image: $0.configuration.image.reference,
                labels: LabelNormalization.restore($0.configuration.labels), ip: nil)
        }
        // One left by a container of the same name that is gone.
        if let info, let previous = containers[containerId], previous.hexId != info.hexId { stop(containerId: containerId) }
        guard loops[containerId] == nil else { return }
        statuses[containerId] = ContainerHealth(Status: "starting", FailingStreak: 0, Log: [])
        pauses.removeValue(forKey: containerId)
        containers[containerId] = info
        let loop = Loop(containerId: containerId)
        loops[containerId] = loop
        loop.task = Task { [self] in
            await self.runLoop(loop, config: config)
        }
        log.info("[healthcheck] started for \(containerId)")
    }

    /// Stop the healthcheck loop for a container.
    func stop(containerId: String) {
        loops.removeValue(forKey: containerId)?.task?.cancel()
        statuses.removeValue(forKey: containerId)
        containers.removeValue(forKey: containerId)
        logs.removeValue(forKey: containerId)
        pauses.removeValue(forKey: containerId)
    }

    /// Its last status and log go with a renamed container. The loop of a running one goes on;
    /// that of a stopped one stops, and its next start starts one under the new name.
    func rename(from oldId: String, to newId: String, running: Bool) {
        guard oldId != newId else { return }
        let loop = loops.removeValue(forKey: oldId)
        if running {
            loop?.containerId = newId
            // One left by an earlier container of the name.
            loops.removeValue(forKey: newId)?.task?.cancel()
            loops[newId] = loop
        } else {
            loop?.task?.cancel()
        }
        statuses[newId] = statuses.removeValue(forKey: oldId)
        logs[newId] = logs.removeValue(forKey: oldId)
        containers[newId] = containers.removeValue(forKey: oldId)
        pauses.removeValue(forKey: oldId)
    }

    /// Parses Docker's `Test` field into a runnable command vector.
    /// Returns nil for empty input or `["NONE"]` (the disable sentinel).
    static func parseTest(_ test: [String]?) -> [String]? {
        guard let test, !test.isEmpty else { return nil }
        switch test.first {
        case "NONE":
            return nil
        case "CMD-SHELL":
            return ["/bin/sh", "-c", test.dropFirst().joined(separator: " ")]
        case "CMD":
            let args = Array(test.dropFirst())
            return args.isEmpty ? nil : args
        default:
            return test
        }
    }

    // MARK: - Private

    private func updateStatus(id: String, health: ContainerHealth, logEntry: HealthLogEntry? = nil) {
        guard loops[id] != nil else { return }  // already stopped
        let previous = statuses[id]?.Status
        statuses[id] = health
        if let entry = logEntry {
            var entries = logs[id] ?? []
            entries.append(entry)
            if entries.count > Self.maxLogEntries {
                entries.removeFirst(entries.count - Self.maxLogEntries)
            }
            logs[id] = entries
        }
        // Emit Docker health_status event on every transition (including starting → healthy).
        if previous != health.Status, let broadcaster {
            let info = containers[id]
            let event = DockerEvent.simpleEvent(
                id: info?.hexId ?? id, type: "container",
                status: "health_status: \(health.Status)",
                image: info?.image ?? "", name: id, labels: info?.labels ?? [:]
            )
            Task { await broadcaster.broadcast(event) }
        }
    }

    func recordPause(containerId: String) {
        pauses[containerId, default: 0] += 1
    }

    private func runLoop(_ loop: Loop, config: HealthcheckConfig) async {
        // Intervals on the Docker API are nanoseconds.
        let startPeriodNs = UInt64(max(config.StartPeriod ?? 0, 0))
        let configIntervalNs = config.Interval.map { UInt64(max($0, 0)) } ?? Self.defaultIntervalNs
        let intervalNs = max(configIntervalNs, intervalFloorNs)
        let configTimeoutNs = config.Timeout.map { UInt64(max($0, 0)) } ?? Self.defaultTimeoutNs
        let timeoutNs = max(configTimeoutNs, Self.minimumTimeoutNs)
        // Docker treats retries <= 0 as the default (moby: `if retries <= 0`).
        let maxRetries = config.Retries.flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultRetries

        let configStartIntervalNs = config.StartInterval.map { UInt64(max($0, 0)) } ?? 0
        let startIntervalNs = max(configStartIntervalNs > 0 ? configStartIntervalNs : Self.defaultStartIntervalNs, intervalFloorNs)

        // Like Docker, probe every StartInterval during StartPeriod rather than waiting it out.
        var startDeadline: Date? =
            startPeriodNs > 0 ? Date().addingTimeInterval(Double(startPeriodNs) / 1_000_000_000) : nil

        var failingStreak = 0

        while !Task.isCancelled {
            var containerId = loop.containerId
            guard loops[containerId] === loop else { return }

            let pausesBefore = pauses[containerId, default: 0]
            let start = Date()
            let exitCode = await runCheck(containerId: containerId, config: config, timeoutNs: timeoutNs)
            let end = Date()

            guard !Task.isCancelled else { return }
            // A probe may have looked for the container under its old name.
            let renamed = loop.containerId != containerId
            let pausedMeanwhile = pauses[containerId, default: 0] != pausesBefore
            if exitCode == Self.pausedProbe || ((pausedMeanwhile || renamed) && exitCode != 0) {
                let stillStarting = startDeadline.map { Date() < $0 } ?? false
                try? await Task.sleep(nanoseconds: stillStarting ? startIntervalNs : intervalNs)
                continue
            }

            containerId = loop.containerId
            let entry = HealthLogEntry(
                Start: Self.formatISO8601(start),
                End: Self.formatISO8601(end),
                ExitCode: exitCode,
                Output: ""  // stdout capture from container VMs requires pipe infrastructure
            )

            let inStartPeriod = startDeadline.map { start < $0 } ?? false  // classify by when the probe began

            if exitCode == 0 {
                startDeadline = nil  // the first success ends the start period
                failingStreak = 0
                updateStatus(id: containerId, health: ContainerHealth(Status: "healthy", FailingStreak: 0, Log: []), logEntry: entry)
            } else if inStartPeriod {
                // Failures during the start period don't count toward Retries.
                updateStatus(id: containerId, health: ContainerHealth(Status: "starting", FailingStreak: 0, Log: []), logEntry: entry)
            } else {
                failingStreak += 1
                // Below Retries, keep the current status: a healthy container stays healthy.
                let status = failingStreak >= maxRetries ? "unhealthy" : (statuses[containerId]?.Status ?? "starting")
                updateStatus(id: containerId, health: ContainerHealth(Status: status, FailingStreak: failingStreak, Log: []), logEntry: entry)
                log.debug("[healthcheck] \(containerId) → \(status) (streak=\(failingStreak), exit=\(exitCode))")
            }

            let stillStarting = startDeadline.map { Date() < $0 } ?? false
            try? await Task.sleep(nanoseconds: stillStarting ? startIntervalNs : intervalNs)
        }
    }

    private func runCheck(containerId: String, config: HealthcheckConfig, timeoutNs: UInt64) async -> Int32 {
        // nil means NONE / disabled / empty — do not mark the container healthy
        guard let cmd = Self.parseTest(config.Test) else { return 1 }
        return await probe(containerId, cmd, timeoutNs)
    }

    // MARK: - Default probe (real exec)

    /// Builds the probe's process from the container's init process. Like Docker,
    /// the probe keeps the container's configured user (as `docker exec` without
    /// `-u` does): a root probe leaves root-owned files, such as a marker in sticky
    /// `/tmp`, that the container's own user can then no longer remove.
    static func probeProcessConfiguration(base: ProcessConfiguration, cmd: [String]) -> ProcessConfiguration {
        var processConfig = base
        processConfig.executable = cmd[0]
        processConfig.arguments = Array(cmd.dropFirst())
        processConfig.terminal = false
        return processConfig
    }

    /// How long the health loop waits for `kill` at the probe deadline before moving on.
    static let probeKillTimeout: Duration = .seconds(1)

    /// Waits up to `timeoutNs` for the probe to exit, returning its exit code, or 1
    /// after calling `kill` at the deadline. `wait` and `kill` are XPC calls that ignore
    /// task cancellation, so they can't be raced in a task group, which waits for every
    /// child before returning; they run under the startup housekeeping deadline instead.
    static func waitForProbe(
        timeoutNs: UInt64,
        wait: @escaping @Sendable () async throws -> Int32,
        kill: @escaping @Sendable () async -> Void
    ) async -> Int32 {
        let exitCode = ProbeExitCode()
        let exited = await StartupHousekeeping.runBounded(timeout: .nanoseconds(timeoutNs)) {
            let code = (try? await wait()) ?? 1
            exitCode.value.withLock { $0 = code }
        }
        guard exited else {
            _ = await StartupHousekeeping.runBounded(timeout: probeKillTimeout) { await kill() }
            return 1
        }
        return exitCode.value.withLock { $0 }
    }

    private final class ProbeExitCode: Sendable {
        let value = Mutex<Int32>(1)
    }

    /// Containers with a probe still running. A timed-out probe can outlive its kill (it
    /// may ignore SIGTERM, or the kill may not return within `probeKillTimeout`), so a
    /// later probe for that container fails at once rather than start another process
    /// beside it, until the first one exits.
    final class ProbesInFlight: Sendable {
        private let ids = Mutex<Set<String>>([])
        func begin(_ id: String) -> Bool { ids.withLock { $0.insert(id).inserted } }
        func end(_ id: String) { ids.withLock { _ = $0.remove(id) } }
        func isRunning(_ id: String) -> Bool { ids.withLock { $0.contains(id) } }
    }

    static let probesInFlight = ProbesInFlight()

    typealias StartedProbe = (wait: @Sendable () async throws -> Int32, kill: @Sendable () async -> Void)

    /// Starts a probe with `start` and waits for it, or returns 1 without starting one
    /// while the container's previous probe is still running.
    static func runProbe(
        containerId: String,
        timeoutNs: UInt64,
        inFlight: ProbesInFlight,
        start: () async throws -> StartedProbe
    ) async -> Int32 {
        guard inFlight.begin(containerId) else { return 1 }
        let probe: StartedProbe
        do {
            probe = try await start()
        } catch {
            inFlight.end(containerId)
            return error is ProbeSkipped ? pausedProbe : 1
        }
        return await waitForProbe(
            timeoutNs: timeoutNs,
            wait: {
                defer { inFlight.end(containerId) }
                return try await probe.wait()
            },
            kill: probe.kill
        )
    }

    /// A probe's result for a paused container: no check ran.
    static let pausedProbe = Int32.min

    /// Thrown by a probe's start for a paused container.
    struct ProbeSkipped: Error {}

    /// Runs `cmd` inside the container via `createProcess`, with a timeout race.
    /// Returns the exit code, `pausedProbe`, or 1 on any failure.
    static let execProbe: HealthProbe = { containerId, cmd, timeoutNs in
        let started = ContinuousClock.now
        let code = await execProbeOnce(containerId: containerId, cmd: cmd, timeoutNs: timeoutNs)
        // A probe that timed out because another client paused the VM says nothing about health.
        guard code != 0, ContinuousClock.now - started >= .nanoseconds(timeoutNs),
            (try? await ContainerClient().get(id: containerId))?.status == .paused
        else { return code }
        return pausedProbe
    }

    private static func execProbeOnce(containerId: String, cmd: [String], timeoutNs: UInt64) async -> Int32 {
        await runProbe(containerId: containerId, timeoutNs: timeoutNs, inFlight: probesInFlight) {
            let containerClient = ContainerClient()
            let container = try await containerClient.get(id: containerId)
            // Paused by any client, not only `/pause`: an exec would time out in the frozen VM.
            if container.status == .paused { throw ProbeSkipped() }

            let processConfig = probeProcessConfiguration(base: container.configuration.initProcess, cmd: cmd)
            let processId = "hc-\(UUID().uuidString.lowercased())"
            let process = try await containerClient.createProcess(
                containerId: containerId,
                processId: processId,
                configuration: processConfig,
                stdio: [nil, nil, nil]
            )
            try await process.start()
            return (wait: { try await process.wait() }, kill: { try? await process.kill(SIGTERM) })
        }
    }
}

extension HealthCheckManager: NativeIdKeyed {
    func renameNativeId(from oldId: String, to newId: String, running: Bool) { rename(from: oldId, to: newId, running: running) }
}
