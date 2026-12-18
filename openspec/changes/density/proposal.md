## Why

Block B7 of `openspec/reference/docker-engine/README.md`. One VM per container costs host
memory and start time (F-vm-cost: ~325 MB host per idle alpine container, ~2.2 s for
`docker run --rm alpine true` on the Intel Mac). There is no repeatable measurement and no budget.

## What Changes

- `scripts/bench/density.sh`: through the Docker socket, measures `run --rm` latency,
  sequential start latency, host memory per idle container (`footprint` of the VM and runtime
  helper processes, before and after), guest memory used, and `compose up --wait` time and host
  memory for the conformance web-db stack.
- Results per host in `openspec/reference/docker-engine/findings.md`; budgets in `design.md`
  once measured; fixes ranked by what the numbers show (B6's balloon is the memory lever).

## Capabilities

### Modified Capabilities

- `docker-engine`: density and start-time budgets.

## Impact

- New script only; no runtime change until fixes are chosen.
