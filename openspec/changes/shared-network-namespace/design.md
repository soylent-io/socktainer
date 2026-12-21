## Decisions

- **P1 — Net only first.** Every container in a VM already shares the VM's network namespace
  (vminitd never unshares it), so `container:X` needs no namespace work, only a second
  container in X's VM.
- **P2 — Lifetime follows Docker.** Y's exit leaves X running; stopping or removing X stops Y
  (in Docker Y loses its network); X cannot be removed without force while Y exists.
- **P3 — API shape is the fork's (Q4).** socktainer needs: create Y naming X, then the usual
  start/stop/kill/wait/exec/logs/stats/delete by Y's id.
- **P4 — container 1.7.1-multiarch.8 API.** `ContainerConfiguration.networkContainer = <pod id>`,
  no networks of its own; create checks the pod exists, bootstrap that it runs (`invalidState`
  "must be running to share its network"); the guest's calls go to the pod's runtime helper.
  The pod can't be deleted while guests exist (`invalidState`), nor paused or have its memory
  changed while active guests do (`unsupported`); a guest can't be paused. An `--rm` pod stays
  until its last guest is removed. A guest with empty nameservers gets the pod's.
- **P5 — socktainer mapping.**
  - Create: moby's `validateNetContainerMode` conflicts (hostname, links, dns, extra hosts, port
    publishing, exposed ports) are 400s with moby's texts; `container`/`container:` is moby's
    "invalid container format". EndpointsConfig and the container-wide MacAddress are ignored,
    as moby does for container mode. X is resolved by name, Docker id or prefix; X joining Z
    means Z (container allows no chains, moby shares Z's namespace too). A missing X fails
    create with moby's start-time 500 "joining network namespace of container: No such
    container: X" (moby validates only at start; a 404 would make `docker run` pull). The
    guest takes X's DNS configuration and mounts X's generated /etc/hosts (moby shares
    X's resolv.conf and hosts). Label
    `socktainer.network-mode` keeps X's Docker id.
  - Start/restart: X gone is moby's 500, X not running moby's 409 "cannot join network
    namespace of a non running container: container X is <state>"; a paused X is refused too
    (container needs it running).
  - Inspect/list/df: `HostConfig.NetworkMode` `container:<id>`, no networks or ports,
    `Config.Hostname` is X's.
  - Pause of a guest, or of X with active guests: 409 "cannot pause container <id>: <why>".
    Memory update of X with active guests: 409 (B6). `docker rm [-f] X` with guests: 409
    (moby would remove X); `-f` of a running X checks first, so nothing is stopped. Prune
    removes guests first.
    `docker network connect` of a running guest: moby's 400 ErrConflictSharedNetwork.
  - A bootstrap container refused for a stopped X that runs again by the re-check is moby's
    409 "Container X is restarting". A guest's restart policy waits up to 60s for X to run
    again (X's VM takes its guests down; in moby they stay up).
  - `docker cp` into X before its first start, and rename of X, rebuild X, which container
    refuses while guests exist: socktainer deletes the guests (they never ran either) and
    creates them again in the rebuilt X, keeping their Docker ids. A wait on one keeps waiting
    meanwhile. Rebuilding the last guest of an `--rm` X, stopped or not, since it may exit meanwhile (`docker cp`, rename) is a 409:
    container would remove X with it. Removing X or a guest while it is rebuilt is a 409; open:
    a concurrent start of X then is not held off. A failed rebuild puts X and its guests back; open: a
    guest that can't be created again is only logged (no `destroy`, its state stays).
  - Open: an `--rm` X that ran, was kept for its guests and then left in place, is not cleaned
    up when container removes it with its last guest (its exit observer gave the mark back);
    a new container that takes the name of a reaped one and its address within the cleanup
    window keeps the old one's connect aliases.
  - Removing the last guest of a never-started `--rm` X: container removes X with it (moby
    keeps X), also when it is an `--rm` guest that failed to start; socktainer then runs X's
    `--rm` cleanup (after a socktainer restart too, from the recorded create option). Open: prune (no events there), and a
    socktainer restart while a kept `--rm` X waits for container (the wait is in memory).
  - Restart recovery starts pods before guests.
  - An `--rm` X that container keeps for its guests is cleaned up (volumes, `destroy`) only
    once container removes it; if X runs again meanwhile, its mark is kept for its next exit.
    Until then `docker run --rm X` waits on `condition=removed` (Docker removes X at once).
  - Inspect reports `HostConfig.NetworkMode` only for a guest (it was null before).
