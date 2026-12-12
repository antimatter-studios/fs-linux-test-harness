#!/usr/bin/env bash
#
# Both engines implement the whole contract in scripts/lib/engine.sh (#355).
#
# The harness calls only the functions that file's header lists, and it picks the
# engine by FLTH_ENGINE. An engine missing one fails only on the path that calls it,
# and only for whoever uses that engine: a guest that boots and later cannot attach
# its run's tree. This finds it with no VM. The list is read from the header itself,
# so a function added to the contract is checked from then on, in every engine.
#
# An engine counts as implementing a function when, once the file is sourced as
# engine.sh sources it, the function is defined. The QEMU engine still takes its
# shared half (SSH, QMP hot-plug, the monitor) from engine-vagrant.sh; when Vagrant
# goes that half moves to a file of its own, and this test is what says nothing was
# left behind.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

ENGINES="vagrant qemu"

contract="$(sed -n 's/^#   \(engine_[a-z_]*\).*/\1/p' "$REPO/scripts/lib/engine.sh" | sort -u)"
count="$(printf '%s\n' "$contract" | grep -c .)"
# A header reworded so the pattern finds nothing must fail, not pass having
# checked nothing. The contract had 25 functions when this test was written.
check_eq "$([ "$count" -ge 25 ] && echo enough || echo "only $count")" enough \
    "the contract's functions are read from engine.sh's header"
check_contains "$contract" engine_attach_tree "the list holds the tree functions"
check_contains "$contract" engine_console_log "and the console log"

# Print the contract functions that are not defined after sourcing <file>. The
# shell is a clean one, so nothing defined here can stand in for the engine's own.
# Extra arguments name functions to remove first, which is how the test proves a
# gap is found.
missing_after_source() {
    local file="$1"; shift
    env -i PATH="$PATH" HOME="$SANDBOX" FLTH_HARNESS="$REPO" \
        CONTRACT="$contract" REMOVE="$*" bash -c '
            . "$1" >/dev/null 2>&1 || { echo "SOURCE-FAILED"; exit 0; }
            for f in $REMOVE; do unset -f "$f"; done
            for f in $CONTRACT; do declare -F "$f" >/dev/null || echo "$f"; done
        ' bash "$file"
}

for e in $ENGINES; do
    file="$REPO/scripts/lib/engine-$e.sh"
    check_eq "$([ -f "$file" ] && echo present)" present "the $e engine's file exists"
    got="$(missing_after_source "$file")"
    check_eq "$got" "" "the $e engine defines every function of the contract"
done

# The check itself: a function the engine lacks is named, not passed over.
got="$(missing_after_source "$REPO/scripts/lib/engine-qemu.sh" engine_detach_tree engine_console_log)"
check_eq "$got" "$(printf 'engine_console_log\nengine_detach_tree')" \
    "an engine missing two functions is reported with both"

# engine.sh chooses among exactly these engines; one added there is checked here.
chosen="$(sed -n 's/^    \([a-z][a-z0-9-]*\))$/\1/p' "$REPO/scripts/lib/engine.sh" | sort | tr '\n' ' ')"
check_eq "$chosen" "$(echo "$ENGINES" | tr ' ' '\n' | sort | tr '\n' ' ')" \
    "engine.sh offers exactly the engines this test checks"

finish engine-contract
