## ADDED Requirements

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
