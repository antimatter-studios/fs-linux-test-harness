#!/usr/bin/env bash
# A destroy gives QEMU time to leave the process table before it is taken for a
# guest that is still running, as a profile preparation's halt does.
#
# vagrant-qemu's destroy returns once the provider's pidfile is gone, while the
# process table can still list qemu-system as it exits: on a loaded host, for
# seconds. `vm.sh destroy` read the state once, at once, and refused with
# "destroy did not leave the VM confirmed gone" (smoke job 142961955607, a
# CANDIDATE cause: its log shows a QEMU still listed 65 ms after the destroy,
# and does not show whether it was leaving or stuck). The wait is bounded by
# FLTH_HALT_SETTLE_SECS, and a QEMU that never leaves still fails the destroy.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
make_consumer "$SANDBOX/consumer" destroy-settle
export FLTH_CONFIG="$SANDBOX/consumer/fs-linux-test-harness.toml"
export FLTH_HALT_SETTLE_SECS=5

reads() { grep -c '^state$' "$FLTH_TEST_STUB/calls" | tr -d ' '; }

"$VM" up >/dev/null 2>&1
check_eq "$?" 0 "a guest boots"

# A QEMU that is gone after the first look.
printf 1 > "$FLTH_TEST_STUB/destroy_lingers"
out="$("$VM" destroy 2>&1)"
check_eq "$?" 0 "a destroy whose QEMU is still listed at the first look succeeds"
check_lacks "$out" "destroy did not leave the VM confirmed gone" "and does not call the guest still running"
check_eq "$(cat "$FLTH_TEST_STUB/state")" absent "the guest is gone"
rm -f "$FLTH_TEST_STUB/destroy_lingers" "$FLTH_TEST_STUB/lingering"

# A QEMU that never leaves, inside its bound.
"$VM" up >/dev/null 2>&1
echo running > "$FLTH_TEST_STUB/after_destroy"
before="$(reads)"
out="$("$VM" destroy 2>&1)"
check_eq "$?" 1 "a destroy whose QEMU never leaves still fails"
check_contains "$out" "vm: the VM is still running." "and says the VM is still running"
check_contains "$out" "destroy did not leave the VM confirmed gone" "and says the destroy left it"
used=$(( $(reads) - before ))
bounded=no; [ "$used" -ge 5 ] && [ "$used" -le 9 ] && bounded=yes
check_eq "$bounded" yes "the wait reads the state about FLTH_HALT_SETTLE_SECS times, not for ever ($used reads)"
rm -f "$FLTH_TEST_STUB/after_destroy"

finish destroy-settle
