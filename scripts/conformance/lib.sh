#!/bin/bash
# Helpers for conformance scenarios. Sourced by run.sh.
#
# Every resource a scenario creates carries the label in $CT_LABEL or a name
# starting with $CT_PREFIX, so cleanup never touches resources it did not make.

CT_PREFIX="${CT_PREFIX:-sct-}"
CT_LABEL="${CT_LABEL:-io.socktainer.conformance=1}"

log() { printf '    %s\n' "$*" >&2; }

fail() {
    printf '    FAIL: %s\n' "$*" >&2
    return 1
}

# expect_eq <want> <got> [what]
expect_eq() {
    [[ "$1" == "$2" ]] || fail "${3:-value}: want '$1', got '$2'"
}

# expect_match <regex> <got> [what]
expect_match() {
    [[ "$2" =~ $1 ]] || fail "${3:-value}: '$2' does not match /$1/"
}

# expect_fail <cmd...>: the command must exit non-zero.
expect_fail() {
    if "$@" >/dev/null 2>&1; then
        fail "expected failure: $*"
    fi
}

# retry <seconds> <cmd...>: run cmd every second until it succeeds or time runs
# out; each attempt is limited to $CT_ATTEMPT_TIMEOUT seconds (default 60).
retry() {
    local deadline=$((SECONDS + $1))
    shift
    until timeout "${CT_ATTEMPT_TIMEOUT:-60}" "$@" >/dev/null 2>&1; do
        ((SECONDS < deadline)) || {
            fail "timed out: $*"
            return 1
        }
        sleep 1
    done
}

# Removes the containers, networks and volumes made by scenarios.
ct_cleanup() {
    local ids
    ids=$(docker ps -aq --filter "label=$CT_LABEL" 2>/dev/null)
    ids+=" $(docker ps -aq --filter "name=^$CT_PREFIX" 2>/dev/null)"
    # shellcheck disable=SC2086
    [[ -n "${ids// /}" ]] && docker rm -f $ids >/dev/null 2>&1
    docker network ls -q --filter "label=$CT_LABEL" 2>/dev/null | xargs -r docker network rm >/dev/null 2>&1
    docker network ls --format '{{.Name}}' 2>/dev/null | grep "^$CT_PREFIX" | xargs -r docker network rm >/dev/null 2>&1
    docker volume ls -q --filter "label=$CT_LABEL" 2>/dev/null | xargs -r docker volume rm -f >/dev/null 2>&1
    docker volume ls -q 2>/dev/null | grep "^$CT_PREFIX" | xargs -r docker volume rm -f >/dev/null 2>&1
    docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null |
        grep -E "^(docker.io/library/)?($CT_PREFIX|crafted-)" | xargs -r docker rmi -f >/dev/null 2>&1
    return 0
}
