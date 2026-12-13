# docker-engine Specification

## Purpose
What Docker clients get from socktainer on the soylent-io forks, per host architecture. Client results per scenario are in `openspec/reference/docker-engine/parity.md`.

## Requirements

### Requirement: Docker clients run containers on an Intel Mac

On an x86_64 Mac with soylent-io/container running, socktainer SHALL serve the Docker Engine
API on its socket so that the `docker` CLI runs a `linux/amd64` container as one Apple
container, and `docker compose up` starts a multi-service project with a healthcheck, a named
volume and a published port. Service-name DNS on Intel is not yet built (B2a).

#### Scenario: docker run

- **WHEN** `docker run --rm alpine uname -m` runs with `DOCKER_HOST` set to socktainer's socket
- **THEN** it prints `x86_64`
- **AND** while it runs, `container list` shows one container for it

#### Scenario: Compose project

- **WHEN** `docker compose up -d --wait` starts a database service with a healthcheck and a named volume, and a web service with a published port
- **THEN** both services report healthy or running, the published port is bound on the Mac, and `docker compose down -v` removes the volume

### Requirement: Docker clients see the host architecture

socktainer SHALL report the Mac's architecture to Docker clients and build for it by default:
`docker version` shows `amd64` on an Intel Mac and `arm64` on Apple silicon, `docker info`
shows `x86_64` or `aarch64`, and `docker build` without `--platform` produces an image of
the host architecture (with the classic builder, `DOCKER_BUILDKIT=0`; buildx is F-spike-buildx).

#### Scenario: version on an Intel Mac

- **WHEN** `docker version --format '{{.Server.Arch}}'` runs on an x86_64 Mac
- **THEN** it prints `amd64`

#### Scenario: build on an Intel Mac

- **WHEN** `DOCKER_BUILDKIT=0 docker build` runs without `--platform` on an x86_64 Mac and the image runs `uname -m`
- **THEN** it prints `x86_64`

#### Scenario: arm64-only image on an Intel Mac

- **WHEN** `docker run --platform linux/arm64` names an image without an amd64 variant on an x86_64 Mac
- **THEN** socktainer does not substitute an amd64 image, and the container's start fails (`Exec format error`)

### Requirement: Containers resolve each other by name on an Intel Mac

On an x86_64 Mac, socktainer SHALL start each user network's DNS forwarder so that
containers on the network resolve each other by container name, network alias and Compose
service name.

#### Scenario: name and alias

- **WHEN** a container named `srv` with alias `srv-alias` runs on a user network on an x86_64 Mac
- **THEN** another container on that network resolves and reaches both `srv` and `srv-alias`

#### Scenario: Compose service name

- **WHEN** `docker compose up` starts two services on an x86_64 Mac, and one connects to the other by service name
- **THEN** the connection succeeds

### Requirement: Client conformance suite

The repository SHALL contain a conformance suite that runs the docker CLI, Docker Compose and
Testcontainers for Go against a Docker API socket, reports each scenario as pass, fail or skip,
and removes only the containers, networks, volumes and images it created.

#### Scenario: run against socktainer

- **WHEN** `scripts/conformance/run.sh` runs with socktainer serving `~/.socktainer/container.sock`
- **THEN** it prints one result per scenario and writes `results.tsv` and `results.md`
- **AND** containers, images, volumes and networks it did not create are left in place
