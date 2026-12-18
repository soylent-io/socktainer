#!/bin/bash
# B7: host memory per container and start latency, through a Docker API socket.
#
#   scripts/bench/density.sh [-n containers] [-o outdir]
#
# Measures:
#   run_rm      `docker run --rm IMAGE true`, cached image (3 runs; the first can include a cold kernel/init)
#   start_N     `docker run -d IMAGE sleep`, one after another, N containers
#   idle_host   host memory of the VM processes per idle container
#   idle_guest  memory used inside one idle guest (`free`)
#   compose     `docker compose up -d --wait` for the web-db stack (images pulled first), and its host memory
#
# Host memory is the `footprint` of the Virtualization VM processes and the runtime
# helpers, before and after: the delta divided by the number of containers.
# Everything it creates is named sct-bench-* or labelled io.socktainer.conformance=1.
set -euo pipefail

N=5
OUT="${TMPDIR:-/tmp}/density-$(date +%Y%m%d-%H%M%S)"
while getopts "n:o:" opt; do
    case $opt in
    n) N=$OPTARG ;;
    o) OUT=$OPTARG ;;
    *) exit 2 ;;
    esac
done
IMAGE="${BENCH_IMAGE:-alpine:3.21}"
LABEL="io.socktainer.conformance=1"
HERE="$(cd "$(dirname "$0")" && pwd)"
COMPOSE_FILE="$HERE/../conformance/compose/web-db/compose.yaml"
mkdir -p "$OUT"
TSV="$OUT/results.tsv"
printf 'metric\tvalue\tunit\n' >"$TSV"

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
record() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" | tee -a "$TSV"; }
ms_since() { perl -e "printf '%d', ($(now) - $1) * 1000"; }

# Sum of `footprint` (MB) over the VM and runtime-helper processes.
vm_footprint_mb() {
    local pids
    pids=$(pgrep -f 'com.apple.Virtualization.VirtualMachine|container-runtime-linux' | tr '\n' ' ')
    [[ -n "${pids// /}" ]] || {
        echo 0
        return
    }
    # shellcheck disable=SC2086
    footprint -f bytes $pids 2>/dev/null |
        awk '/\[[0-9]+\]:.*Footprint: [0-9]+ B/ { sub(/.*Footprint: /, ""); s += $1 } END { printf "%d\n", s / 1048576 }'
}

cleanup() {
    docker compose -f "$COMPOSE_FILE" -p sct-bench down -v >/dev/null 2>&1 || true
    docker ps -aq --filter "name=^sct-bench-" | xargs -r docker rm -f >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

record host "$(uname -m) $(sysctl -n hw.memsize | awk '{ printf "%d GiB", $1 / 1073741824 }')" ""
docker pull -q "$IMAGE" >/dev/null

for i in 1 2 3; do
    t=$(now)
    docker run --rm --label "$LABEL" "$IMAGE" true
    record "run_rm_$i" "$(ms_since "$t")" ms
done

base=$(vm_footprint_mb)
record vm_footprint_base "$base" MB
for i in $(seq 1 "$N"); do
    t=$(now)
    docker run -d --name "sct-bench-$i" --label "$LABEL" "$IMAGE" sleep 3600 >/dev/null
    record "start_$i" "$(ms_since "$t")" ms
done
sleep 10
after=$(vm_footprint_mb)
record vm_footprint_idle "$after" MB
record idle_host_per_container "$(((after - base) / N))" MB
record idle_guest_used "$(docker exec sct-bench-1 free -m | awk '/^Mem:/ { print $3 }')" MB
cleanup

docker compose -f "$COMPOSE_FILE" -p sct-bench pull -q >/dev/null 2>&1
base=$(vm_footprint_mb)
t=$(now)
docker compose -f "$COMPOSE_FILE" -p sct-bench up -d --wait >"$OUT/compose.log" 2>&1
record compose_up_wait "$(ms_since "$t")" ms
sleep 10
record compose_host "$(($(vm_footprint_mb) - base))" MB

{
    echo "| metric | value | unit |"
    echo "|---|---|---|"
    tail -n +2 "$TSV" | awk -F'\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }'
} >"$OUT/results.md"
echo "results: $OUT"
