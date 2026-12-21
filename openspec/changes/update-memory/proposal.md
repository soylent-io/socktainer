## Why

Block B6 of `openspec/reference/docker-engine/README.md`, its `docker update --memory` part.
socktainer answers `docker update --memory` with 400 today: VM memory is fixed at create
(F-no-balloon). container 1.7.1-multiarch.8 has `ContainerClient.setMemory(id:bytes:)`: it sets a
running container's cgroup `memory.max` and the VM balloon target (containerization
0.60.0-multiarch.7), up to the memory the container started with, until it stops, and rolls
both back if either fails.

## What Changes

- container, containerization (forks, done): `setMemory` and the balloon device.
- socktainer: pins container 1.7.1-multiarch.8 and containerization 0.60.0-multiarch.7;
  `POST /containers/{id}/update` applies `Memory` to a running container through `setMemory`;
  inspect reports the new limit in `HostConfig.Memory`. Not offered upstream until apple/container
  has `setMemory`.
- Not in this change: idle reclaim (Q6). On the Intel Mac the balloon lowers the guest's memory
  and the cgroup limit, not the host footprint of the VM.

## Capabilities

### Modified Capabilities

- `docker-engine`: memory limit of a running container.

## Impact

- socktainer pins; update route, inspect.
