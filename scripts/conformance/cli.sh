#!/bin/bash
# docker CLI scenarios. The ci_* ones follow the integration job of
# .github/workflows/pr-check.yaml, with global prunes replaced by removal of
# what the scenario created.

HELLO=quay.io/podman/hello
ALPINE=alpine:3.20
# Alpine's busybox has no httpd.
BUSYBOX=busybox:1.37

host_arch() {
    case $(uname -m) in
    arm64) echo aarch64 ;;
    *) uname -m ;;
    esac
}

scenario_ci_version() {
    local v
    v=$(docker version) || return 1
    grep -q socktainer <<<"$v" || fail "no socktainer component" || return 1
    grep -q '1.32' <<<"$v" || fail "no min API 1.32" || return 1
    grep -q '1.51' <<<"$v" || fail "no API 1.51"
}

scenario_ci_images() {
    local id
    docker image pull "$HELLO" || return 1
    docker image ls | grep >/dev/null 'podman/hello' || fail "hello not listed" || return 1
    docker image pull httpd:latest || return 1
    id=$(docker image inspect httpd | jq -r '.[0].Id')
    expect_match '^sha256:' "$id" "image id" || return 1
    docker pull "$HELLO@sha256:41316c18917a27a359ee3191fd8f43559d30592f82a144bbc59d9d44790f6e7a" || return 1
    docker image tag httpd "${CT_PREFIX}test" || return 1
    docker image inspect "${CT_PREFIX}test" >/dev/null || return 1
    docker image rm "${CT_PREFIX}test" || return 1
    expect_fail docker image inspect "${CT_PREFIX}test"
}

scenario_ci_load() {
    local dir
    dir=$(mktemp -d)
    "$CT_HERE/../craft-oci-fixtures.sh" "$dir" || return 1
    docker load -i "$dir/baseline.tar" || return 1
    docker image ls | grep >/dev/null crafted-baseline || fail "baseline not loaded" || return 1
    docker load -i "$dir/sparse.tar" || return 1
    docker image ls | grep >/dev/null crafted-sparse || fail "sparse not loaded" || return 1
    docker load -i "$dir/multi-tag.tar" || return 1
    docker image ls | grep >/dev/null crafted-one || fail "crafted-one not loaded" || return 1
    docker image ls | grep >/dev/null crafted-two || fail "crafted-two not loaded" || return 1
    docker save crafted-baseline:latest -o "$dir/roundtrip.tar" || return 1
    docker rmi crafted-baseline:latest crafted-sparse:latest crafted-one:latest crafted-two:latest || return 1
    docker load -i "$dir/roundtrip.tar" || return 1
    docker image ls | grep >/dev/null crafted-baseline || fail "roundtrip not loaded" || return 1
    docker rmi crafted-baseline:latest
    rm -rf "$dir"
}

scenario_ci_image_by_id() {
    local id ls_id out
    docker pull "$HELLO" || return 1
    id=$(docker image inspect "$HELLO" -f '{{.Id}}') || return 1
    docker image inspect "$id" >/dev/null || return 1
    ls_id=$(docker image ls --no-trunc --format '{{.ID}} {{.Repository}}' | awk '/podman\/hello/{print $1; exit}')
    docker image inspect "$ls_id" >/dev/null || return 1
    docker image inspect "${ls_id#sha256:}" >/dev/null || return 1
    docker image inspect "$(echo "${ls_id#sha256:}" | cut -c1-12)" >/dev/null || return 1
    docker history "$id" >/dev/null || return 1
    docker tag "$id" "${CT_PREFIX}hello-by-id:test" || return 1
    out=$(docker rmi "$id" 2>&1)
    grep 'must be forced' <<<"$out" >/dev/null || fail "rmi by shared id not refused: $out" || return 1
    docker rmi "${CT_PREFIX}hello-by-id:test" || return 1
    out=$(docker image inspect deadbeefdead 2>&1)
    grep 'No such image: deadbeefdead' <<<"$out" >/dev/null || fail "unknown id wording: $out"
}

scenario_ci_networks() {
    local id
    docker network ls | grep >/dev/null default || fail "no default network" || return 1
    id=$(docker network inspect default | jq -r '.[].Id')
    expect_eq default "$id" "default network id" || return 1
    for n in test1 test2 foo; do docker network create "${CT_PREFIX}$n" || return 1; done
    docker network rm "${CT_PREFIX}foo" || return 1
    docker network prune --filter "name=${CT_PREFIX}test" --force || return 1
    docker network ls --format '{{.Name}}' | grep >/dev/null "^${CT_PREFIX}test" && { fail "prune by name left networks"; return 1; }
    docker network create "${CT_PREFIX}bar" --label 'test=true' || return 1
    expect_eq true "$(docker network inspect "${CT_PREFIX}bar" | jq -r '.[0].Labels.test // empty')" "network label"
}

scenario_ci_volumes() {
    local l="$CT_LABEL"
    docker volume create --label "$l" >/dev/null || return 1
    docker volume create "${CT_PREFIX}test" || return 1
    docker volume create "${CT_PREFIX}foo" --label "$l" --label 'sct.test=false' || return 1
    docker volume create "${CT_PREFIX}bar" --label "$l" --label 'sct.test=true' || return 1
    expect_eq 2 "$(docker volume ls -q --filter 'label=sct.test' | wc -l | xargs)" "label filter" || return 1
    expect_eq 1 "$(docker volume ls -q --filter 'label=sct.test=true' | wc -l | xargs)" "label=value filter" || return 1
    docker volume inspect "${CT_PREFIX}test" >/dev/null || return 1
    docker volume rm "${CT_PREFIX}test" || return 1
    # Since API 1.42 prune removes only anonymous volumes unless --all.
    docker volume prune --force --filter 'label=sct.test=true' || return 1
    expect_eq 2 "$(docker volume ls -q --filter 'label=sct.test' | wc -l | xargs)" "named volumes kept by prune" || return 1
    docker volume prune --force --all --filter 'label=sct.test=true' || return 1
    expect_eq 1 "$(docker volume ls -q --filter 'label=sct.test' | wc -l | xargs)" "after prune"
}

scenario_run_arch() {
    local out
    out=$(docker run --rm "$ALPINE" uname -m) || return 1
    expect_eq "$(host_arch)" "$out" "uname -m"
}

scenario_run_exit_code() {
    docker run --rm "$ALPINE" sh -c 'exit 3'
    expect_eq 3 "$?" "exit code"
}

scenario_run_env_stdin() {
    local out
    out=$(echo hi | docker run --rm -i -e FOO=bar "$ALPINE" sh -c 'read x; echo "$FOO $x"') || return 1
    expect_eq "bar hi" "$out" "env and stdin"
}

scenario_exec_logs() {
    local c="${CT_PREFIX}exec"
    docker run -d --name "$c" "$ALPINE" sh -c 'echo started; while true; do sleep 1; done' || return 1
    retry 30 sh -c "docker logs $c | grep >/dev/null started" || return 1
    expect_eq "inside" "$(docker exec "$c" echo inside)" "exec output" || return 1
    docker exec "$c" sh -c 'exit 4'
    expect_eq 4 "$?" "exec exit code" || return 1
    docker exec -e X=1 -w /tmp "$c" sh -c 'test "$X" = 1 && test "$PWD" = /tmp' || fail "exec env/workdir" || return 1
    docker stop -t 1 "$c" || return 1
    expect_eq exited "$(docker inspect -f '{{.State.Status}}' "$c")" "state after stop" || return 1
    docker rm "$c" || return 1
    expect_fail docker inspect "$c"
}

scenario_logs_follow() {
    local c="${CT_PREFIX}logs" out
    docker run -d --name "$c" "$ALPINE" sh -c 'for i in 1 2 3; do echo line$i; sleep 1; done' || return 1
    out=$(timeout 30 docker logs -f "$c") || return 1
    expect_eq "line1 line2 line3" "$(paste -sd" " - <<<"$out")" "followed logs"
}

scenario_cp() {
    local c="${CT_PREFIX}cp" dir
    dir=$(mktemp -d)
    echo "from host" >"$dir/in.txt"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker cp "$dir/in.txt" "$c:/tmp/in.txt" || return 1
    expect_eq "from host" "$(docker exec "$c" cat /tmp/in.txt)" "cp in" || return 1
    docker exec "$c" sh -c 'echo from container > /tmp/out.txt' || return 1
    docker cp "$c:/tmp/out.txt" "$dir/out.txt" || return 1
    expect_eq "from container" "$(cat "$dir/out.txt")" "cp out"
    rm -rf "$dir"
}

scenario_port_publish() {
    local c="${CT_PREFIX}port"
    docker run -d --name "$c" -p 18080:80 "$BUSYBOX" \
        sh -c 'mkdir -p /w && echo ok > /w/index.html && httpd -f -p 80 -h /w' || return 1
    retry 30 curl -sf http://127.0.0.1:18080/ || return 1
    expect_eq ok "$(curl -sf http://127.0.0.1:18080/)" "published port"
}

scenario_volume_mount() {
    local v="${CT_PREFIX}data"
    docker volume create "$v" || return 1
    docker run --rm -v "$v:/data" "$ALPINE" sh -c 'echo persisted > /data/f' || return 1
    expect_eq persisted "$(docker run --rm -v "$v:/data" "$ALPINE" cat /data/f)" "named volume"
}

scenario_bind_mount() {
    local dir
    dir=$(mktemp -d)
    echo bound >"$dir/f"
    expect_eq bound "$(docker run --rm -v "$dir:/m" "$ALPINE" cat /m/f)" "bind mount"
    rm -rf "$dir"
}

scenario_network_dns() {
    local n="${CT_PREFIX}net"
    docker network create "$n" || return 1
    docker run -d --name "${CT_PREFIX}srv" --network "$n" --network-alias srv-alias "$ALPINE" sleep 300 || return 1
    retry 30 docker run --rm --network "$n" "$ALPINE" ping -c1 -W2 "${CT_PREFIX}srv" || return 1
    retry 30 docker run --rm --network "$n" "$ALPINE" ping -c1 -W2 srv-alias
}

scenario_build() {
    local dir tag="${CT_PREFIX}build:test" out
    dir=$(mktemp -d)
    cat >"$dir/Dockerfile" <<EOF
FROM $ALPINE
RUN uname -m > /arch
COPY hello.txt /hello.txt
CMD ["cat", "/hello.txt", "/arch"]
EOF
    echo "built" >"$dir/hello.txt"
    DOCKER_BUILDKIT=0 docker build -t "$tag" "$dir" || return 1
    out=$(docker run --rm "$tag") || return 1
    expect_eq "built $(host_arch)" "$(paste -sd" " - <<<"$out")" "built image output" || return 1
    docker rmi "$tag"
    rm -rf "$dir"
}

scenario_inspect_ps_labels() {
    local c="${CT_PREFIX}ps"
    docker run -d --name "$c" --label "$CT_LABEL" --label sct.k=v "$ALPINE" sleep 300 || return 1
    docker ps --filter label=sct.k=v --format '{{.Names}}' | grep -x "$c" >/dev/null || fail "ps label filter" || return 1
    expect_eq v "$(docker inspect -f '{{index .Config.Labels "sct.k"}}' "$c")" "inspect label" || return 1
    expect_eq true "$(docker inspect -f '{{.State.Running}}' "$c")" "running"
}

scenario_restart_kill() {
    local c="${CT_PREFIX}restart"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker restart -t 1 "$c" || return 1
    expect_eq true "$(docker inspect -f '{{.State.Running}}' "$c")" "running after restart" || return 1
    docker kill "$c" || return 1
    retry 15 sh -c "test \"\$(docker inspect -f '{{.State.Running}}' $c)\" = false"
}

scenario_wait() {
    local c="${CT_PREFIX}wait"
    docker run -d --name "$c" "$ALPINE" sh -c 'sleep 2; exit 5' || return 1
    expect_eq 5 "$(timeout 60 docker wait "$c")" "wait exit code"
}

scenario_stats() {
    local c="${CT_PREFIX}stats"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker stats --no-stream "$c" | grep >/dev/null "$c" || fail "stats row"
}

scenario_top() {
    local c="${CT_PREFIX}top"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker top "$c" | grep >/dev/null 'sleep 300' || fail "top lists sleep"
}

scenario_pause() {
    local c="${CT_PREFIX}pause"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker pause "$c" || return 1
    expect_eq paused "$(docker inspect -f '{{.State.Status}}' "$c")" "paused state" || return 1
    docker unpause "$c"
}

scenario_commit() {
    local c="${CT_PREFIX}commit" tag="${CT_PREFIX}commit:test"
    docker run --name "$c" "$ALPINE" sh -c 'echo committed > /f' || return 1
    docker commit "$c" "$tag" || return 1
    expect_eq committed "$(docker run --rm "$tag" cat /f)" "committed file" || return 1
    docker rmi "$tag"
}

scenario_rename() {
    local c="${CT_PREFIX}ren"
    docker run -d --name "$c" "$ALPINE" sleep 300 || return 1
    docker rename "$c" "${c}2" || return 1
    expect_eq true "$(docker inspect -f '{{.State.Running}}' "${c}2")" "renamed running"
}

scenario_network_container_mode() {
    local c="${CT_PREFIX}nsmain"
    docker run -d --name "$c" "$BUSYBOX" sh -c 'mkdir -p /w && echo shared > /w/index.html && httpd -f -p 8000 -h /w' || return 1
    retry 30 docker run --rm --network "container:$c" "$ALPINE" wget -qO- http://127.0.0.1:8000/
}

# A failed start must end `docker run` with an error. On x86_64 an arm64-only
# image cannot exec (no Rosetta, no fallback), which makes the start fail.
scenario_run_start_fails() {
    [ "$(uname -m)" = x86_64 ] || return 77
    local img=arm64v8/alpine:3.20 rc=0
    timeout 90 docker run --rm --name "${CT_PREFIX}arm" --platform linux/arm64 "$img" true || rc=$?
    docker rmi "$img" >/dev/null 2>&1
    ((rc == 124 || rc == 137)) && { fail "docker run hung after the failed start"; return 1; }
    ((rc != 0)) || fail "arm64 image ran on x86_64"
}

scenario_static_ip() {
    local n="${CT_PREFIX}ipnet"
    docker network create --subnet 10.231.0.0/24 "$n" || return 1
    docker run --rm --network "$n" --ip 10.231.0.50 "$ALPINE" ip -4 addr | grep >/dev/null '10.231.0.50' || fail "static ip"
}

# docker build with the CLI's default (buildx). Without BuildKit support in
# /_ping buildx picks the docker-container driver; the image must still load.
scenario_buildx_default() {
    local dir tag="${CT_PREFIX}buildx:test"
    dir=$(mktemp -d)
    printf 'FROM %s\nRUN echo buildx > /f\n' "$ALPINE" >"$dir/Dockerfile"
    docker build -t "$tag" "$dir" || return 1
    local rc=0
    expect_eq buildx "$(docker run --rm "$tag" cat /f)" "image built by buildx" || rc=1
    docker rmi "$tag"
    # The builder container and state volume that buildx made.
    docker rm -f buildx_buildkit_default >/dev/null 2>&1
    docker volume rm -f buildx_buildkit_default_state >/dev/null 2>&1
    rm -rf "$dir"
    return $rc
}
