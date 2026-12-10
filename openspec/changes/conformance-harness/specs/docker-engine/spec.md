## ADDED Requirements

### Requirement: Client conformance suite

The repository SHALL contain a conformance suite that runs the docker CLI, Docker Compose and
Testcontainers for Go against a Docker API socket, reports each scenario as pass, fail or skip,
and removes only the containers, networks, volumes and images it created.

#### Scenario: run against socktainer

- **WHEN** `scripts/conformance/run.sh` runs with socktainer serving `~/.socktainer/container.sock`
- **THEN** it prints one result per scenario and writes `results.tsv` and `results.md`
- **AND** containers, images, volumes and networks it did not create are left in place
