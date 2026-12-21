## Decisions

- **N1 — One archive, an image index.** socktainer imports the archive with the host
  platform, so one index serves both hosts and socktainer needs no per-arch code.
- **N2 — Native runners, no emulation.** Each binary builds on a runner of its own
  architecture; buildah assembles the index from the two binaries.
- **N3 — `multiarch` is the fork's branch.** It is the fork's default branch and releases are
  built from it; the fork's `main` stays equal to upstream (the user's call).
