## ADDED Requirements

### Requirement: docker build through buildx's default builder

socktainer SHALL serve BuildKit's API on `/grpc` and `/session`, so that buildx uses its `docker`
driver and a build without an output leaves the image in socktainer's image store.

#### Scenario: plain docker build

- **WHEN** Docker CLI 29 with buildx runs `docker build -t x .`
- **THEN** `docker run x` runs the built image

#### Scenario: output to the client

- **WHEN** the client runs `docker build -o type=local,dest=out .`
- **THEN** the build's files are in `out` and no image is added
