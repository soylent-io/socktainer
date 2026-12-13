## ADDED Requirements

### Requirement: A removed-on-exit container whose start failed is removed

When the start of a container created with `AutoRemove` fails, socktainer SHALL remove the
container and emit its `destroy` event.

#### Scenario: run --rm with a failing start

- **WHEN** `docker run --rm` starts a container whose start fails
- **THEN** the command exits with status 125 and the container no longer exists

### Requirement: Top lists a running container's processes

`GET /containers/{id}/top` SHALL list the processes of a running container.

#### Scenario: top

- **WHEN** a container runs `sleep 300` and the client runs `docker top` on it
- **THEN** the output lists the `sleep 300` process

### Requirement: Pause and unpause

socktainer SHALL pause and unpause a running container.

#### Scenario: pause

- **WHEN** the client pauses a running container
- **THEN** inspect reports status `paused`, and after unpause the container runs on

### Requirement: Rename keeps a stopped container's filesystem

Renaming a stopped container SHALL keep the files it wrote.

#### Scenario: rename after a run

- **WHEN** a container wrote a file, stopped, and is renamed
- **THEN** the container under the new name starts with the file in place
