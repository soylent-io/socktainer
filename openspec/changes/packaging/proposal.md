## Why

Block B8 of `openspec/reference/docker-engine/README.md`. The fork runs only from a local build:
there is no release, the homebrew-core formula is arm64-only and depends on Apple's container,
and its service sets `HOME` to `var/run/socktainer`, so the Docker context lands where the Docker
CLI never looks.

## What Changes

- Fork release workflow: universal (arm64 + x86_64) binary and installer on a `v*-multiarch.*` tag.
- `soylent-io/tap/socktainer`: builds the fork tag from source, depends on
  `soylent-io/tap/container`, runs as a Homebrew launchd service in the user's own `HOME`.
- `soylent-io/tap/container`: the container fork at the tag socktainer pins.
- README: install and service section for the fork.

## Capabilities

### Modified Capabilities

- `docker-engine`: install and run as a service on Intel and Apple silicon.

## Impact

- New workflow on `apple-container`; two formulae in `soylent-io/homebrew-tap`; container pin.
