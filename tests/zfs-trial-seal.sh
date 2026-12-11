#!/usr/bin/env bash
# The ZFS disk trial's guest seal tolerates a guest without DKMS (#376).
# Since #368 the module arrives as a package, so /var/lib/dkms does not exist,
# and `find` exits 1 on it: `Guest seal failed at line 75` in run 48657197052,
# after the whole build, boot and install had already succeeded.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

trial="$REPO/.github/zfs-vm-disk-trial.sh"

# The seal's cleanup line, as the trial has it, with its path in the sandbox.
seal_line() {
    local line
    line="$(grep -F 'find /var/lib/dkms' "$1" | grep -v '^[[:space:]]*#' | head -1)"
    [ -n "$line" ] || return 1
    printf '%s\n' "${line//\/var\/lib\/dkms/$SANDBOX/var/lib/dkms}"
}
seal_rc() { bash -Eeuo pipefail -c "$(seal_line "$1")" >/dev/null 2>&1; }

line="$(seal_line "$trial")"
check_contains "$line" '[ ! -d '"$SANDBOX"'/var/lib/dkms ] || find' 'the seal guards the DKMS cleanup with the directory it needs'

# A guest without DKMS: absent, and the seal still passes.
check_eq "$(seal_rc "$trial" && echo yes)" yes 'the seal passes on a guest with no /var/lib/dkms'

# A guest with DKMS: its logs are removed as before.
mkdir -p "$SANDBOX/var/lib/dkms/zfs/2.3.9/log"
printf 'log\n' > "$SANDBOX/var/lib/dkms/zfs/2.3.9/log/make.log"
check_eq "$(seal_rc "$trial" && echo yes)" yes 'the seal passes on a guest with DKMS'
check_eq "$([ -e "$SANDBOX/var/lib/dkms/zfs/2.3.9/log" ] && echo present || echo gone)" gone 'the DKMS logs are removed'

# The refusal, as the trial had it: the bare `find` on an absent directory.
rm -rf "$SANDBOX/var/lib/dkms"
unguarded="$SANDBOX/seal-unguarded.sh"
sed 's/^\[ ! -d [^]]*var\/lib\/dkms \] || //' "$trial" > "$unguarded"
check_eq "$(seal_rc "$unguarded" && echo yes || echo no)" no 'an unguarded find is refused, as the trial was'

finish zfs-trial-seal
