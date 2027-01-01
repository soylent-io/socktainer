## Decisions

- **K1 — Formulae build from source.** No signing identity is needed, and Homebrew's Xcode
  requirement already holds on these Macs. The release assets are for users without Homebrew.
- **K2 — Universal release.** The workflow builds and tests on `macos-26` (arm64) and
  `macos-26-intel` (x86_64), then on the latter joins the binaries with `lipo`, signs ad hoc, and puts a zip, an
  unsigned installer and `SHA256SUMS` in a draft release, published by hand. A manual run builds
  the same assets as workflow artifacts. Without a Developer ID nothing is notarized; the README
  says how to open the downloads.
- **K3 — One container for both architectures.** socktainer links the fork's client libraries,
  so it depends on the fork's container at the pinned tag on every Mac, never on Apple's.
  `soylent-io/tap/container` conflicts with homebrew-core's `container`.
- **K4 — The service keeps the user's `HOME`.** The socket is `~/.socktainer/container.sock` and
  the `socktainer` context lands in `~/.docker`, so `docker context use socktainer` works as
  after a manual start. Logs go to `var/log/socktainer.log`.
- **K5 — Tags.** `v<upstream version>-multiarch.<n>`, for example `v1.6.1-multiarch.1`; the
  binary reports it through `BUILD_VERSION`.
