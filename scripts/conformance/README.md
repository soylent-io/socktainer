# Conformance scenarios

Real Docker clients against a Docker API socket: the docker CLI, Docker Compose and
Testcontainers for Go.

```sh
# socktainer running on ~/.socktainer/container.sock
scripts/conformance/run.sh                    # all suites
scripts/conformance/run.sh cli compose        # some suites
scripts/conformance/run.sh cli:run_arch       # one scenario
scripts/conformance/run.sh -o /tmp/ct cli     # results in /tmp/ct
DOCKER_HOST=unix:///var/run/docker.sock scripts/conformance/run.sh   # another engine
```

Results go to `results.tsv` and `results.md` in the output directory, with one log per
scenario.

Needs `docker` with the Compose plugin, `jq`, `curl` and GNU `timeout`; the Testcontainers
suite needs Go (set `CT_GO_BUILD="acola acola-builder --"` to cross-build its test binary on
another host).

A suite is `<suite>.sh` with `scenario_<name>` functions: return 0 to pass, 77 to skip,
anything else to fail. Scenarios name what they create `sct-*` or label it
`io.socktainer.conformance=1`, and cleanup after each scenario removes only those, so the
suites are safe on a Mac with other containers. Unlike the CI integration job, nothing
prunes images or volumes it did not create.
