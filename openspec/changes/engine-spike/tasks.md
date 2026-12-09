## 1. Build (Intel Mac)

- [ ] 1.1 Record the host and toolchain: model, macOS build, Swift version, `container --version`
- [ ] 1.2 Spike branch: `Package.swift` on `soylent-io/container` 1.7.1-multiarch.1 and `soylent-io/containerization` 0.59.0-multiarch.1 (S1); `swift package resolve`
- [ ] 1.3 `make build`; record build errors and the fixes (S1)
- [ ] 1.4 `make test`; record failures and whether they are arch, fork or test-environment related (Q1)

## 2. Run (Intel Mac)

- [ ] 2.1 Start socktainer against the running apiserver (S2); version check passes (F-version-check); `docker version` and `docker info` with `DOCKER_HOST`
- [ ] 2.2 The integration job's `docker` commands from `pr-check.yaml`, as a script (S3, Q2)
- [ ] 2.3 `docker run`, `exec`, `logs -f`, `cp` both ways, `stop`, `rm`; `docker build` of a small Dockerfile (F-arm64-hardcoded)
- [ ] 2.4 Compose: web + database, a named volume, a published port, service-name DNS; `up`, `ps`, `logs`, `down -v`
- [ ] 2.5 A Testcontainers smoke test (one language) against the socket

## 3. Record

- [ ] 3.1 `findings.md`: what ran, what failed and why, the patches on the spike branch, the defects for B1 and B2
- [ ] 3.2 Reference README: answer Q1, Q2; link this change's archive in B0's row once merged
