## ADDED Requirements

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
