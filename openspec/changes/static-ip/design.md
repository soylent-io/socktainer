## Decisions

- **S1 — The address lives in the attachment options.** Stored with the container
  configuration, so every start requests it again; dynamic addresses stay unstable across
  restarts, as today.
- **S2 — Checked twice.** socktainer rejects a malformed address, or one outside the network's
  subnet, at create (400, moby's `invalid endpoint settings` messages); the network helper rejects
  an address in use, or the subnet's network, gateway or broadcast address, at start. An address
  in use, or the subnet's network, gateway or broadcast address (moby's IPAM holds them), is
  moby's 403 `Address already in use`. Since container 1.7.1-multiarch.8 those come as
  `invalidArgument` outside the allocator's range; the address just past the range (usable in
  moby) is a 400 `invalid endpoint settings` there, and `exists` (403) before .8. An IPv6 address the guest interface cannot set (container's
  `unsupported`, e.g. vmnet networks on macOS 26), or one on a network without an IPv6 subnet,
  is moby's 400 for a network without IPv6 subnets.
- **S3 — No gateway or IP range for now.** vmnet picks the gateway; `--gateway` other than the
  subnet's first host and `--ip-range` keep their warning.
