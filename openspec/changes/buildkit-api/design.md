## Context

buildx v0.37.1 `driver/docker`: `Priority` dials `/grpc` with `Upgrade: h2c` and takes the
driver if the hijack succeeds; `Dial` uses the same hijack for BuildKit's control API, and the
client's session goes over a second hijack of `/session` (`WithSessionDialer`). `Features` asks
`ListWorkers`: a worker label `org.mobyproject.buildkit.worker.snapshotter` turns on the OCI and
docker exporters, cache export, multi-platform, direct push and image digests. `build/opt.go`
sends no output as `image`, `--load` and `type=docker` without `dest` as `image` too (the daemon
has no `driver-type io.containerd.snapshotter.v1` in `/info`), and renames `image` to `moby`.

moby v28.5.2: `api/server/router/grpc` answers 101 and serves BuildKit's gRPC server over the
hijacked connection (h2c); `api/server/router/session` hands the hijack to BuildKit's session
manager (`HandleHTTPRequest`: `X-Docker-Expose-Session-*` headers, h2c, the daemon is the gRPC
client of the session). The `moby` exporter writes into dockerd's image store; BuildKit itself has
no such exporter.

BuildKit v0.34.1: `Control.Session` takes the same session as a `BytesMessage` stream with the
headers as lowercased metadata (`session/grpchijack`). `Controller.Register` serves containerd's
`Content` service read-only on the control socket, over the worker's content store with the build
history namespace as fallback. There is no leases service on the control socket.

What an exported image's blobs are read from after `Solve` returned, when the export's own lease
is gone:

- A layer: its cache record's lease holds the blob (`cache/manager.go` `GetByBlob`,
  `cache/blobs.go` `setBlob`) for as long as the record is in the build cache, that is until
  buildkitd's GC policy or a prune drops it.
- The manifest and config: the build history's lease (`solver/llbsolver/history`), which leaves
  the layers out (`detectSkipLayers`).

A pulled image's layers are lazy: `GetByBlob` records them without their content, which is
downloaded only when something mounts the ref (`cache/refs.go` `Extract`, `unlazy`): a `RUN`, a
`COPY`. The `image` exporter writes a manifest that names them and, with the OCI worker, leaves
them lazy: it fetches them only when it stores the image (`exporter/containerimage/export.go`,
`e.opt.Images != nil && e.store`), and that worker's image store is nil
(`worker/runc/runc.go`). So `store`, `unpack` and the dangling names have no effect there, no
image records exist, and `Content.Read` of a lazy layer answers NotFound (K4a).

container's builder VM (`buildkit`, container-builder-shim 0.13.3-multiarch.1 on moby/buildkit
v0.34.1) runs buildkitd on `unix:///run/buildkit/buildkitd.sock` with the OCI worker, snapshotter
`overlayfs`, platform `linux/amd64` on the Intel Mac, and ships `buildctl` with `dial-stdio`
[v: `container exec buildkit buildctl debug workers -v`].

## Decisions

- **K1 — The builder VM's buildkitd.** `/grpc` and `/session` go to the buildkitd that `/build`,
  `docker builder prune` and `docker system df` already use: one cache, no second VM. socktainer
  starts the builder as `/build` does. Each hijacked connection runs `buildctl --addr
  unix:///run/buildkit/buildkitd.sock dial-stdio` in the builder (exec, `StdioPipes`) and speaks
  to its stdin and stdout; the process ends when either side closes. Rejected: a buildkitd
  container of socktainer's own (another 2 GiB VM and image, a cache `docker builder prune`
  misses; it is what buildx's fallback already does), and a vsock dial (buildkitd listens on a
  unix socket only; a TCP or vsock listener is a shim change).
- **K2 — `/grpc`: an HTTP/2 proxy.** socktainer answers 101 `Upgrade: h2c` at once, so buildx's
  probe needs no builder; it serves HTTP/2 on the hijacked connection, opens HTTP/2 to buildkitd
  over `dial-stdio` on the first stream, and forwards each stream's headers, data and trailers
  both ways. A raw byte splice would be simpler but cannot change `Solve`, and BuildKit rejects
  the `moby` exporter. Only `Control/Solve`, `Control/ListWorkers` (K6) and, for a build
  whose image is imported, the gateway's `LLBBridge/Return` (K4a) are read; any other method,
  including ones added later, passes unchanged.
- **K3 — `moby` becomes `image`.** In `SolveRequest`, each exporter of type `moby` (in
  `Exporters`, and `ExporterDeprecated`) becomes `image`; its attrs stay (`name`, `push`,
  `registry.insecure`, annotations).
  Unknown protobuf fields are kept as they are. `local`, `tar`, `oci`, `docker` with a
  destination, and `cacheonly` are not touched.
- **K4 — Import before `Solve` returns.** If K3 rewrote an exporter and `Solve` succeeds,
  socktainer holds the response, reads `containerimage.descriptor` from its exporter response,
  fetches the descriptor's tree (index, manifests, configs, layers) with `Content.Read` over a
  `dial-stdio` connection, writes an OCI layout tar and loads it into container's image store
  (`ClientImage.load`). Each `name` (normalized) tags the image; with no `name` it is stored as
  `untagged@<digest>`, as `/build` does. Then each platform but `unknown/unknown` is unpacked,
  the image events are sent, and the response goes to buildx. A failed import answers `Solve` with
  gRPC status 13 `socktainer: importing the image failed: …`. Rejected: a push to a registry run
  by socktainer (needs a listener the VM can reach) and an `oci` exporter to the session (the
  client registers no file target for it).
- **K4a — Lazy base layers are fetched at `Return`.** buildx runs the frontend through BuildKit's
  gateway (`client.Build`): its `Control/Solve` has no frontend and waits until
  `LLBBridge/Return` hands over the result refs, one per platform. For a build K3 rewrote,
  socktainer holds `Return`, calls `LLBBridge/Evaluate` and then `StatFile` on `.` for each ref
  with the build's id (`buildkit-controlapi-buildid`), then forwards it. The refs are lazy:
  `Evaluate` builds one, so all are called at once, as buildkitd evaluates them after `Return`.
  `StatFile` mounts the ref with the build's session group, so buildkitd downloads and unpacks
  its lazy layers with the client's credentials, shown in the build's progress; a merge ref
  (`COPY --link`) mounts all it merges. buildx itself falls back to this call to evaluate a ref.
  A ref already unpacked is only mounted. A client that cancels resets `Return`, and socktainer
  the open calls. If a ref fails to build, the other calls are reset and `Return` goes out at
  once: buildkitd has memoized the error (`solver/llbsolver/result.go`) and fails with it. A
  failed mount does not reset them: a call that is a step's only waiter stops the step when reset
  (`util/flightcontrol`), and `Return` would start it over. The mounts themselves are serial
  (`mountsMu`). A failed fetch does not fail the build: the import then finds the layer missing,
  and its error carries the reason. Not handled: a client that puts the frontend in
  `Control/Solve` itself (buildctl; not buildx or Compose) never calls `Return`. Rejected: a
  second `Solve` once a read answers NotFound. Copied from the first it has no frontend and would
  wait for a `Return` that never comes; rebuilt from the gateway's calls it could run steps
  again, shows no progress, and needs an exporter that fails at the client's session, where a
  wrong exporter index would write into another output's file. Also rejected: forced compression
  (new digests) and fetching from the registry in socktainer (no client credentials).
- **K5 — `/session`.** socktainer answers 101 `Upgrade: h2c`, opens `Control/Session` on a new
  `dial-stdio` connection with the request's `X-Docker-Expose-Session-*` headers as lowercased
  metadata, and copies bytes both ways as `BytesMessage`s. Either side ending closes both.
- **K6 — Outputs and flags.**

  | buildx | Exporter at buildkitd | Result |
  |---|---|---|
  | no output, `--load`, `-o type=docker`, `-o type=image` | `image` | image in socktainer's store (K4) |
  | `--push`, `-o type=registry`, `type=image,push=true` | `image`, `push=true` | pushed from the builder VM with the client's credentials (session), and imported as by moby |
  | `-o type=local/tar/oci/docker,dest=…` | unchanged | files to the client through the session |
  | `--platform a,b` | unchanged | one index with every platform; `RUN` for a foreign arch is emulated in the builder VM (QEMU on Intel, Rosetta for amd64 on Apple silicon), as `container build` |
  | `--cache-to`, `--cache-from` | unchanged | BuildKit's cache backends (`inline`, `local`, `registry`, `gha`) |
  | attestations (`--provenance`, `--sbom`) | unchanged | attestation manifests in the imported index |

  `docker buildx du`, `prune` and `history` reach the same buildkitd. For `--add-host
  x:host-gateway`, buildx reads moby's `host-gateway-ip` worker label, which buildkitd lacks:
  socktainer adds it to `ListWorkers` with the builder VM's network gateway, the address
  `docker run` gives `host-gateway`.
- **K6a — Wire handling without gRPC libraries.** The proxy uses swift-nio-http2 (already in the
  graph through Vapor; now a direct dependency) for HTTP/2 on both sides. The few protobuf fields
  it touches (`SolveRequest` ref and exporters, `SolveResponse.ExporterResponse`, `ReturnRequest`
  refs, `StatFileRequest`, `BytesMessage`, `ReadContentRequest`/`Response`) are read and written
  by hand at the wire level, every other field copied byte for byte; no generated code, no grpc-swift, no SwiftProtobuf.
- **K6b — Builder failures.** As the 101 comes before the builder is up, buildx no longer falls
  back to a docker-container builder when the builder VM cannot start: every call then fails with
  status 14 `socktainer: cannot reach BuildKit in the builder VM (…); use DOCKER_BUILDKIT=0 …`.
- **K6c — Lifetimes.** One `dial-stdio` per client connection (`/grpc`) or session, closed with
  it: closing its stdin ends the process, and socktainer kills it after 10 s otherwise. A client
  reset of a stream resets the call at buildkitd; a closed client connection closes buildkitd's
  side, which cancels its calls. If socktainer exits, the pipes close and `dial-stdio` exits. The
  import writes blobs straight to a temporary OCI layout, tars it and removes both on every path.
- **K7 — Fallbacks stay.** `DOCKER_BUILDKIT=0` still uses `/build`; `--builder` with the
  docker-container driver still runs its own buildkitd; `--load` and `default-load=true` keep
  working, now through K4.

## Risks

- Import holds the build until the image is copied: buildx shows the export step done and waits.
  Large images travel over `dial-stdio`; measured in task 3.
- Nothing pins an exported image's layers but the build cache: a prune or buildkitd's GC between
  `Solve` and the import drops them, and the import fails with NotFound. The next build fetches
  them again.
