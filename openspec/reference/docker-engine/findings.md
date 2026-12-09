# Findings — the state before the blocks

Read on 2026-12-09: socktainer `main` `2305892` (release v1.6.1), soylent-io/container
`21ae158a` (1.7.1-multiarch.1), soylent-io/containerization (0.59.0-multiarch.1), on the Intel
development Mac. Marks as in `README.md`.

## socktainer

- **F-project** — Apache-2.0, Swift on Vapor, ~28k lines in 201 files under `Sources/`, ~157
  test files under `Tests/socktainerTests/`; v1.6.1 released 2026-11-09, last push 2026-12-06;
  674 stars, 67 forks, 31 open issues, 18 open PRs; main contributors benoitf, sylvaincombes,
  vkhitrin (Podman Desktop) [v: `gh repo view`, `LICENSE`, `wc`]. Used by the Podman Desktop
  Apple Container extension.
- **F-arch-model** — It is a client of container's apiserver, not of Containerization
  directly: 51 files import `ContainerAPIClient`, 45 `ContainerResource`; containers are
  created through `ContainerClient` and show up in `container list` [v: `grep import`]. No use
  of `LinuxPod` or `LinuxContainer(` [v: grep].
- **F-deps** — `Package.swift` pins `apple/container` `exact: "1.7.1"` and
  `apple/containerization` `exact: "0.54.0"`, macOS 15 [v: `Package.swift:25-36`]. That is the
  pair upstream container 1.7.1 uses (`scVersion = "0.54.0"`) [v: `git show 1.7.1:Package.swift`].
- **F-version-check** — On start it compares the apiserver's version with the container
  version it was built against, using the first `X.Y.Z` in the string; a mismatch is an error
  [v: `Sources/socktainer/Utilities/AppleContainerUtility.swift:19-80`]. The fork reports
  `1.7.1-multiarch.1`, which yields `1.7.1` [i].
- **F-coverage** — Upstream's parity table (#14): 52 of 69 applicable Docker Engine API v1.51
  endpoints supported (~75%), 17 partial or pending, 28 not applicable (Swarm, pause,
  session); measured against container 1.5.0 on 2026-10-08. Events (#90): 36 of 43 applicable
  emitted (~84%) [v: `gh issue view 14`, `90`].
- **F-gaps** — Not implemented or stubbed: `/containers/{id}/top`, `/changes`, `/commit`,
  `/unpause`, plugins; `network connect`/`disconnect` are no-ops returning 200; `rename` only
  for never-started containers; `update` only restart policy; static IPs not honoured;
  `pause` unsupported [v: #14, README "Security & Limitations"].
- **F-implemented** — Beyond plain lifecycle it has: attach (HTTP and WebSocket), exec with
  hijack, logs, stats, archive (`docker cp`), export, build and build prune (BuildKit via
  container's builder), image pull/push/load/save/import/history/search, volumes with a sync
  mode (`nosync` default), user networks, a DNS server with Compose service aliases, health
  checks, restart policies with moby's backoff, `/var/run/docker.sock` bind mounts relayed to
  itself, `ExtraHosts`, `Sysctls`, `ReadonlyRootfs`, `Init`, `ShmSize`, `--cpus` floored to
  whole vCPUs [v: `Sources/socktainer/Routes/`, README].
- **F-host-mode** — `network_mode` `host` and `none` are remapped to `default` with a
  warning; `bridge` maps to `default` [v: `ContainerCreateRoute.swift:421-445`].
- **F-shared-ns-ignored** — `PidMode`, `IpcMode`, `UsernsMode`, `CgroupnsMode` are decoded
  (`Models/RESTConfig.swift:76-118`) but not used in container creation [v: grep in
  `ContainerCreateRoute.swift`]; `network_mode: container:X` falls to the `default:` branch and
  is passed to container as a network name [i: `ContainerCreateRoute.swift:440-445`].
- **F-privileged** — `--privileged` maps to `--cap-add=ALL`; devices, seccomp and AppArmor are
  unchanged [v: README].
- **F-arm64-hardcoded** — `VersionRoute.swift:23` returns `Arch: "arm64"`;
  `BuildRoute.swift:67` defaults the platform to `linux/arm64`; `ClientBuilderService.swift:184`
  starts the builder as `linux/arm64/v8` [v: grep]. AGENTS.md: "Target platform: macOS on Apple
  Silicon (arm64) only".
- **F-rosetta-fallback** — Pull and create fall back from `arm64` to `amd64` "(Rosetta)" when an
  image has no arm64 variant (`ClientImageService.swift:328-345`,
  `ContainerCreateRoute.swift:191-205`, `Utilities/RosettaFallback.swift`) [v: read]. On an
  Intel host the requested platform is amd64 already, so the fallback should not trigger [i].
- **F-tests-ci** — `make test` runs unit tests plus `lint-pipes`; PR CI on `macos-26` runs format
  check, unit tests, release build, installer build and an integration job that installs
  container, starts it, links the socket to `/var/run/docker.sock` and runs ~70 `docker`
  CLI commands (version, info, networks, volumes, DNS, …); no Compose or Testcontainers
  suite in CI [v: `.github/workflows/pr-check.yaml`, `grep -c "docker "`].
- **F-conventions** — Conventional Commits, DCO sign-off, unit test per fix or feature,
  `make fmt`, and never `Pipe()` for container stdio (use `StdioPipes`) [v: AGENTS.md].

## container and Containerization

- **F-fork-pair** — soylent-io/container `1.7.1-multiarch.1` is upstream 1.7.1 plus 30 commits
  and depends on `soylent-io/containerization` `0.59.0-multiarch.1` [v: `git log 1.7.1..HEAD`,
  `Package.swift`]. On the Intel Mac it runs `linux/amd64` containers (alpine `uname -m`
  x86_64, DNS, HTTPS, virtiofs bind mounts, exec) [v: run 2026-12-09].
- **F-runtime-one-container** — container's Linux runtime creates one `LinuxContainer` per
  runtime helper (`Sources/Services/RuntimeLinux/Server/RuntimeService.swift:278`); nothing in
  container uses `LinuxPod` [v: grep].
- **F-linuxpod** — Containerization's `LinuxPod` ("NOTE: Experimental API") runs several
  containers in one VM with shared interfaces, optional shared PID namespace
  (`shareProcessNamespace`, with a pause process), pod volumes, per-container exec, stats,
  stop; used only by Containerization's integration tests [v:
  `containerization/Sources/Containerization/LinuxPod.swift:27-80`, grep].
- **F-container-commit** — The fork has `container commit` (upstream PR #1762) and
  `container export` [v: `Sources/ContainerCommands/Container/ContainerCommit.swift`,
  `git log`].
- **F-vm-pause** — Containerization has VM pause and resume (`VirtualMachineInstance.pause()`
  / `resume()`, VZ in `VZVirtualMachineInstance.swift:241-250`) and a `paused` state in
  `LinuxContainer`, but no public container-level pause, and container exposes none [v: grep].
- **F-static-ip** — Addresses come from container's allocator; socktainer documents that a
  specific address cannot be requested [v: socktainer README]. Where the allocator would take
  a request is [?] (B5).
- **F-network-connect** — Virtualization.framework has no NIC hotplug, so networks are fixed at
  create [v: socktainer README; i: VZ API].
- **F-no-balloon** — No virtio balloon device in container VMs (devices: net, console, two blk,
  virtiofs, vsock, rng); guest kernels have `CONFIG_VIRTIO_BALLOON`, `CONFIG_PAGE_REPORTING`;
  no `balloon` in containerization or container `Sources/` [v: `/sys/bus/virtio/devices`,
  grep, 2026-12-09].
- **F-vm-cost** — Intel Mac: `container run --rm alpine true` takes ~2.2 s with a cached image;
  an idle alpine container holds ~325 MB on the host (1 GiB VM; 95 MB used in the guest); the
  runtime helper 10–25 MB [v: `time`, `ps`, `free`, 2026-12-09].
- **F-builder-amd64** — The fork's builder image `ghcr.io/soylent-io/container-builder-shim/builder:0.13.3-multiarch.1`
  runs as `linux/amd64` on the Intel Mac and `container build` works [v: `container list`,
  image built 2026-12-09].
