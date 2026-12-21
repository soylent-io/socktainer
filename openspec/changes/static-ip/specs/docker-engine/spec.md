## ADDED Requirements

### Requirement: A container gets the address it asks for

socktainer SHALL give a container the address requested in its endpoint's `IPAMConfig`.

#### Scenario: run --ip

- **WHEN** a network has subnet 10.231.0.0/24 and the client runs a container on it with `--ip 10.231.0.50`
- **THEN** the container's interface has 10.231.0.50

#### Scenario: address in use

- **WHEN** a second container asks for an address a running container holds
- **THEN** its start fails with an error naming the address
