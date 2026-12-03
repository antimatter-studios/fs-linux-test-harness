#!/usr/bin/env bash
#
# Failed boot consoles stay in the consumer's CI logs across later boots.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
make_consumer "$SANDBOX/consumer with spaces" boot-console
cd "$SANDBOX/consumer with spaces" || exit 1
VM="$STUB_HARNESS/scripts/vm.sh"

awk 'BEGIN { for (i = 1; i <= 100; i++) print "failed boot console line " i }' > "$SANDBOX/expected"
cp "$SANDBOX/expected" "$FLTH_TEST_STUB/console"

stub_state absent
echo 1 > "$FLTH_TEST_STUB/up_failures"
# The next boot produces a different console, so the failed boot's file must
# have been saved before the live console was replaced.
printf 'printf "successful boot\\n" > %q\n' "$FLTH_TEST_STUB/console" > "$FLTH_TEST_STUB/on_failed_up"
out="$("$VM" up 2>&1)"
check_eq "$?" 0 "the retry succeeds"
check_lacks "$out" "[console]" "the retry prints no console lines"
summary="$(printf '%s\n' "$out" | sed -n '/boot failed/p')"
check_eq "$(printf '%s\n' "$summary" | grep -c .)" 1 "one line reports the failed attempt"
check_contains "$summary" "attempt 1 of 3" "the line names the attempt"
check_contains "$summary" "exit 1" "the line gives the failure status"
set -- "$PWD"/tmp/logs/*.log
check_eq "$#" 1 "one path matches the CI log glob"
check_contains "$summary" "$1" "the line names the archived console"
if cmp -s "$SANDBOX/expected" "$1"; then
    ok "the full failed console survives the retry"
else
    bad "the full failed console survives the retry"
fi
check_eq "$(cat "$FLTH_TEST_STUB/console.log")" "successful boot" "the live console belongs to the successful boot"

finish boot-console
