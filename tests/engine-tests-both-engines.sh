#!/usr/bin/env bash
#
# engine-tests-both-engines.sh — every engine-neutral test runs under both
# engines by name, not by whichever one is the default (#355).
#
# CI runs both engines for one release. A neutral test (one that does not pin
# FLTH_ENGINE itself) that runs only on the default engine loses one engine's
# coverage the day the default flips, and nothing reports it. So each neutral
# tests/engine-<name>.sh must have a tests/engine-<name>-vagrant.sh and a
# tests/engine-<name>-qemu.sh that set FLTH_ENGINE explicitly and run it.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

neutral=""
for f in "$REPO"/tests/engine-*.sh; do
    b="$(basename "$f" .sh)"
    case "$b" in *-qemu|*-vagrant|engine-contract|engine-tests-both-engines) continue ;; esac
    grep -q '^export FLTH_ENGINE=' "$f" && continue
    neutral="$neutral $b"
done
# The list must not be empty: a glob that found nothing would pass vacuously.
check_contains "$neutral" engine-attach "engine-attach.sh is found as engine-neutral"

for b in $neutral; do
    for e in vagrant qemu; do
        w="$REPO/tests/$b-$e.sh"
        if [ -f "$w" ] && grep -q "FLTH_ENGINE=$e " "$w" && grep -q "/$b.sh\"" "$w"; then
            ok "$b runs under FLTH_ENGINE=$e"
        else
            bad "$b runs under FLTH_ENGINE=$e (no tests/$b-$e.sh setting it)"
        fi
    done
done

if [ "$fails" -gt 0 ]; then echo "FAIL  engine-tests-both-engines ($fails of $((passes + fails)) checks)"; exit 1; fi
echo "PASS  engine-tests-both-engines ($passes checks)"
