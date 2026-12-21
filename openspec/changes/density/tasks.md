## 1. Measure

- [x] 1.1 `scripts/bench/density.sh` (run --rm, start, idle host/guest memory, compose)
- [x] 1.2 Intel Mac: `-n 5`; results in findings (F-vm-cost)
- [x] 1.4 Intel Mac: `-n 20`; results in findings (F-vm-cost)
- [ ] 1.3 Apple silicon host (skipped while no such host is available, Q8)

## 2. Budget and fixes

- [x] 2.1 Budgets per container (host MB, start ms) in `design.md`
- [x] 2.2 Rank fixes: VM memory default and overhead, guest kernel/init size, B6 balloon, start path (design D2)
- [ ] 2.3 Re-measure after each fix
