## Decisions

- **P1 — Net only first.** Every container in a VM already shares the VM's network namespace
  (vminitd never unshares it), so `container:X` needs no namespace work, only a second
  container in X's VM.
- **P2 — Lifetime follows Docker.** Y's exit leaves X running; stopping or removing X stops Y
  (in Docker Y loses its network); X cannot be removed without force while Y exists.
- **P3 — API shape is the fork's (Q4).** socktainer needs: create Y naming X, then the usual
  start/stop/kill/wait/exec/logs/stats/delete by Y's id.
