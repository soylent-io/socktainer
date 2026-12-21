## Why

Block B10 of `openspec/reference/docker-engine/README.md`. Docker CLI 29 always runs `docker build`
through buildx on a Linux daemon. buildx picks its `docker` driver only if `/grpc` answers an h2c
hijack; socktainer has no `/grpc` and no `/session`, so buildx boots `moby/buildkit` through
socktainer (docker-container driver) and leaves the result in that builder's cache: `docker build
-t x .` makes no image `x` (F-spike-buildx, `cli:buildx_default`). The workarounds (`--load`,
`DOCKER_BUILDKIT=0`, `default-load=true`) stay as fallbacks.

## What Changes

- socktainer serves `/grpc` (BuildKit's control API) and `/session` (the build session) from the
  BuildKit daemon in container's builder VM, the one `/build` and `docker builder prune` already
  use. buildx then picks its `docker` driver, as against dockerd.
- The `moby` exporter (dockerd's image store) that buildx asks for becomes BuildKit's `image`
  exporter; socktainer copies the result into container's image store before the build returns,
  so `docker build -t x .` leaves `x` for `docker run x`.
- Other outputs, `--push`, cache import and export, multi-platform and attestations go to
  BuildKit unchanged.
- Arch-neutral; offered upstream with B9.

## Capabilities

### Modified Capabilities

- `docker-engine`: `docker build` through buildx's default builder.

## Impact

- socktainer: new `/grpc` and `/session` routes, an HTTP/2 proxy, an image import from BuildKit's
  content store. No fork change.
