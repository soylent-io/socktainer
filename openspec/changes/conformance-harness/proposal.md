## Why

Block B2 of `openspec/reference/docker-engine/README.md`: rank the gaps by what real clients
hit (rule "client behaviour is the test"). Upstream's CI runs ~70 `docker` commands and no
Compose or Testcontainers suite (F-tests-ci); its parity table (#14) counts endpoints, not
client results (F-coverage). Answers Q7.

## What Changes

- `scripts/conformance/`: a runner over three suites against any Docker API socket:
  - `cli`: the integration job's commands (scoped to what they create) plus run, exec, logs,
    cp, ports, volumes, bind mounts, DNS, build, and the known gaps (top, pause, commit,
    rename, `container:X`, static IPs) as failing scenarios;
  - `compose`: sample projects (web + database with healthcheck, named volume, published port,
    service DNS; build + depends_on + one-shot service; restart);
  - `testcontainers-go`: generic container with port wait, exec/logs/copy, network alias,
    the Postgres module (Ryuk on).
- Results as TSV and Markdown; a parity table per host in `reference/docker-engine/parity.md`.
- Scenarios never prune what they did not create (the integration job's global prunes are
  replaced), so the harness is safe on a Mac with other containers.

Repository: socktainer. Offered upstream as is (arch-neutral).

## Capabilities

### Modified Capabilities

- `docker-engine`: a client conformance suite defines done.

## Impact

- socktainer: `scripts/conformance/`, docs. No change to the daemon.
- Java Testcontainers: no Maven or Gradle on the Intel Mac; left for a later run (Q7).
- Apple silicon run: needs Q8's machine.
