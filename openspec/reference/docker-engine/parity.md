# Client parity

What real Docker clients do against socktainer, from `scripts/conformance/run.sh`. One row per
scenario; the cause names a finding. Extends upstream socktainer #14 (endpoint list) with
client results.

## Intel Mac, 2026-12-10

socktainer `engine-spike` (`bf866f7`, debug) on container 1.7.1-multiarch.3 and
containerization 0.60.0-multiarch.2; MacBookPro16,2, macOS 26.7.3; docker CLI 29.8.2, Compose
v5.5.0, testcontainers-go v0.45.0.

Totals: 23 pass, 13 fail of 36 scenarios. Five failures are one defect (F-dns-forwarder-arm64),
one is F-start-fail-hang, seven are known gaps.

| Suite | Scenario | Result | Cause |
|---|---|---|---|
| cli | ci_version | PASS | |
| cli | ci_images | PASS | |
| cli | ci_load | PASS | |
| cli | ci_image_by_id | PASS | |
| cli | ci_networks | PASS | |
| cli | ci_volumes | PASS | |
| cli | run_arch | PASS | `x86_64` in the guest |
| cli | run_exit_code | PASS | |
| cli | run_env_stdin | PASS | |
| cli | exec_logs | PASS | |
| cli | logs_follow | PASS | |
| cli | cp | PASS | |
| cli | port_publish | PASS | |
| cli | volume_mount | PASS | |
| cli | bind_mount | PASS | |
| cli | build | PASS | `DOCKER_BUILDKIT=0`; image is `amd64` |
| cli | inspect_ps_labels | PASS | rerun after a harness fix |
| cli | restart_kill | PASS | |
| cli | wait | PASS | |
| cli | stats | PASS | |
| cli | network_dns | FAIL | F-dns-forwarder-arm64 |
| cli | buildx_default | FAIL | F-spike-buildx |
| cli | network_container_mode | FAIL | F-spike-container-mode (times out; the harness kills it) |
| cli | run_start_fails | FAIL | F-start-fail-hang (arm64-only image: start fails correctly, `docker run` hangs) |
| cli | top | FAIL | not implemented (B3) |
| cli | pause | FAIL | not supported (B3, Q5) |
| cli | commit | FAIL | not implemented (B3, F-container-commit) |
| cli | rename | FAIL | only never-started containers |
| cli | static_ip | FAIL | F-static-ip (B5) |
| compose | web_db | FAIL | F-dns-forwarder-arm64 (`web` cannot reach `db`) |
| compose | build_depends | FAIL | F-dns-forwarder-arm64 (`bad address 'app:8000'`) |
| compose | restart_service | FAIL | F-dns-forwarder-arm64 |
| testcontainers-go | generic_port | PASS | |
| testcontainers-go | exec_logs_copy | PASS | |
| testcontainers-go | postgres_module | PASS | |
| testcontainers-go | network_alias | FAIL | F-dns-forwarder-arm64 |

The Compose scenarios also exercise healthchecks, `depends_on`, named volumes, published
ports, `build` and `down -v`. Those parts worked (the healthy `db`, the built image, the
removed volume); only name resolution failed.

## Apple silicon

Not run (Q8).
