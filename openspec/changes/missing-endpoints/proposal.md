## Why

Block B3 of `openspec/reference/docker-engine/README.md`: endpoints real clients hit that the
forks can back, ranked by B2's run (`parity.md`). `commit` landed separately (socktainer#574).

## What Changes

- socktainer: an `AutoRemove` container whose start failed is removed, as Docker does, so
  `docker run --rm` no longer hangs (F-start-fail-hang). Arch-neutral; upstream PR.
- socktainer: `GET /containers/{id}/top` runs `ps` in the guest. Upstream PR.
- socktainer: `docker rename` of a stopped container that ran keeps its filesystem (the rootfs
  is cloned into the new bundle and passed as `rootFsOverride`). Upstream PR. A running
  container still cannot be renamed: container identifies a container by its name (M3).
- container, containerization (forks, the "apple container" session): VM pause and resume
  through the apiserver; socktainer `pause`/`unpause` and `State.Paused` on top (F-vm-pause, Q5).
- `docker build` through buildx: no daemon-only fix (M4); documented workaround.

## Capabilities

### Modified Capabilities

- `docker-engine`: `run --rm` after a failed start, `top`, `rename`, `pause`/`unpause`.

## Impact

- socktainer routes and tests; container and containerization fork releases for pause.
