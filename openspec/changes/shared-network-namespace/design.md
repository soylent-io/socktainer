    guest takes X's DNS configuration and mounts X's generated /etc/hosts (moby shares
    X's resolv.conf and hosts). Label
    `socktainer.network-mode` keeps X's Docker id.
    (moby would remove X); `-f` of a running X checks first, so nothing is stopped. Prune
    removes guests first.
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
