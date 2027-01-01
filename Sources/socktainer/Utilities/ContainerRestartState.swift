import Foundation

/// Tracks per-container state needed to honor `HostConfig.RestartPolicy`: whether the last
/// exit followed an explicit stop/kill (which suppresses auto-restart) and how many restart
/// attempts have been made since the container was last started by the user.
actor ContainerRestartState {
    static let shared = ContainerRestartState()

    private var explicitlyStopped: Set<String> = []
    private var attempts: [String: Int] = [:]
    private var pendingRestart: Set<String> = []
    /// Stops answered 304 while a restart was pending, for the restart to honour once started.
    private var stoppedWhilePending: Set<String> = []
    private var backoffMillis: [String: UInt64] = [:]
    /// From one counter, so a renamed container's generation never matches a stale task's
    /// on its new name.
    private var generation: [String: Int] = [:]
    private var lastGeneration = 0

    private func nextGeneration() -> Int {
        lastGeneration += 1
        return lastGeneration
    }
    /// Exit observers armed per container (`beginWatchingExit`), by Docker id.
    private var exitWatchers: [String: Int] = [:]
    /// The run a restart is stopping: its generation, the one in its place meanwhile, and whether
    /// its observer waits.
    private var suspended: [String: (observed: Int, by: Int, awaited: Bool)] = [:]

    func markExplicitlyStopped(id: String) {
        explicitlyStopped.insert(id)
    }

    func consumeExplicitlyStopped(id: String) -> Bool {
        explicitlyStopped.remove(id) != nil
    }

    func nextAttempt(id: String) -> Int {
        let next = (attempts[id] ?? 0) + 1
        attempts[id] = next
        return next
    }

    func count(id: String) -> Int {
        attempts[id] ?? 0
    }

    /// Restores the in-memory restart attempt counter from persisted lifecycle state.
    func restoreAttempts(id: String, count: Int) {
        attempts[id] = count
    }

    func markPendingRestart(id: String) {
        pendingRestart.insert(id)
    }

    func clearPendingRestart(id: String) {
        pendingRestart.remove(id)
        stoppedWhilePending.remove(id)
    }

    /// Marks `id` explicitly stopped if a restart is pending, in one step.
    func markExplicitlyStoppedIfPending(id: String) -> Bool {
        guard pendingRestart.contains(id) else { return false }
        explicitlyStopped.insert(id)
        stoppedWhilePending.insert(id)
        return true
    }

    /// Ends a pending restart that went ahead; true if a stop came while it was pending.
    func finishPendingRestart(id: String) -> Bool {
        pendingRestart.remove(id)
        return stoppedWhilePending.remove(id) != nil
    }

    func isPendingRestart(id: String) -> Bool {
        pendingRestart.contains(id)
    }

    func nextBackoffDelayNanoseconds(id: String, ranAtLeast10Seconds: Bool) -> UInt64 {
        let next = RestartPolicyManager.nextBackoffMillis(current: backoffMillis[id] ?? 0, ranAtLeast10Seconds: ranAtLeast10Seconds)
        backoffMillis[id] = next
        return next * 1_000_000
    }

    /// Whether `generation` still matches this container's current lifecycle. A backoff-sleeping
    /// `observeExit` task checks this before acting, so a `reset(id:)` that ran while it slept
    /// (a newer `/start` or a delete) makes it a no-op instead of a duplicate observer.
    func isCurrent(id: String, generation: Int) -> Bool {
        self.generation[id, default: 0] == generation
    }

    func currentGeneration(id: String) -> Int {
        generation[id] ?? 0
    }

    /// Prepares a launch, under the container's gate, and returns its restart attempt count, or nil
    /// when the start is superseded. All but a restart-policy restart begin a new lifecycle.
    func beginLaunch(id: String, reason: ContainerStartReason) -> Int? {
        if let after = reason.after, !isCurrent(id: id, generation: after) || explicitlyStopped.contains(id) { return nil }
        switch reason {
        case .user:
            reset(id: id)
        case .restartPolicy(_, let counted):
            return counted ? count(id: id) : nextAttempt(id: id)
        case .recovery(_, let attempts):
            reset(id: id)
            restoreAttempts(id: id, count: attempts)
        }
        return count(id: id)
    }

    /// Begins a run in the current lifecycle, observed at the generation returned, which only the
    /// start that launched or adopted it gets.
    func newRun(id: String) -> Int {
        let next = nextGeneration()
        generation[id] = next
        return next
    }

    /// Suspends the current run while a restart stops it: its observer waits (`observes`) until
    /// `resumeRun`, if the stop fails, or the next lifecycle.
    func suspendRun(id: String) {
        let observed = currentGeneration(id: id)
        suspended[id] = (observed, newRun(id: id), false)
    }

    /// Makes the suspended run current again, unless another began since.
    func resumeRun(id: String) {
        guard let run = suspended.removeValue(forKey: id), isCurrent(id: id, generation: run.by) else { return }
        generation[id] = run.observed
    }

    /// Whether an observer waits in `observes` for the suspended run.
    func isSuspendedRunAwaited(id: String) -> Bool {
        suspended[id]?.awaited == true
    }

    /// `isCurrent`, for the observer of an exit: waits while a restart is stopping the run.
    func observes(id: String, generation: Int) async -> Bool {
        while let run = suspended[id], run.observed == generation, isCurrent(id: id, generation: run.by) {
            suspended[id]?.awaited = true
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isCurrent(id: id, generation: generation)
    }

    /// Starts a fresh restart-policy lifecycle for a container: clears its explicit-stop flag,
    /// attempt count, pending-restart flag, and backoff state, and bumps its generation token.
    /// Called for every user-driven launch and on delete.
    func reset(id: String) {
        explicitlyStopped.remove(id)
        attempts.removeValue(forKey: id)
        pendingRestart.remove(id)
        stoppedWhilePending.remove(id)
        backoffMillis.removeValue(forKey: id)
        generation[id] = nextGeneration()
    }

    /// An exit observer was armed for the container: until it ends, its exit isn't handled.
    func beginWatchingExit(hexId: String) {
        exitWatchers[hexId, default: 0] += 1
    }

    func endWatchingExit(hexId: String) {
        let left = (exitWatchers[hexId] ?? 0) - 1
        exitWatchers[hexId] = left > 0 ? left : nil
    }

    enum ExitHandling: Equatable { case handled, handling, restartPending }

    /// Whether a stopped container's exit is handled: its observers ended, and no restart is pending.
    func exitHandling(id: String, hexId: String) -> ExitHandling {
        if pendingRestart.contains(id) { return .restartPending }
        return exitWatchers[hexId] == nil ? .handled : .handling
    }
}

extension ContainerRestartState: NativeIdKeyed {
    /// The old name's generation moves on, as on a delete, so nothing left on it acts on a new
    /// container that takes it.
    func renameNativeId(from oldId: String, to newId: String, running: Bool) {
        if explicitlyStopped.remove(oldId) != nil { explicitlyStopped.insert(newId) }
        if pendingRestart.remove(oldId) != nil { pendingRestart.insert(newId) }
        if stoppedWhilePending.remove(oldId) != nil { stoppedWhilePending.insert(newId) }
        attempts[newId] = attempts.removeValue(forKey: oldId)
        backoffMillis[newId] = backoffMillis.removeValue(forKey: oldId)
        // 0 as `currentGeneration` gave it out, e.g. to recovery.
        generation[newId] = generation[oldId] ?? 0
        generation[oldId] = nextGeneration()
    }
}
