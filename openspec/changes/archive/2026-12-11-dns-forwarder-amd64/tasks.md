## 1. dns-forwarder (fork)

- [x] 1.1 Release workflow: per-arch binaries, one image index (N1, N2)
- [x] 1.2 CI, Dockerfile, Makefile, toolchain, README for both architectures
- [x] 1.3 Upstream PR (socktainer/dns-forwarder#3)
- [x] 1.4 Release `v0.2.0-multiarch.1` from `multiarch` (N3); the archive holds amd64 and arm64

## 2. socktainer

- [x] 2.1 Pin `soylent-io/dns-forwarder` 0.2.0-multiarch.1
- [x] 2.2 Intel Mac: all conformance suites; `parity.md` updated: 28 of 36 pass, the five DNS scenarios included
