#!/usr/bin/env bash
# Check the smoke fixture's failure handling without touching a host pool.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp"
cat > "$SANDBOX/bin/zpool" <<'STUB'
#!/bin/sh
printf '%s\n' "$1" >> "$ZPOOL_LOG"
if [ "$1" = "${ZPOOL_FAIL:-}" ]; then exit 1; fi
exit 0
STUB
chmod +x "$SANDBOX/bin/zpool"
export PATH="$SANDBOX/bin:$PATH" ZPOOL_LOG="$SANDBOX/zpool.log"
fixture="$REPO/tests/smoke-zfs/guest.sh"
"$fixture" "$SANDBOX/tmp" >/dev/null 2>&1
check_eq "$?" 0 "the pool fixture completes its lifecycle"
check_eq "$(cat "$ZPOOL_LOG")" "$(printf 'create\nexport\nimport\ndestroy')" "the pool is exported, imported and destroyed in order"
: > "$ZPOOL_LOG"
ZPOOL_FAIL='export' "$fixture" "$SANDBOX/tmp" >/dev/null 2>&1
check_eq "$?" 1 "an export failure fails the fixture"
check_eq "$(cat "$ZPOOL_LOG")" "$(printf 'create\nexport\ndestroy')" "an export failure destroys the created pool"
: > "$ZPOOL_LOG"
ZPOOL_FAIL=create "$fixture" "$SANDBOX/tmp" >/dev/null 2>&1
check_eq "$?" 1 "a create failure fails the fixture"
check_eq "$(cat "$ZPOOL_LOG")" create "a failed create does not destroy another pool"
finish zfs-smoke-fixture
