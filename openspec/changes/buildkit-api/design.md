  `docker buildx du`, `prune` and `history` reach the same buildkitd. For `--add-host
  x:host-gateway`, buildx reads moby's `host-gateway-ip` worker label, which buildkitd lacks:
  socktainer adds it to `ListWorkers` with the builder VM's network gateway, the address
  `docker run` gives `host-gateway`.
- **K6a — Wire handling without gRPC libraries.** The proxy uses swift-nio-http2 (already in the
  graph through Vapor; now a direct dependency) for HTTP/2 on both sides. The few protobuf fields
  it touches (`SolveRequest` exporters, `SolveResponse.ExporterResponse`, `BytesMessage`,
  `ReadContentRequest`/`Response`) are read and written by hand at the wire level, every other
  field copied byte for byte; no generated code, no grpc-swift, no SwiftProtobuf.
- **K6b — Builder failures.** As the 101 comes before the builder is up, buildx no longer falls
  back to a docker-container builder when the builder VM cannot start: every call then fails with
  status 14 `socktainer: cannot reach BuildKit in the builder VM (…); use DOCKER_BUILDKIT=0 …`.
- **K6c — Lifetimes.** One `dial-stdio` per client connection (`/grpc`) or session, closed with
  it: closing its stdin ends the process, and socktainer kills it after 10 s otherwise. A client
  reset of a stream resets the call at buildkitd; a closed client connection closes buildkitd's
  side, which cancels its calls. If socktainer exits, the pipes close and `dial-stdio` exits. The
  import writes blobs straight to a temporary OCI layout, tars it and removes both on every path.