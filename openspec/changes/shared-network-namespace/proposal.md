## Why

Block B4 of `openspec/reference/docker-engine/README.md`. `--network container:X` and Compose
`network_mode: service:X` are passed to container as a network name and fail
(F-spike-container-mode). Each Docker container is one VM (D-vm-per-container), so sharing a
network namespace means running a second container in X's VM (F-linuxpod).

## What Changes

- containerization, container (forks, the "apple container" session): a container that runs
  in another container's VM, with its own rootfs, process and mounts and the host's network
  namespace (Q4: the API shape).
- socktainer: `NetworkMode: container:X` (Compose sends the resolved container) resolves X and
  creates the container in X's VM; published ports, `--hostname`, `--dns` and network
  attachments are rejected as Docker rejects them; inspect reports `NetworkMode: container:<id>`.
- Net only. `--pid container:X` and `--ipc container:X` need the pod's namespaces decided at
  X's creation; later.

## Capabilities

### Modified Capabilities

- `docker-engine`: shared network namespace.

## Impact

- The largest block: container's runtime helper serves more than one container.
