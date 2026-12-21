## ADDED Requirements

### Requirement: The fork installs and runs as a service

socktainer SHALL install from the `soylent-io/tap` Homebrew tap on Intel and Apple silicon Macs
and run as a launchd service reachable through the `socktainer` Docker context.

#### Scenario: Homebrew service

- **WHEN** the user runs `brew install soylent-io/tap/socktainer` and `brew services start socktainer`
- **THEN** `docker --context socktainer version` reports socktainer's server version

#### Scenario: Universal release

- **WHEN** a `v*-multiarch.*` tag is pushed on `apple-container`
- **THEN** the release carries a universal socktainer binary, its SHA-256 and an installer
