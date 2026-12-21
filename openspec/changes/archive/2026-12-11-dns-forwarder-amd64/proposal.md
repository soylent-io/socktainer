## Why

Block B2a of `openspec/reference/docker-engine/README.md`. B2's run showed that containers
cannot resolve each other by name on the Intel Mac (F-dns-forwarder-arm64): the DNS forwarder
image embedded from `socktainer/dns-forwarder` 0.2.0 is `linux/arm64` only, so every network's
forwarder fails to start on amd64. Five of B2's twelve failures, including every Compose
project whose services talk by name, come from it.

## What Changes

- `soylent-io/dns-forwarder` (fork of `socktainer/dns-forwarder`), branch `multiarch`: the
  release builds the static musl binary on a native runner per architecture and publishes
  one OCI image index for linux/arm64 and linux/amd64; CI checks both; versions may carry a
  pre-release suffix. Released as `v0.2.0-multiarch.1`, built from `multiarch`. Offered
  upstream as socktainer/dns-forwarder#3.
- socktainer `Package.swift`: `dns-forwarder` from `soylent-io/dns-forwarder` at
  `0.2.0-multiarch.1`. Fork only, until upstream releases the change.

## Capabilities

### Modified Capabilities

- `docker-engine`: service-name and alias DNS on Intel.

## Impact

- dns-forwarder and socktainer's pin. Apple silicon picks the arm64 image from the index, as
  before.
