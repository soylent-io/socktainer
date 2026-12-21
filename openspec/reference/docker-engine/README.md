# Docker engine on Apple container — reference

Goal: a Docker engine where **each Docker container is one Apple container** (its own VM),
usable from the `docker` CLI, Docker Compose and Testcontainers, on Apple silicon (Apple's
`container`) and on Intel (the soylent-io forks). Built on socktainer (D-base-socktainer).
It is not a spec: what is built is in `openspec/specs/`, and the block in progress is its
change in `openspec/changes/`.

| File | What it is | Source of truth for |
|---|---|---|
| `README.md` | this page: rules, blocks in order of work, open questions | the order and the scope |
| `findings.md` | what the code and upstream say today, with how each point was checked | the starting state |
| `decisions.md` | choices that span blocks | the choices |
| `parity.md` | what real clients do against socktainer, per host | client results |

Marks: **[v]** checked, with how; **[i]** inferred; **[?]** to check.

## Rules

- **Three repositories, one plan.** socktainer (here), `soylent-io/container` (`../container`)
  and `soylent-io/containerization` (`../containerization`). A change names the repository of
  each task; the code lands where the task says.
- **Upstream first.** Keep this clone mergeable with `upstream/main`; anything that is not
  Intel-specific or fork-specific is offered to socktainer as its own PR (D-upstream-first).
- **One VM per container.** A Docker container maps to one Apple container; a pod (several
  containers in one VM) is used only where Docker semantics require shared namespaces
  (D-vm-per-container).
- **Client behaviour is the test.** A feature is done when the real client (docker CLI,
  Compose, Testcontainers) does what it does against Docker Engine, on the host the task
  names (B2's harness).
- **Host claims need that host.** The development Mac is Intel (MacBookPro16,2, macOS 26.7.3);
  Apple silicon runs need another machine (Q8).
- **Ids are slugs**, not sequence numbers: findings `F-<slug>`, decisions `D-<slug>`, open
  questions `Q<n>` (fixed list below; a new question takes the next free number in the
  same commit that adds it).
- **No status column.** Progress is a change's `tasks.md`. A row links its change while open
  and the archive once merged.

## Blocks, in order of work

| # | Block | Repo | Needs | Change |
|---|---|---|---|---|
| B0 | Spike: build socktainer against the soylent-io forks on the Intel Mac; run `make test` and the CI integration steps; `docker run`, `exec`, `logs`, `build`, a two-service Compose project. Answers Q1, Q2 | socktainer | — | [`engine-spike`](../../changes/archive/2026-12-10-engine-spike/) |
| B1 | Host architecture: dependency switch to the forks (D-deps), host arch instead of `arm64` in `/version`, `/build` and the builder (F-arm64-hardcoded), no Rosetta fallback on x86_64 (F-rosetta-fallback), version check accepts the fork | socktainer | B0 | [`host-arch`](../../changes/archive/2026-12-10-host-arch/) |
| B2 | Conformance harness: docker CLI scenarios, Compose sample projects, Testcontainers (Go, Java) against the socket; run on both hosts; a parity table that extends upstream #14 with client results (Q7) | socktainer | B1 | [`conformance-harness`](../../changes/archive/2026-12-13-conformance-harness/) |
| B2a | DNS forwarder on amd64: a multi-arch `dns-forwarder` image and the pin, so containers resolve each other by name on Intel (F-dns-forwarder-arm64); unblocks Compose and Testcontainers networks | socktainer, dns-forwarder | B2 | [`dns-forwarder-amd64`](../../changes/archive/2026-12-11-dns-forwarder-amd64/) |
| B3 | Missing endpoints that the forks can back: `/commit` on `container commit` (F-container-commit), `/containers/{id}/top` via exec in the guest, `pause`/`unpause` on VM pause (F-vm-pause, Q5) | socktainer, container | B2 | [`missing-endpoints`](../../changes/missing-endpoints/) |
| B4 | Shared namespaces: `--network container:X`, `--pid container:X`, `--ipc container:X`, Compose `network_mode: service:X` as several containers in one VM (`LinuxPod`, F-linuxpod), exposed through container's apiserver (Q4) | container, socktainer | B2 | [`shared-network-namespace`](../../changes/shared-network-namespace/) |
| B5 | Networking gaps: static IPs (`--ip`, IPAM) via an address request in container's network plugin (F-static-ip); `network connect` after create stays a no-op unless VZ gains NIC hotplug (F-network-connect) | container, socktainer | B2 | [`static-ip`](../../changes/static-ip/) |
| B6 | Memory: a balloon device in Containerization; `docker update --memory` and idle reclaim (F-no-balloon, Q6) | containerization, container, socktainer | B2 | [`update-memory`](../../changes/update-memory/) |
| B7 | Density and start time: measure per-container host memory and start latency for Compose stacks on both hosts; budget and fixes (F-vm-cost) | all | B2 | — |
| B8 | Packaging: x86_64 (or universal) installer and Homebrew formula pinned to the forks; `docker context` set up; launchd service | socktainer | B1 | [`packaging`](../../changes/packaging/) |
| B9 | Upstream: Intel support and arch-neutral fixes to socktainer (Q3); pods and pause to apple/container as proposals | socktainer, container | B3, B4 | — |
| B10 | BuildKit API: serve `/grpc` and `/session` (h2c hijack) from a BuildKit daemon so buildx uses its `docker` driver, and land its image export in container's image store, e.g. through a local registry or an OCI tar load (F-spike-buildx) | socktainer | B2 | [`buildkit-api`](../../changes/buildkit-api/) |

Why this order:

- **B0 first.** Nothing has run socktainer on Intel or against the forks; the spike sizes B1.
- **B1 before B2.** The harness has to run on the development Mac, which is Intel.
- **B2 before B3–B7.** The gaps are ranked by what real clients hit, not by the endpoint list.
- **B2a next (done).** B2's run (`parity.md`) shows one defect behind five of twelve failures, including
  every Compose project: service-name DNS is down on Intel (F-dns-forwarder-arm64).
- **Then by client impact:** `docker build` without an image (F-spike-buildx, add to B3) and
  `docker run` hanging after any failed start (F-start-fail-hang, add to B3; arch-neutral, offer
  upstream) break common workflows; the `--network container:X` mode itself is B4; `top`,
  `pause`, `commit`, `rename` (B3) and `--ip` (B5) are rarer. B6 and B7 need measurements, not
  client fixes.
- **B4 is the large one.** It changes container's runtime model (one `LinuxContainer` per
  runtime helper, F-runtime-one-container) and is the only way to support Docker's
  namespace-sharing modes.

Out of scope: Swarm (services, nodes, secrets, configs), plugins, `/session`; `--network host`
meaning the Mac's network (a VM has its own; F-host-mode); devices and real `--privileged`
(F-privileged).

## Open questions

| Q | Question | Blocks | How to answer |
|---|---|---|---|
| Q1 | Does socktainer build and pass `make test` against `soylent-io/container` 1.7.1-multiarch.1 and `soylent-io/containerization` 0.59.0-multiarch.1 on x86_64? | B0 | **Yes**, unchanged: 1474 tests pass (F-spike-build, F-spike-tests) |
| Q2 | Do the CI integration steps (`.github/workflows/pr-check.yaml`) pass on the Intel Mac? | B0 | **Yes**: all six `ci_*` scenarios pass; CI itself needs an arm64 fork installer (F-ci-steps-intel, F-spike-fork-installer) |
| Q3 | Will upstream take Intel support? AGENTS.md says "Apple Silicon (arm64) only" | B9 | ask in an issue once B1 works |
| Q4 | How should container's apiserver expose a pod: a new resource, or a container that joins another's VM? Who owns the pod's lifetime? | B4 | design in B4 from `RuntimeService` and `LinuxPod` |
| Q5 | Does VZ pause/resume keep vminitd's vsock connections and timers healthy long enough for `docker pause`? | B3 | Yes: vsock streams and timers survive a 30 s pause (container .8, Intel Mac) |
| Q6 | Does Virtualization.framework's traditional balloon reclaim enough without free page reporting to matter for density? | B6 | measure with a balloon on an idle container |
| Q7 | Which client suites define "done": Compose's e2e tests, Testcontainers' module tests, or a curated scenario list? | B2 | **A curated scenario list** (`scripts/conformance/`), grown per block; results in `parity.md` (C5) |
| Q8 | Which Apple silicon Mac runs the arm64 checks, and can it be a self-hosted runner? | B0–B2 | **Skipped** (2026-12-13): Intel only for now |
