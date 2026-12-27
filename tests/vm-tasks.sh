#!/usr/bin/env bash
#
# vm-tasks.sh — the engine-neutral `chore vm:*` front door (#355): disk, up,
# state, ssh, attach, detach, down and destroy each exist in vm.chores.yml,
# call the matching scripts/vm.sh command, and behave against the stub engine.
# `state` says `unknown`, never `stopped`, when the state cannot be read.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
C="$SANDBOX/consumer"
make_consumer "$C" vm-tasks-test
vm() { (cd "$C" && "$VM" "$@"); }

# --- every task is in vm.chores.yml and calls its vm.sh command ---------------
for t in disk up state ssh attach detach down destroy; do
    grep -q "^  $t:\$" "$REPO/vm.chores.yml"; check_eq "$?" 0 "vm:$t is a task in vm.chores.yml"
done
for c in disk up state ssh attach detach down destroy; do
    grep -q "scripts/vm.sh\" $c\b" "$REPO/vm.chores.yml"; check_eq "$?" 0 "vm:$c calls vm.sh $c"
done

# --- state ---------------------------------------------------------------------
for s in running stopped absent; do
    stub_state "$s"
    out="$(vm state 2>/dev/null)"; rc=$?
    check_eq "$out" "$s" "state prints $s when the engine says $s"
    if [ "$s" = running ]; then check_eq "$rc" 0 "and exits 0 for running"; else check_eq "$rc" 1 "and exits 1 for $s"; fi
done
stub_state "garbled nonsense"
out="$(vm state 2>/dev/null)"; rc=$?
check_eq "$out" unknown "state prints unknown, not stopped, when the engine's answer cannot be read"
check_eq "$rc" 3 "and exits 3"
rm -f "$FLTH_TEST_STUB/state"
out="$(vm state 2>/dev/null)"; rc=$?
check_eq "$out" unknown "state prints unknown when the engine fails to answer at all"
check_eq "$rc" 3 "and exits 3 then too"

# --- attach and detach ---------------------------------------------------------
mkdir -p "$SANDBOX/tree"
stub_state stopped
out="$(vm attach "$SANDBOX/tree" 2>&1)"; check_eq "$?" 1 "attach refuses a guest that is not running"
stub_state running; stub_reset_calls
run="$(vm attach "$SANDBOX/tree" 2>/dev/null)"; check_eq "$?" 0 "attach attaches to a running guest"
check_lacks "x$run" "x\$" "and prints the run id"
rc=0; [ -n "$run" ] || rc=1; check_eq "$rc" 0 "the run id is not empty"
check_contains "$(cat "$FLTH_TEST_STUB/calls")" "attach $run " "through the engine's attach_tree"
vm attach "$SANDBOX/missing" >/dev/null 2>&1; check_eq "$?" 1 "attach refuses a directory that does not exist"
vm detach "$run" >/dev/null 2>&1; check_eq "$?" 0 "detach detaches it"
check_contains "$(cat "$FLTH_TEST_STUB/calls")" "detach $run" "through the engine's detach_tree"

calls_of() { grep -c "^$1\$" "$FLTH_TEST_STUB/calls" | tr -d ' '; }

# --- up, ssh, down and destroy --------------------------------------------------------
stub_state absent; stub_reset_calls
vm up >/dev/null 2>&1; check_eq "$?" 0 "up boots an absent guest"
check_eq "$(calls_of up)" 1 "through the engine's up, once"
check_eq "$(vm state 2>/dev/null)" running "and state then says running"

# --- ssh: the same path as exec, never boots ------------------------------------
stub_reset_calls
out="$(vm ssh 'echo from-guest; exit 4' 2>/dev/null)"
check_eq "$?" 4 "ssh passes the guest command's exit status through"
check_eq "$out" from-guest "and its stdout"
check_eq "$(calls_of up)" 0 "without booting"
vm ssh >/dev/null 2>&1; check_eq "$?" 1 "ssh with no command fails with its usage"

vm down >/dev/null 2>&1; check_eq "$?" 0 "down stops it"
check_eq "$(vm state 2>/dev/null)" stopped "and state then says stopped"
out="$(vm ssh true 2>&1)"; check_eq "$?" 1 "ssh on a guest that is not running fails"
check_contains "$out" "chore vm:up" "and names the task that boots it"
vm up >/dev/null 2>&1; stub_reset_calls
vm destroy >/dev/null 2>&1; check_eq "$?" 0 "destroy deletes it"
check_eq "$(calls_of destroy)" 1 "through the engine's destroy"
check_eq "$(vm state 2>/dev/null)" absent "and state then says absent"

# --- disk ----------------------------------------------------------------------
out="$(vm disk 2>&1)"; check_eq "$?" 1 "disk on a machine with no pinned published disk says so and fails"
check_contains "$out" "no published disk is pinned" "naming what is missing"

finish vm-tasks
