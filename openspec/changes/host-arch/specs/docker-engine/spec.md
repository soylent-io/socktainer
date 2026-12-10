## ADDED Requirements

### Requirement: Docker clients see the host architecture

socktainer SHALL report the Mac's architecture to Docker clients and build for it by default:
`docker version` shows `amd64` on an Intel Mac and `arm64` on Apple silicon, `docker info`
shows `x86_64` or `aarch64`, and `docker build` without `--platform` produces an image of
the host architecture.

#### Scenario: version on an Intel Mac

- **WHEN** `docker version --format '{{.Server.Arch}}'` runs on an x86_64 Mac
- **THEN** it prints `amd64`

#### Scenario: build on an Intel Mac

- **WHEN** `docker build` runs without `--platform` on an x86_64 Mac and the image runs `uname -m`
- **THEN** it prints `x86_64`

#### Scenario: arm64-only image on an Intel Mac

- **WHEN** `docker run --platform linux/arm64` names an image without an amd64 variant on an x86_64 Mac
- **THEN** the command fails with an unsupported-platform error instead of running an amd64 image
