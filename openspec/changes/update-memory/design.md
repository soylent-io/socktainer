## Context

moby v28.5.2 (`daemon/update.go`, `daemon/update_linux.go`, `daemon/daemon_unix.go`
`verifyPlatformContainerResources`, `container/container_unix.go` `UpdateContainer`) stores the
new resources in `HostConfig`, applies them to a running task and leaves a stopped container's
to its next start. docker CLI 28.5.2 `update` sends `Memory`, `MemorySwap` 0 unless
`--memory-swap` is given, and an empty `RestartPolicy` unless `--restart` is.

container's `setMemory` works only on a running container, and only up to the memory the
container started with; container rejects less than 200 MiB. The VM's size cannot change after
create.

## Decisions

- **M1 — Running container: `Memory` goes to `setMemory`.** The limit lasts until the container
  stops; the next start uses the create-time size. `Memory` equal to the start size lifts the
  limit.
- **M2 — Not running: 409, nothing applied.** A created, stopped or paused container answers
  409 `Cannot update container <id>: ...`, and a `RestartPolicy` in the same request is not
  stored. moby accepts the update and applies it at the next start; socktainer cannot, since
  the next start boots the create-time VM. A warning with 200 would let `docker update` print
  the container name as success and scripts assume a limit that never applies. A paused VM
  cannot run the balloon, so a paused container has to be unpaused first. One exception:
  `Memory` equal to the start size on a stopped or created container is what its next start
  boots with, so it is a no-op and a `RestartPolicy` next to it is stored, as clients that send
  the whole resources block expect.
- **M3 — Checks in moby's order.** `Memory` below 6 MiB: 400 `Minimum memory limit allowed is
  6MB`. `MemorySwap` above 0 and below `Memory`: 400 `Minimum memoryswap limit should be larger
  than memory limit, see usage`. Then `Memory` above the start size: 400 naming both sizes, as
  the VM cannot grow. Then below container's 200 MiB floor: 400 with container's message. Then
  the state (M2). A `setMemory` failure after the checks is 404 or 409 if the container was
  removed, paused or stopped meanwhile, otherwise 500, as moby's `errCannotUpdate` around
  `UpdateResources`.
- **M3a — Shared VM: 409.** container refuses `setMemory` while running containers share the
  container's VM (`--network container:`): shrinking it would squeeze them. moby has no such
  case; the closest is its conflicting-update errors, so socktainer answers 409 `Cannot update
  container <id>: <container's message>`, and stores no `RestartPolicy`.
- **M4 — `MemorySwap`.** With `Memory`: 0, negative (-1, unlimited) or equal to `Memory` (no
  swap) is accepted silently; a larger value with a warning that swap limits are not supported:
  `setMemory` sets `memory.max` only, as moby on a kernel without swap accounting. moby's
  "Memory limit should be smaller than already set memoryswap limit" conflict does not apply: no
  swap limit is ever set. Without `Memory`, `MemorySwap` stays fixed at create, as today.
- **M5 — Reporting.** Stats `memory_stats.limit` already reads the container cgroup's
  `memory.max`, which `setMemory` writes. Inspect `HostConfig.Memory` has no such source: the
  snapshot carries the create-time size. socktainer keeps the limit in memory, keyed by the
  instance hex id and tagged with the run's start date; inspect reports it while that run is
  active. It is recorded only if the container, read again after `setMemory`, is still in the
  run checked before; otherwise, or when `setMemory` fails for any reason but a shared VM, the
  limit in force is unknown and any record is dropped. Updates of one container run one at a
  time, so the recorded value is the one in force. It is dropped on remove (delete, prune,
  `--rm`) or when a later run is seen; a stale snapshot never drops it. A socktainer restart
  forgets it, while the limit stays in force until the container stops.
- **M6 — Other fields unchanged.** CPU, reservation, PIDs and blkio stay fixed at create: a 400
  alone, a warning next to `RestartPolicy` or `Memory`. `Memory` is applied before
  `RestartPolicy`, so a failed `setMemory` stores neither. A successful update emits `update`.
