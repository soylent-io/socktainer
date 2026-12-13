## Decisions

- **M1 — Remove on failed start in `/start`.** `docker run` parks its attach, then calls
  `/start`, which boots the container with the parked pipes; every start failure reaches the
  `/start` handler, so the removal lives there, with the same cleanup as an exit (`destroy`).
- **M2 — `top` in the guest.** moby runs `ps` on the host and keeps the container's PIDs; here
  the processes live in the VM. `sh -c 'echo $$; exec ps "$@"'` reports the `ps` PID so its own
  row is dropped; `ps_args` are positional parameters, never shell text. Images without
  `/bin/sh` or `ps` get a 500 with the error, as moby does when `ps` fails.
- **M3 — Rename by rebuild, stopped only.** container has no rename, and a running container's
  id is baked into its runtime helper, bundle and network lease. A stopped one is rebuilt
  under the new name; its `rootfs.ext4` is cloned (APFS) into the new bundle first. Compose's
  recreate renames the stopped old container, so it is covered; `docker rename` of a running
  container stays a 409.
- **M4 — buildx stays client-side.** Docker CLI 29 always uses buildx on a non-Windows daemon;
  buildx picks the `docker` driver only when `/grpc` is served, else `docker-container`, which
  loads results only with `default-load=true`. Serving BuildKit's gRPC with the daemon's image
  exporter is a project of its own. Workaround: `docker buildx create --name socktainer
  --driver docker-container --driver-opt default-load=true --use`, or `--load`.
