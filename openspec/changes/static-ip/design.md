## Decisions

- **S1 — The address lives in the attachment options.** Stored with the container
  configuration, so every start requests it again; dynamic addresses stay unstable across
  restarts, as today.
- **S2 — Checked twice.** socktainer rejects a malformed address, or one outside the network's
  subnet, at create (400, moby's `invalid endpoint settings` messages); the network helper rejects
  an address in use or not usable, at start. An address in use, or one moby's IPAM holds (the
  subnet's network and gateway addresses, and the IPv4 broadcast), is moby's 403 `Address already
  in use`; another unusable address is a 400 `invalid endpoint settings` with the helper's message.
  Since container 1.7.1-multiarch.8 an unusable IPv4 address comes as `invalidArgument` outside the
  allocator's range; the address just past it (usable in moby) was `exists` (403) before. An IPv6
  address the guest interface cannot set (container's `unsupported`, e.g. vmnet networks on
  macOS 26), or one on a network without an IPv6 subnet, is moby's 400 for a network without IPv6
  subnets.
- **S3 — No gateway or IP range for now.** vmnet picks the gateway; `--gateway` other than the
  subnet's first host and `--ip-range` keep their warning.
