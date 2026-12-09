## Context

From `openspec/reference/docker-engine/findings.md`:

- socktainer is a client of container's apiserver and pins container 1.7.1 with
  containerization 0.54.0 (F-arch-model, F-deps); the fork is 1.7.1 plus 30 commits on
  containerization 0.59.0-multiarch.1 (F-fork-pair).
- It assumes arm64 in `/version`, `/build` and the builder (F-arm64-hardcoded); its version
  check compares `X.Y.Z` only (F-version-check).
- The fork already runs amd64 containers and builds on the Intel Mac (F-fork-pair,
  F-builder-amd64).

## Goals / Non-Goals

**Goals:** a socktainer binary for x86_64 serving the `docker` CLI on the Intel Mac; `make test`
result; the integration steps' result; a Compose project up; a list of defects for B1 and B2.

**Non-Goals:** a clean dependency switch for both arches (B1), the conformance harness (B2),
missing endpoints (B3+), packaging (B8).

## Decisions

- **S1 — swap the two packages, nothing else first.** Changing only `Package.swift` shows
  whether the 0.54 → 0.59 containerization gap breaks socktainer's code; source fixes follow
  only for build errors.
- **S2 — run against the fork's running apiserver.** The services already run from
  `../container` (install root `../container/`); socktainer runs with `--no-auto-start` (the
  services are already up) and `--no-docker-context` (no change to the user's Docker
  contexts) [v: `Sources/socktainer/main.swift:12-19`]. Its socket stays in `~/.socktainer`, used via
  `DOCKER_HOST`, not `/var/run/docker.sock`.
- **S3 — CI steps by hand.** The integration job's commands are copied from
  `pr-check.yaml` into a script under the spike branch, so B2 can grow it.

## Risks / Trade-offs

- [containerization 0.59 API changes break the build] → fix the call sites on the spike
  branch and list them for B1.
- [x86_64 builds of Vapor or zstd dependencies fail] → record; they are cross-platform Swift and
  C, so unlikely.
- [The fork's apiserver and socktainer's linked client disagree over XPC] → same 1.7.1 base;
  if they do, build socktainer against the exact fork commit `21ae158`.
