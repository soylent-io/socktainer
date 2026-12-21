## Decisions

- **C1 — shell runner, one function per scenario.** A suite is `<suite>.sh` with
  `scenario_<name>` functions; exit 0 pass, 77 skip, else fail. The CI job's commands port
  over unchanged, and new scenarios are a few lines each.
- **C2 — own only what you create.** Every resource is named `sct-*` or labelled
  `io.socktainer.conformance=1`; cleanup after each scenario removes only those. The CI job
  prunes all images and volumes, which on a developer Mac would remove other work (the
  apiserver is shared with `container`).
- **C3 — known gaps stay in as failing scenarios.** `top`, `pause`, `commit`, `rename` of a
  started container, `--network container:X` and `--ip` fail today (F-gaps); they become the
  checks for B3–B5.
- **C4 — Testcontainers for Go first.** Go is on the Mac and on acola-builder; the test binary
  is cross-built with `go test -c` (`CT_GO_BUILD="acola acola-builder --"`), and runs on the Mac
  against the socket. Java needs a build tool the Mac lacks.
- **C5 — Q7's answer: a curated scenario list.** Compose's e2e suite targets Docker Engine
  internals (plugins, `docker` CLI hooks) and Testcontainers' module suites pull dozens of
  images; a list of client-level scenarios, grown per block, is what "done" means here.
