## Why

Block B5 of `openspec/reference/docker-engine/README.md`. `docker run --ip`, `--ip6` and
Compose `ipv4_address` are dropped today: socktainer decodes `IPAMConfig` and ignores it, and
container's allocator takes no address (F-static-ip).

## What Changes

- container (fork, the "apple container" session): `AttachmentOptions.ipv4Address`/`ipv6Address`;
  the network helper reserves the requested address; conflict and out-of-subnet errors.
- socktainer: passes `IPAMConfig.IPv4Address`/`IPv6Address` from create and network connect;
  validates the address against the network's subnet at create (400); reports `IPAMConfig`
  in inspect; maps an address in use at start to 403, as moby.
- `network connect` after create stays a no-op unless VZ gains NIC hotplug (F-network-connect).

## Capabilities

### Modified Capabilities

- `docker-engine`: static container addresses.

## Impact

- container fork release and socktainer pin; socktainer create, inspect, start.
