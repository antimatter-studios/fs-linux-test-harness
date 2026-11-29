#!/usr/bin/env bash
# Guest-wide memory used, sampled once a second for each active run. The peak
# includes the kernel and other concurrent runs: MemAvailable is guest-wide.
set -euo pipefail

measure() {
    [ -r "$1" ] || { echo unknown; return; }
    awk '
        $1 == "MemTotal:" && $2 ~ /^[0-9]+$/ && $3 == "kB" { total = $2; have_total = 1 }
        $1 == "MemAvailable:" && $2 ~ /^[0-9]+$/ && $3 == "kB" { available = $2; have_available = 1 }
        END {
            if (!have_total || !have_available || total <= 0 || available > total) print "unknown"
            else printf "%.0f\n", (total - available) / 1024
        }
    ' "$1" 2>/dev/null || echo unknown
}

# Hold the run's lock for every sample and for stop, so stop cannot read a
# half-written peak or race a sampler that is about to recreate the file.
sample_locked() {
    local dir="$1" value old
    value="$(measure /proc/meminfo)"
    old="$(cat "$dir/peak" 2>/dev/null || echo unknown)"
    case "$value" in '' | *[!0-9]*) return 0 ;; esac
    case "$old" in '' | *[!0-9]*) old=0 ;; esac
    if [ "$value" -gt "$old" ] || [ ! -f "$dir/peak" ]; then
        printf '%s\n' "$value" > "$dir/peak"
    fi
}

start() {
    local dir="$1"
    mkdir -p "$dir"
    exec 9> "$dir/lock"
    flock 9
    if [ ! -f "$dir/active" ]; then
        rm -f "$dir/peak"
        : > "$dir/active"
        sample_locked "$dir"
        ( exec 9>&-; exec bash "$0" loop "$dir" ) </dev/null >/dev/null 2>&1 &
    fi
    exec 9>&-
}

loop() {
    local dir="$1"
    while :; do
        sleep 1
        exec 9> "$dir/lock"
        flock 9
        if [ ! -f "$dir/active" ]; then
            exec 9>&-
            return 0
        fi
        sample_locked "$dir"
        exec 9>&-
    done
}

stop() {
    local dir="$1"
    mkdir -p "$dir"
    exec 9> "$dir/lock"
    flock 9
    if [ -f "$dir/active" ]; then
        sample_locked "$dir"
        rm -f "$dir/active"
    fi
    cat "$dir/peak" 2>/dev/null || echo unknown
    rm -f "$dir/peak"
    exec 9>&-
}

command="${1:-}"
shift || true
case "$command" in
    measure | start | loop | stop) "$command" "$@" ;;
    *) echo "guest-memory: unknown command $command" >&2; exit 2 ;;
esac
