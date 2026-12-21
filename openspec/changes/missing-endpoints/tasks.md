## 1. socktainer (upstream PRs)

- [x] 1.1 Remove an `AutoRemove` container whose start failed (M1)
- [x] 1.2 `GET /containers/{id}/top` (M2)
- [x] 1.3 Rename of a container that ran: dropped (M3)
- [ ] 1.4 buildx workaround in the README (M4)

## 2. Pause (forks)

- [x] 2.1 containerization `LinuxContainer.pause()`/`resume()`; container `RuntimeStatus.paused`, routes, client (apple container session)
- [x] 2.2 Q5: exec, logs, stats and wait work after a 30 s pause (container .8, Intel Mac): `logs -f`, `wait` and `exec -i` opened before the pause keep streaming; the guest clock catches up on unpause
- [x] 2.3 socktainer pin; `POST /containers/{id}/pause`, `/unpause`; inspect `Paused`, `Status: paused`; events

## 3. Record

- [ ] 3.1 Intel Mac: conformance run; `parity.md`, findings
