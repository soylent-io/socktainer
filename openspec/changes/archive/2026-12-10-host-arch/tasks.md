## 1. Code (socktainer)

- [x] 1.1 `Package.swift`, `Package.resolved`: the fork pair (H1)
- [x] 1.2 `/version` `Arch` from the host (H2); unit test
- [x] 1.3 `/build` default platform and builder image fetch from the host (H2); no unit test: the `/build` default was dead code (F-spike-version-arch) and the fetch is a call into ContainerAPIClient
- [x] 1.4 arm64 → amd64 fallback only on arm64 hosts (H3); unit test
- [x] 1.5 Version check on `X.Y.Z[-pre]` (H4); unit test
- [x] 1.6 CI: container installer from `soylent-io/container` releases (needs an arm64 installer, F-spike-fork-installer)
- [x] 1.7 `make fmt`, `make test`: 1479 pass

## 2. Checks (Intel Mac)

- [x] 2.1 socktainer starts with no version warning; `docker version` shows `macOS/amd64` (F-spike-pins-3)
- [x] 2.2 `docker build` with no `--platform` builds `amd64` (`cli:build`)
- [x] 2.3 B0's CLI scenarios rerun; no regressions (`parity.md`); missed: the DNS forwarder image (F-dns-forwarder-arm64, B2a)
