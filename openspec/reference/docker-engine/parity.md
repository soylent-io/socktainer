# Client parity

What real Docker clients do against socktainer, from `scripts/conformance/run.sh`. One row per
scenario; the cause names a finding. Extends upstream socktainer #14 (endpoint list) with
client results.

## Intel Mac, 2026-12-20 (B10)

`feat/buildkit-api` on container 1.7.1-multiarch.8, CLI suite: 28 pass, 1 fail.
`buildx_default` now passes (buildx's `docker` driver, F-buildkit-docker-driver); the failure is
the known gap `rename` (M3).

## Intel Mac, 2026-12-15 (B3, B5)

`feat/pause-static-ip` on container 1.7.1-multiarch.6, CLI suite: 26 pass, 3 fail.
`pause` and `static_ip` now pass; the failures are the known gaps `buildx_default`,
`network_container_mode` (B4, socktainer side not yet done) and `rename` (M3).

## Intel Mac, 2026-12-13 (B3)

Same setup on `apple-container` with the B3 `--rm` fix and `top`: 31 pass, 5 fail.
`run_start_fails` and `top` now pass; the five failures are the known gaps `buildx_default`,
`network_container_mode` (B4), `pause` (B3 forks), `rename` (M3) and `static_ip` (B5).

## Intel Mac, 2026-12-11

socktainer `engine-spike` (debug, with B2a: dns-forwarder 0.2.0-multiarch.1) on container
1.7.1-multiarch.3 and containerization 0.60.0-multiarch.2; MacBookPro16,2, macOS 26.7.3; docker CLI 29.8.2, Compose
v5.5.0, testcontainers-go v0.45.0.

Totals: 28 pass, 8 fail of 36 scenarios. One failure is F-start-fail-hang, seven are known gaps.
Before B2a (2026-12-10) five more failed on F-dns-forwarder-arm64.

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
| cli | inspect_ps_labels | PASS | |
| cli | restart_kill | PASS | |
| cli | wait | PASS | |
| cli | stats | PASS | |
| cli | network_dns | PASS | B2a |
| cli | buildx_default | PASS | B10, F-buildkit-docker-driver |
| cli | network_container_mode | FAIL | F-spike-container-mode (times out; the harness kills it) |
| cli | run_start_fails | FAIL | F-start-fail-hang (arm64-only image: start fails correctly, `docker run` hangs) |
| cli | top | FAIL | not implemented (B3) |
| cli | pause | PASS | B3, container 1.7.1-multiarch.6 |
| cli | commit | FAIL | not implemented (B3, F-container-commit) |
| cli | rename | FAIL | only never-started containers |
| cli | static_ip | PASS | B5, container 1.7.1-multiarch.6 |
| compose | web_db | PASS | B2a |
| compose | build_depends | PASS | B2a |
| compose | restart_service | PASS | B2a |
| testcontainers-go | generic_port | PASS | |
| testcontainers-go | exec_logs_copy | PASS | |
| testcontainers-go | postgres_module | PASS | |
| testcontainers-go | network_alias | PASS | B2a |

The Compose scenarios also exercise healthchecks, `depends_on`, named volumes, published
ports, `build` and `down -v`.

## Apple silicon

Not run: skipped (Q8).
