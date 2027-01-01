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
  Through socktainer (`scripts/bench/density.sh -n 5`, Intel Mac 16 GiB, container
  1.7.1-multiarch.4): `docker run --rm alpine true` 2.5–2.6 s (16 s for the first run after the
  services restarted); `docker run -d` 2.1–2.6 s each; 294 MB host `footprint` per idle alpine
  container (117 MB used in the guest); web-db Compose stack `up --wait` 13.7 s with pulled
  images, 1.1 GB on the host for its two VMs [v: density.sh, 2026-12-14].
  `-n 20` (container 1.7.1-multiarch.8, buildkit VM running): `docker run --rm alpine true`
  3.0 s; `docker run -d` 2.2–3.8 s for the first 10, 3.2–4.3 s for 11–16, 7.2–9.2 s for 17–20;
  298 MB host `footprint` per idle container (6.5 GB for 20); web-db `up --wait` 14.3 s, 1.1 GB
  [v: density.sh -n 20, 2026-12-20]. Host memory scales linearly; start time doubles past ~16
  VMs on the 16 GiB host.
  With memory reclaim on by default (container 1.8.0-multiarch.15, no buildkit VM):
  `docker run --rm alpine true` 2.3–3.0 s; `docker run -d` 1.9–2.4 s for the first 10, 2.3–3.5 s
  for 11–20, no slowdown past 16 VMs; 227 MB host `footprint` per idle container (4.5 GB for 20,
  ~50 MB used in the guest); web-db `up --wait` 10.0 s and 13.7 s, 0.9 GB. Against the budgets:
  start times met but for one of 20 (3.5 s), memory 27 MB per container over the 200 MB budget (since raised to 250 MB), Compose met
  in one of two runs [v: density.sh -n 5 and -n 20, 2027-01-01].
- **F-builder-amd64** — The fork's builder image `ghcr.io/soylent-io/container-builder-shim/builder:0.13.3-multiarch.1`
  runs as `linux/amd64` on the Intel Mac and `container build` works [v: `container list`,
  image built 2026-12-09].

## B0 spike (`engine-spike`), Intel Mac, 2026-12-10

Host: MacBookPro16,2 (i5-1038NG7, 8 threads, 16 GB), macOS 26.7.3 (25G342), Swift 6.3.3
(swiftly toolchain, Command Line Tools only, no Xcode), container 1.7.1-multiarch.1
(`8a685ea`), docker CLI 29.8.2, Compose v5.5.0.

- **F-spike-build** — With only `Package.swift` switched to the forks, `swift package resolve`
  takes 14 min (cold) and `make build` 19.5 min (cold, debug); no source change needed. Warnings
  only: 46 × `init(cString:)` deprecated, 22 × redundant `await` [v: `make build`].
- **F-spike-tests** — `make test`: 1474 tests in 228 suites pass on x86_64 against the forks
  (7 min incl. build) [v: `make test`]. Answers Q1: yes.
- **F-spike-version-check** — The pin resolves to `1.7.1-multiarch.1`, but the check took only
  `1.7.1` from the apiserver, so socktainer warned "version mismatch" against its own fork and
  would have accepted Apple's `1.7.1` [v: startup log]. Fixed in B1.
- **F-spike-version-arch** — `docker version` shows `OS/Arch: macOS/arm64`; `docker info` shows
  `Architecture: x86_64` (it already used `Platform.current`) [v: CLI]. `/build` already
  defaulted to the host arch (`Arch.hostArchitecture()`); the `linux/arm64` query default was
  dead code. Fixed in B1.
- **F-spike-cli** — Pass on Intel: version, image pull/tag/inspect/rm, networks, run with arch
  `x86_64`, exit codes, env + stdin, exec (output, exit code, env, workdir), logs and `logs -f`,
  `cp` both ways, `stop`, `rm`, labels/`ps` filters, `wait`, `stats`, named volumes, bind mounts
  [v: `scripts/conformance/run.sh cli`, first run]. Expected failures: `top`, `pause`,
  `commit` (not implemented), `rename` of a started container, `--ip`.
- **F-spike-buildx** — Docker CLI 29's `docker build` is buildx. `/_ping` sends an empty
  `Builder-Version`, so buildx uses the docker-container driver: it boots
  `moby/buildkit:buildx-stable-1` as a container through socktainer (works) and leaves the
  result in its cache ("No output specified"), so `docker build -t x .` produces no image.
  `DOCKER_BUILDKIT=0 docker build` uses socktainer's `/build` [v: CLI]. Defect for B3+ ranking.
  buildx picks its `docker` driver only when `/grpc` answers an h2c hijack
  (`driver/docker/factory.go` Priority, buildx 0.37.1); on Linux daemons CLI 29 ignores
  `Builder-Version` [v: docker/cli `cmd/docker/builder.go`, 2026-12-20]. Fix: B10.
- **F-spike-container-mode** — `--network container:X` is passed to container as a network
  name; start fails with `no network for id container:X`, and `docker run` then hangs: the
  parked attach stream is never closed after the failed start, and the CLI ignores SIGTERM
  (sig-proxy) [v: socktainer log, `ps`]. Confirms F-shared-ns-ignored; the hang is a defect of
  its own (arch-neutral).
- **F-spike-vmnet-wedge** — At 03:31 the macOS InternetSharing daemon (which vmnet uses) stopped
  answering, and from then on every VM stop and `container network create` failed or hung; after
  a restart the apiserver could not start. Cause: a VM started on a network whose bridge had been
  stopped at 03:18; the kernel logged `bridge102: attached (recycled)` and `route already exists:
  192.168.254.0->bridge102`, and InternetSharing waited forever for
  `mis_vmnet_interface_attached_callback`, answering nothing else. container-network-vmnet then
  blocked in `vmnet_network_create` (synchronous XPC, no timeout), so every `container` command
  hung [v: `sample`, `log show`]. This is the bridge reuse of apple/container#2051 (fixed in the
  macOS 27.3 beta, not on 26.x); we reported it on #2275 and #2051. Recovery: `sudo killall -9
  InternetSharing`. Mitigation: container 1.7.1-multiarch.3 carries #2357 (an anchor interface
  pins each network's bridge) with our shutdown fixes (apple/container#2633).
- **F-spike-fork-installer** — The fork's 1.7.1-multiarch.1 release has only an x86_64
  installer; upstream CI's integration job runs on arm64 runners, so it needs an arm64 or
  universal fork installer (B8) [v: `gh release view`].

## B2 run (`conformance-harness`), Intel Mac, 2026-12-10

socktainer `bf866f7` on container 1.7.1-multiarch.3 and containerization 0.60.0-multiarch.2.
Results in `parity.md`.

- **F-spike-pins-3** — Moving the pins to 1.7.1-multiarch.3 / 0.60.0-multiarch.2 needs no source
  change; warm `make build` 5.5 min. With B1, startup logs "versions match: client
  1.7.1-multiarch.3 == server 1.7.1-multiarch.3"; `docker version` shows `macOS/amd64`; a
  `DOCKER_BUILDKIT=0` build with no `--platform` produces an `amd64` image [v: log, CLI,
  `cli:build`].
- **F-ci-steps-intel** — All six `ci_*` scenarios (the integration job's `docker` commands)
  pass on Intel [v: `run.sh cli`]. Answers Q2: yes, apart from the installer (F-spike-fork-installer).
- **F-dns-forwarder-arm64** — Containers cannot resolve each other by name or alias on Intel.
  socktainer embeds its per-network DNS forwarder image from `socktainer/dns-forwarder` 0.2.0,
  and that OCI archive has one manifest, `linux/arm64`; on amd64 every attempt to start the
  forwarder fails with `unsupported platform ... amd64`, so the guest's resolver (the gateway)
  answers NXDOMAIN [v: socktainer log, the archive's config blob]. Breaks `network_dns`,
  Testcontainers network aliases and every Compose project whose services talk by name. An
  architecture defect B1 missed. Fixed in B2a: `soylent-io/dns-forwarder` 0.2.0-multiarch.1 ships
  an image index for arm64 and amd64 (socktainer/dns-forwarder#3); all five scenarios pass.
- **F-start-fail-hang** — `docker run --rm` hangs when the container's start fails. The CLI then
  waits for `/wait?condition=removed`, because Docker Engine removes an `AutoRemove` container
  whose start failed. socktainer passes `autoRemove` to Apple container, which removes a
  container only when a started one exits, so a container whose start failed stays `Exited` and
  the wait never returns. Without `--rm`, `docker run` exits 125 with the start error in 3 s.
  `docker start -a` of such a container hangs the same way, and the CLI ignores SIGTERM and
  SIGQUIT because it forwards them to the container (`/kill`). Seen with an arm64-only image on
  Intel (the start fails with `Exec format error`, correctly, with no amd64 fallback) and with
  `--network container:X` (F-spike-container-mode) [v: `cli:run_start_fails`, runs with and
  without `--rm`, socktainer log]. Fix in socktainer: delete an auto-remove container when
  `/start` fails. Arch-neutral; offer upstream.
  Fixed in B3: `/start` removes an `--rm` container whose start failed (`run_start_fails` passes).
- **F-harness-scope** — The Compose scenarios' healthchecks, `depends_on`, named volumes,
  published ports, `build` and `down -v` work; only name resolution fails in them. Testcontainers
  generic containers, exec, copy, logs, wait strategies and the postgres module pass [v: logs].

## B10 run (`buildkit-api`), Intel Mac, 2026-12-20

socktainer `feat/buildkit-api` (debug) on container 1.7.1-multiarch.8, builder
container-builder-shim 0.13.3-multiarch.1 (BuildKit v0.34.1); docker 29.10.2, buildx 0.37.1.

- **F-buildkit-docker-driver** — With `/grpc` answering an h2c hijack, buildx picks its `docker`
  driver (`docker buildx ls`: `docker`, BuildKit v0.34.1, `linux/amd64 (+4)`); `buildx_default`
  passes. The builder's OCI worker carries the `snapshotter` label, so buildx turns on the OCI and
  docker exporters, multi-platform and attestations: a plain build exports an index with a
  provenance manifest, imported as is [v: `cli:buildx_default`, socktainer log].
- **F-buildkit-cold-builder** — Right after the builder VM starts, buildkitd's socket is not there
  yet: `buildctl dial-stdio` exits at once and buildx shows `listing workers: ... EOF`. socktainer
  now runs `buildctl debug info` until it answers after a builder start [v: builder stopped,
  then `docker buildx ls` (3.9 s, running) and `docker build --no-cache` (2.7 s), no EOF, 41482d8].
- **F-buildkit-names** — buildx sends `-t x` as name `x`; stored as `x:latest` it was missed by
  `docker run x`. Names now take container's normalization (`docker.io/library/x:latest`)
  [v: `--load`, two builds at once, untagged build].
- **F-buildkit-host-gateway** — `--add-host x:host-gateway` in a buildx build resolves to the
  builder network's gateway, as `docker run --add-host x:host-gateway` does (192.168.65.1 on
  `default` 192.168.65.0/24 after the services restart): socktainer adds moby's
  `host-gateway-ip` worker label [v: `docker build --add-host hg:host-gateway`, merged build].
- **F-buildkit-cancel** — Killing socktainer mid-build ends both `dial-stdio` processes in the
  builder and the build's `RUN`; buildx reports `error reading from server: EOF` [v: `container
  exec buildkit ps`].
