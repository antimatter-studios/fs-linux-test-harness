#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
C="$SANDBOX/consumer"
make_consumer "$C" oom-log
mkdir -p "$FLTH_TEST_STUB/guest-repo" "$FLTH_TEST_STUB/host-bin"
cat > "$FLTH_TEST_STUB/host-bin/dmesg" <<'STUB'
#!/bin/sh
printf '%s\n' '[ 12.0] Out of memory: Killed process 42 (test)' '[ 12.1] unrelated kernel event'
STUB
chmod +x "$FLTH_TEST_STUB/host-bin/dmesg"
output="$(cd "$C" && "$VM" run 'exit 9' 2>&1)"; rc=$?
check_eq "$rc" 9 'the guest failure status is preserved'
check_contains "$output" 'Out of memory: Killed process 42' 'guest OOM evidence is retained'
check_contains "$output" 'another run may be responsible' 'the log does not attribute the event to this run'
check_lacks "$output" 'unrelated kernel event' 'unrelated kernel messages are not printed'
cat > "$FLTH_TEST_STUB/host-bin/dmesg" <<'STUB'
#!/bin/sh
echo 'dmesg: read kernel buffer failed: Operation not permitted' >&2
exit 1
STUB
output="$(cd "$C" && "$VM" run 'exit 137' 2>&1)"; rc=$?
check_eq "$rc" 137 'status 137 is preserved when the guest kernel log is unreadable'
check_contains "$output" 'could not read the shared guest kernel log' 'a failed log read is reported'
check_contains "$output" 'status 137 is consistent with SIGKILL' 'status 137 is identified without claiming an OOM'
check_lacks "$output" 'OOM messages during this call' 'an unavailable log supplies no OOM evidence'

cat > "$FLTH_TEST_STUB/host-bin/dmesg" <<'STUB'
#!/bin/sh
echo '[ 12.1] unrelated kernel event'
STUB
output="$(cd "$C" && "$VM" run 'exit 137' 2>&1)"; rc=$?
check_eq "$rc" 137 'status 137 is preserved when the guest kernel log has no OOM messages'
check_contains "$output" 'status 137 is consistent with SIGKILL' 'status 137 is identified when the log has no OOM messages'
check_lacks "$output" 'could not read the shared guest kernel log' 'a readable log with no OOM messages is distinguished'
check_lacks "$output" 'OOM messages during this call' 'unrelated log messages supply no OOM evidence'

finish guest-oom-log
