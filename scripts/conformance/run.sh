#!/bin/bash
# Runs Docker client scenarios against a Docker API socket (socktainer by default).
#
#   scripts/conformance/run.sh [-o DIR] [suite[:scenario] ...]
#
# Suites: cli, compose, testcontainers-go (default: all). A suite is a file
# <suite>.sh here defining scenario_<name> functions; a scenario passes when
# its function returns 0. Results go to DIR/results.tsv and DIR/results.md.
#
# Scenarios only remove what they create (see lib.sh); no prune of other resources.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
OUT="${TMPDIR:-/tmp}/socktainer-conformance"
while getopts "o:" opt; do
    case $opt in
    o) OUT=$OPTARG ;;
    *) exit 2 ;;
    esac
done
shift $((OPTIND - 1))

export DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.socktainer/container.sock}"
export CT_HERE="$HERE"
# shellcheck source=lib.sh
source "$HERE/lib.sh"

for tool in docker jq curl timeout; do
    command -v "$tool" >/dev/null || {
        echo "needs $tool (timeout: GNU coreutils)" >&2
        exit 2
    }
done

docker version --format '{{.Server.Version}}' >/dev/null 2>&1 || {
    echo "no Docker API at $DOCKER_HOST" >&2
    exit 2
}

mkdir -p "$OUT"
: >"$OUT/results.tsv"
export CT_OUT="$OUT"

SELECT=("$@")
((${#SELECT[@]})) || SELECT=(cli compose testcontainers-go)

pass=0
failed=0
skipped=0
for sel in "${SELECT[@]}"; do
    suite=${sel%%:*}
    only=""
    [[ "$sel" == *:* ]] && only=${sel#*:}
    [[ -f "$HERE/$suite.sh" ]] || {
        echo "unknown suite: $suite" >&2
        exit 2
    }
    (
        # shellcheck disable=SC1090
        source "$HERE/$suite.sh"
        for fn in $(declare -F | awk '{print $3}' | grep '^scenario_'); do
            name=${fn#scenario_}
            [[ -n "$only" && "$name" != "$only" ]] && continue
            printf '%-14s %-32s ' "$suite" "$name"
            start=$SECONDS
            logf="$OUT/$suite.$name.log"
            "$fn" >"$logf" 2>&1
            rc=$?
            ct_cleanup
            dur=$((SECONDS - start))
            case $rc in
            0) status=PASS ;;
            77) status=SKIP ;;
            *) status=FAIL ;;
            esac
            printf '%s (%ss)\n' "$status" "$dur"
            [[ $status == FAIL ]] && sed 's/^/    | /' "$logf" | tail -15
            printf '%s\t%s\t%s\t%s\n' "$suite" "$name" "$status" "$dur" >>"$OUT/results.tsv"
        done
    )
done

pass=$(awk -F'\t' '$3=="PASS"' "$OUT/results.tsv" | wc -l | xargs)
failed=$(awk -F'\t' '$3=="FAIL"' "$OUT/results.tsv" | wc -l | xargs)
skipped=$(awk -F'\t' '$3=="SKIP"' "$OUT/results.tsv" | wc -l | xargs)
{
    echo "| Suite | Scenario | Result |"
    echo "|---|---|---|"
    awk -F'\t' '{printf "| %s | %s | %s |\n", $1, $2, $3}' "$OUT/results.tsv"
    echo
    echo "$pass passed, $failed failed, $skipped skipped"
} >"$OUT/results.md"
echo
echo "$pass passed, $failed failed, $skipped skipped; logs in $OUT"
[[ $failed == 0 ]]
