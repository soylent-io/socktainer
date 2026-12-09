## ADDED Requirements

### Requirement: Docker clients run containers on an Intel Mac

On an x86_64 Mac with soylent-io/container running, socktainer SHALL serve the Docker Engine
API on its socket so that the `docker` CLI runs a `linux/amd64` container as one Apple
container, and `docker compose up` starts a multi-service project whose services reach each
other by service name.

#### Scenario: docker run

- **WHEN** `docker run --rm alpine uname -m` runs with `DOCKER_HOST` set to socktainer's socket
- **THEN** it prints `x86_64`
- **AND** while it runs, `container list` shows one container for it

#### Scenario: Compose project

- **WHEN** `docker compose up -d` starts a web service and a database service with a named volume
- **THEN** the web service reaches the database by its service name, and its published port answers on the Mac
