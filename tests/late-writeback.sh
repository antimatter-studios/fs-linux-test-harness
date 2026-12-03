#!/usr/bin/env bash
#
# late-writeback.sh -- vagrant/guest/late-writeback.sh, which has a disposable
# guest keep what it writes in memory, run here against a stubbed `sysctl` and
# `mount`.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

SCRIPT="$REPO/vagrant/guest/late-writeback.sh"

# run_late <exit status of sysctl and mount>
run_late() {
    local box="$SANDBOX/run$RANDOM$RANDOM" tool
    mkdir -p "$box/bin"
    for tool in sysctl mount; do
        printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n[ "%s" = 0 ] || echo "%s: refused" >&2\nexit %s\n' \
            "$tool" "$box" "$1" "$tool" "$1" > "$box/bin/$tool"
        chmod +x "$box/bin/$tool"
    done
    out="$(PATH="$box/bin:/usr/bin:/bin" bash "$SCRIPT" 2>&1 </dev/null)"
    rc=$?
    calls="$(cat "$box/calls" 2>/dev/null)"
}

run_late 0
check_eq "$rc" 0 "the guest takes every setting"
check_eq "$calls" "sysctl -q -w vm.dirty_background_ratio=30
sysctl -q -w vm.dirty_ratio=60
sysctl -q -w vm.dirty_expire_centisecs=60000
sysctl -q -w vm.dirty_writeback_centisecs=6000
mount -o remount,commit=600 /" "changed pages wait in memory, and the root commits rarely"
check_eq "$out" "" "and a boot that went as it should prints nothing"

run_late 1
check_eq "$rc" 0 "a guest that refuses does not stop the boot"
check_contains "$out" "vm.dirty_expire_centisecs was not set" "the boot says which setting"
check_contains "$out" "sysctl: refused" "and why"
check_contains "$out" "the root refused commit=600" "and that the root commits as before"

finish late-writeback
