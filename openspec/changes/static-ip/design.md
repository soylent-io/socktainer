## Decisions

- **S1 — The address lives in the attachment options.** Stored with the container
  configuration, so every start requests it again; dynamic addresses stay unstable across
  restarts, as today.
- **S2 — Checked twice.** socktainer rejects an address outside the network's subnet, or the
  gateway, at create (400, Docker's message); the helper rejects an address in use at start,
  surfaced as 409.
- **S3 — No gateway or IP range for now.** vmnet picks the gateway; `--gateway` other than the
  subnet's first host and `--ip-range` keep their warning.
