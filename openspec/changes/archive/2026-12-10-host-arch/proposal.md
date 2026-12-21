## Why

Block B1 of `openspec/reference/docker-engine/README.md`. B0 (`engine-spike`) built
socktainer unchanged against the forks and ran it on the Intel Mac; what it got wrong is
host-specific: `/version` says `arm64` (F-arm64-hardcoded), the builder image is fetched and
`docker build` defaults to `linux/arm64`, the version check rejects the fork's
`1.7.1-multiarch.1` (F-version-check), and on x86_64 an arm64 request falls back to amd64
under a "Rosetta" label (F-rosetta-fallback).

## What Changes

- `Package.swift`: `soylent-io/container` 1.7.1-multiarch.1 and `soylent-io/containerization`
  0.59.0-multiarch.1 on every host (D-deps). Fork only.
- `/version` `Arch` from the host (`amd64`, `arm64`).
- `/build` default platform and the builder image fetch use the host platform.
- The arm64 → amd64 fallback runs only on arm64 hosts.
- Version check compares the full `X.Y.Z[-pre]` on both sides.
- CI fetches the fork's container installer for the resolved fork version.

Everything except the dependency switch and CI is arch-neutral and goes upstream (D-upstream-first).

## Capabilities

### Modified Capabilities

- `docker-engine`: host architecture in `/version` and builds.

## Impact

- socktainer only. Apple silicon: same behaviour, except the fork pair replaces Apple's.
