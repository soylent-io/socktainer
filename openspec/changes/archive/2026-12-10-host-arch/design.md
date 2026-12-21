## Context

B0 results are in `findings.md` (F-spike-*). The forks build and pass socktainer's code
unchanged; only arch literals and the version check differ on Intel.

## Decisions

- **H1 — forks everywhere.** `Package.swift` can branch on the manifest's host arch, but
  `Package.resolved` holds one pin set, and the fork pair is upstream 1.7.1 plus multiarch
  commits that keep arm64 as it was. One pin set; upstream PRs are cut from `upstream/main`
  without this commit (D-deps resolved).
- **H2 — host platform from `Platform.current`.** Containerization already normalizes `uname -m`
  (`x86_64` → `amd64`, `arm64` + variant `v8`). `/version` reports its `architecture`
  (GOARCH naming, as Docker's `/version` does); `/info` keeps `uname -m` naming
  (`dockerInfoArchitecture`).
- **H3 — fallback only where Rosetta exists.** `RosettaFallback.shouldRetryAsAmd64` takes the
  host platform; on x86_64 an arm64-only image fails with the fork's `.unsupported` error
  instead of being silently pulled as amd64 (the fork has no arm64 emulation).
- **H4 — version check on the full version.** The resolved pin is `1.7.1-multiarch.1`; the
  check took only `1.7.1` from the apiserver. Both sides now take `X.Y.Z` plus an optional
  pre-release, so `1.7.1-multiarch.1` matches itself and not Apple's `1.7.1`.
