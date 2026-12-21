#!/bin/bash
# Docker Compose scenarios. Projects are named with $CT_PREFIX so their
# containers, networks and volumes fall under ct_cleanup.

compose() {
    local p=$1
    shift
    docker compose -p "${CT_PREFIX}$p" -f "$CT_HERE/compose/$p/compose.yaml" "$@"
}

scenario_web_db() {
    local p=web-db rc=0
    compose $p up -d --wait --wait-timeout 300 || rc=1
    if ((rc == 0)); then
        compose $p ps
        retry 120 sh -c 'curl -sf http://127.0.0.1:18081/ | grep -qx 42' || rc=1
        compose $p logs --no-color db | grep >/dev/null 'ready to accept connections' || fail "db logs" || rc=1
    fi
    ((rc == 0)) || compose $p logs --no-color | tail -30
    compose $p down -v || rc=1
    docker volume ls -q | grep >/dev/null "^${CT_PREFIX}${p}_dbdata$" && { fail "down -v left the volume"; rc=1; }
    return $rc
}

scenario_build_depends() {
    local p=build-depends rc=0
    compose $p build || return 1
    compose $p up --exit-code-from check check app || rc=1
    compose $p down --rmi local -v || rc=1
    return $rc
}

scenario_restart_service() {
    local p=build-depends rc=0
    compose $p up -d --build app || return 1
    compose $p restart app || rc=1
    compose $p run --rm check || rc=1
    compose $p down --rmi local -v || rc=1
    return $rc
}
