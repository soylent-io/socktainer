## Decisions

- **S1 — The address lives in the attachment options.** Stored with the container
  configuration, so every start requests it again; dynamic addresses stay unstable across
  restarts, as today.
- **S2 — Checked twice.** socktainer rejects a malformed address, or one outside the network's
  subnet, at create (400, moby's `invalid endpoint settings` messages); the network helper rejects
  an address in use, or the subnet's network, gateway or broadcast address, at start. An address
  in use is moby's 403 `Address already in use`.
- **S3 — No gateway or IP range for now.** vmnet picks the gateway; `--gateway` other than the
  subnet's first host and `--ip-range` keep their warning.
