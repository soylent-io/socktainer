## ADDED Requirements

### Requirement: docker update --memory changes a running container's limit

socktainer SHALL apply `docker update --memory` to a running container, up to the memory it
started with, until the container stops.

#### Scenario: lower the limit

- **WHEN** a container runs with 1 GiB and the client runs `docker update --memory 512m` on it
- **THEN** `docker inspect` shows `HostConfig.Memory` 536870912 and `docker stats` a 512 MiB limit

#### Scenario: above the start size

- **WHEN** the client asks for more memory than the container started with
- **THEN** the update fails with 400 naming both sizes

#### Scenario: stopped container

- **WHEN** the client runs `docker update --memory 512m` on a stopped container
- **THEN** the update fails with 409 and nothing changes
