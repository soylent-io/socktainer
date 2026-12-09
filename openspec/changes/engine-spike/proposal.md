## Why

The plan builds on socktainer (`openspec/reference/docker-engine/README.md`,
D-base-socktainer), but nothing has run it on Intel or against the soylent-io forks
(F-deps, F-fork-pair). This change is block B0; it answers Q1 (build and unit tests against
the forks on x86_64) and Q2 (CI integration steps on the Intel Mac), and sizes B1.

## What Changes

- Point `Package.swift` at `soylent-io/container` 1.7.1-multiarch.1 and
  `soylent-io/containerization` 0.59.0-multiarch.1 on a spike branch (repository: socktainer).
- Build on the Intel Mac; run `make test`.
- Run socktainer against the fork's apiserver; run the `docker` commands of
  `.github/workflows/pr-check.yaml`'s integration job by hand.
- Try `docker run`, `exec`, `logs`, `cp`, `build`, and a two-service Compose project
  (web + database, a named volume, a published port, service-name DNS).
- Patch only what blocks; record the rest in `findings.md` for B1 and B2.

No change on Apple silicon.

## Capabilities

### New Capabilities

- `docker-engine`: what Docker clients get from the socket.

### Modified Capabilities

None.

## Impact

- socktainer: spike branch (`Package.swift`, blockers only).
- container, containerization: none.
- Needs the Intel Mac with macOS 26 (this one).
