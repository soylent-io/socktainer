# Decisions — Docker engine on Apple container

Choices that span blocks. A choice about one block lives in that change's `design.md`.
A superseded entry is marked in place, not removed.

## D-base-socktainer — build on socktainer, not a new engine

2026-12-09. socktainer already serves ~75% of the applicable Docker Engine API v1.51
endpoints and ~84% of events, with Compose DNS, restart policies, health checks, build and a
large unit suite (F-coverage, F-implemented, F-tests-ci); it is Apache-2.0, active, and
written in Swift on the same container libraries we fork (F-project, F-arch-model). A new
engine would redo that work. Rejected: running `dockerd` in a VM (Lima/Colima) — one VM for
all containers, not the goal; a containerd shim on Containerization — Docker on top would
still need `dockerd` on macOS.

## D-vm-per-container — one Docker container, one Apple container

2026-12-09. The default mapping stays socktainer's: one `ContainerClient` container, one VM
(F-arch-model). Several containers share a VM only when Docker semantics require shared
namespaces (`container:X` network/PID/IPC modes, Compose `service:X`), through `LinuxPod`
(B4, F-linuxpod).

## D-via-apiserver — go through container's apiserver

2026-12-09. Keep socktainer's architecture: XPC to container-apiserver, not Containerization
in-process. Docker's containers, images, volumes and networks stay visible to `container`,
and one daemon owns VMs. Consequence: pods and pause need apiserver and runtime support in
container first (B3, B4).

## D-deps — the forks on Intel, upstream on Apple silicon

2026-12-09. socktainer pins `apple/container` 1.7.1 and `apple/containerization` 0.54.0
exactly (F-deps). Builds for Intel use `soylent-io/container` 1.7.1-multiarch.1 and
`soylent-io/containerization` 0.59.0-multiarch.1 (F-fork-pair); how the two dependency sets
coexist (a build setting, or the forks everywhere) is decided in B1 from B0's results.

2026-12-10, B1: the forks everywhere — one `Package.resolved`, and the fork pair keeps arm64 as
upstream has it; upstream PRs are cut from `upstream/main` without the dependency commit
(`host-arch` design H1).

## D-both-arch — Apple silicon and Intel

2026-12-09. `darwin/arm64` with Apple's container, `darwin/amd64` with the forks; guests of the
host's architecture, with Rosetta only on Apple silicon (F-rosetta-fallback). Host-specific
values come from the host, never a literal `arm64` (F-arm64-hardcoded).

## D-upstream-first — stay mergeable, send fixes upstream

2026-12-09. `upstream` is socktainer/socktainer. Arch-neutral fixes and features go upstream
as their own PRs with DCO sign-off and tests, per AGENTS.md (F-conventions); only the
dependency switch stays fork-only unless upstream takes Intel (Q3).

## D-api-1.51 — same Docker API version as upstream

2026-12-09. Target Docker Engine API v1.51 (moby v28.5.2), as upstream does (F-coverage); move
when upstream moves.
