## Context

One VM per container. Measured on the Intel Mac (16 GiB, container 1.7.1-multiarch.8,
`scripts/bench/density.sh -n 20`, F-vm-cost):

| Metric | Now | `container` CLI alone |
|---|---|---|
| `docker run --rm alpine true` | 3.0 s | 2.2 s |
| `docker run -d`, containers 1–10 | 2.2–3.8 s | |
| `docker run -d`, containers 17–20 | 7.2–9.2 s | |
| Host `footprint` per idle alpine container | 298 MB (1 GiB VM, 117 MB used in the guest) | ~325 MB |
| web-db Compose `up --wait` | 14.3 s, 1.1 GB | |

## Decisions

- **D1 — Budgets (Intel Mac, idle host, cached images).**
  - `docker run --rm alpine true`: ≤ 2.5 s, i.e. ≤ 0.3 s over `container run --rm`.
  - `docker run -d`: ≤ 3 s per container, for each of 20 in a row.
  - Host memory: ≤ 250 MB per idle alpine container; 20 idle containers ≤ 5 GB (was 200 MB and
    4 GB; 227 MB measured on 1.8.0-multiarch.15 is accepted).
  - web-db `compose up --wait`: ≤ 12 s.
  - Apple silicon budgets once a host is available (Q8).
- **D2 — Fixes, ranked by gap to budget.**
  1. Start time past ~16 VMs (3× the budget). First find the cause: host memory pressure
     (`memory_pressure`, swap-ins) vs. serialisation in the apiserver, vmnet or socktainer.
     Measure per phase: socktainer create, bootstrap, VM boot, start. (socktainer, container)
  2. socktainer's own overhead: `docker run --rm` takes 0.8 s more than `container run --rm`.
     Trace the create/attach/start/wait calls for redundant round trips. (socktainer)
  3. Host memory: an idle container uses 117 MB but holds 298 MB. Use free-page reporting or
     the balloon to give unused guest pages back (Q6, B6 follow-up), then a smaller default VM
     size. (container, containerization)
  4. Guest kernel and init: boot time and resident size. (containerization)
- **D3 — Re-measure** with `density.sh -n 20` after each fix and add the results to
  F-vm-cost.

## Risks

- A smaller default VM size can OOM workloads that moby would run without a limit. Prefer page
  reclaim to shrinking the default.
- The numbers are noisy: the host also ran a buildkit VM and other sessions' work.
