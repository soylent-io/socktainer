## Decisions

- **M1 — Remove on failed start in `/start`.** `docker run` parks its attach, then calls
  `/start`, which boots the container with the parked pipes; every start failure reaches the
  `/start` handler, so the removal lives there, with the same cleanup as an exit (`destroy`).
- **M2 — `top` in the guest.** moby runs `ps` on the host and keeps the container's PIDs; here
  the processes live in the VM. `sh -c 'echo $$; exec ps "$@"'` reports the `ps` PID so its own
  row is dropped; `ps_args` are positional parameters, never shell text. Images without
  `/bin/sh` or `ps` get a 500 with the error, as moby does when `ps` fails.
- **M3 — No rename of a container that ran.** container has no rename; a container's id is its
  name, baked into its runtime helper, bundle and network lease. Rebuilding a stopped one under
  the new name with its rootfs carried over (`rootFsOverride`) was built and reviewed, then
  dropped: delete and create are two calls with no transaction, so a crash or a concurrent
  `docker create` between them loses or corrupts data, and the restore path can fail the same
  way. Compose's recreate renames its never-started replacement, which works today. A real
  rename needs container to separate a container's name from its id (later, with B9).
- **M4 — buildx stays client-side.** Docker CLI 29 always uses buildx on a non-Windows daemon;
  buildx picks the `docker` driver only when `/grpc` is served, else `docker-container`, which
  loads results only with `default-load=true`. Serving BuildKit's gRPC with the daemon's image
  exporter is a project of its own. Workaround: `docker buildx create --name socktainer
  --driver docker-container --driver-opt default-load=true --use`, or `--load`.
