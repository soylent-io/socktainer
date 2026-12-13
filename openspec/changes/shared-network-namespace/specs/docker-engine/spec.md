## ADDED Requirements

### Requirement: A container can join another container's network namespace

A container created with `NetworkMode: container:X` SHALL share X's network namespace.

#### Scenario: container network mode

- **WHEN** container X serves HTTP on 127.0.0.1:8000 and the client runs `docker run --network container:X` with `wget http://127.0.0.1:8000/`
- **THEN** the request succeeds
