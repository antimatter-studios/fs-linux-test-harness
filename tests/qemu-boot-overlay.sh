#!/usr/bin/env bash
# scripts/qemu-boot-overlay.sh, the QEMU wrapper FLTH_DIRECT_OVERLAY=1 puts in
# front of a disposable boot (vagrant/Vagrantfile, qemu_bin).
#
# Nothing boots: stand-ins for qemu-img and QEMU record what they were given.
# What is pinned: a disposable disk's drive becomes a per-boot qcow2 overlay
# backed by that disk, beside it, attached with cache=none, discard=unmap and
# detect-zeroes=unmap; the overlay exists while QEMU starts and is gone once
# the wrapper returns, whether QEMU started or not; any other argument reaches
# QEMU unchanged; and a QEMU that would not daemonize is refused.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

WRAP="$REPO/scripts/qemu-boot-overlay.sh"
BIN="$SANDBOX/bin"
M="$SANDBOX/machine/qemu/vq_id"
mkdir -p "$BIN" "$M"
: > "$M/linked-box.img"
: > "$M/linked-box-1.img"

# qemu-img: records its arguments and makes the file it is asked to create.
cat > "$BIN/qemu-img" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG/qemu-img"
[ "${FAKE_QEMU_IMG_FAIL:-0}" = 1 ] && { echo "qemu-img: failed" >&2; exit 1; }
: > "${!#}"
SH
# QEMU: records its arguments, one per line, and whether each drive's file
# existed while it started; exits with FAKE_QEMU_RC.
cat > "$BIN/qemu-system-x86_64" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_LOG/qemu-args"
: > "$FAKE_LOG/qemu-files"
for a; do
    case "$a" in
        *,file=*)
            f="${a#*,file=}"; f="${f%%,*}"
            if [ -e "$f" ]; then echo "present $f"; else echo "missing $f"; fi >> "$FAKE_LOG/qemu-files"
            ;;
    esac
done
exit "${FAKE_QEMU_RC:-0}"
SH
chmod +x "$BIN/qemu-img" "$BIN/qemu-system-x86_64"
export PATH="$BIN:$PATH" FAKE_LOG="$SANDBOX/log"

reset() { rm -rf "$FAKE_LOG"; mkdir -p "$FAKE_LOG"; }
leftovers() { find "$M" -name 'flth-boot-overlay.*' | sort; }
DRIVE="if=virtio,id=disk0,format=qcow2,file=$M/linked-box.img,snapshot=on,discard=unmap"
DRIVE1="if=virtio,id=disk1,format=qcow2,file=$M/linked-box-1.img,snapshot=on,discard=unmap"
SEED="file=$SANDBOX/seed.iso,media=cdrom,format=raw,readonly=on"

# --- A disposable disk gets its own overlay ---------------------------------
reset
"$WRAP" qemu-system-x86_64 -machine q35 -drive "$DRIVE" -drive "$SEED" -pidfile "$M/qemu.pid" -daemonize
check_eq "$?" 0 "a disposable boot starts"
drive="$(sed -n '4p' "$FAKE_LOG/qemu-args")"
overlay="${drive#*,file=}"; overlay="${overlay%%,*}"
case "$overlay" in
    "$M"/flth-boot-overlay.*.qcow2) ok "  its overlay is made beside the machine's disk: ${overlay##*/}" ;;
    *) bad "  its overlay is made beside the machine's disk: got $overlay" ;;
esac
check_eq "$drive" "if=virtio,id=disk0,format=qcow2,file=$overlay,discard=unmap,detect-zeroes=unmap,cache=none" \
    "  and attached with cache=none, discard=unmap and detect-zeroes=unmap, without snapshot=on"
check_eq "$(cat "$FAKE_LOG/qemu-img")" "create -q -f qcow2 -F qcow2 -b $M/linked-box.img $overlay" \
    "  the overlay is a qcow2 backed by the disk QEMU was given"
check_contains "$(cat "$FAKE_LOG/qemu-files")" "present $overlay" "  it exists while QEMU opens it"
check_eq "$(leftovers)" "" "  and is gone once QEMU has daemonized"
check_eq "$(sed -n '1,3p;5,$p' "$FAKE_LOG/qemu-args" | tr '\n' ' ')" \
    "-machine q35 -drive -drive $SEED -pidfile $M/qemu.pid -daemonize " "  every other argument reaches QEMU unchanged"

reset
"$WRAP" qemu-system-x86_64 -drive "$DRIVE" -drive "$DRIVE1" -daemonize
check_eq "$(grep -c 'flth-boot-overlay\..*\.qcow2,discard=unmap,detect-zeroes=unmap,cache=none$' "$FAKE_LOG/qemu-args")|$(wc -l < "$FAKE_LOG/qemu-img" | tr -d ' ')" "2|2" \
    "each disposable disk gets an overlay of its own"
check_contains "$(cat "$FAKE_LOG/qemu-img")" "-b $M/linked-box-1.img" "  backed by its own disk"
check_eq "$(leftovers)" "" "  and both are gone afterwards"

# --- Nothing to replace: QEMU runs as given ----------------------------------
reset
"$WRAP" qemu-system-x86_64 -drive "if=virtio,id=disk0,format=qcow2,file=$M/linked-box.img" -daemonize
check_eq "$(sed -n 2p "$FAKE_LOG/qemu-args")|$([ -e "$FAKE_LOG/qemu-img" ] && echo made)" \
    "if=virtio,id=disk0,format=qcow2,file=$M/linked-box.img|" "a disk that is not disposable is passed through, and no overlay is made"

# --- Every exit path removes the overlay ------------------------------------
reset
FAKE_QEMU_RC=3 "$WRAP" qemu-system-x86_64 -drive "$DRIVE" -daemonize
check_eq "$?" 3 "a QEMU that fails to start fails the wrapper with its status"
check_contains "$(cat "$FAKE_LOG/qemu-files")" "present $M/flth-boot-overlay." "  after it was given an overlay"
check_eq "$(leftovers)" "" "  and the overlay is removed"

reset
out="$(FAKE_QEMU_IMG_FAIL=1 "$WRAP" qemu-system-x86_64 -drive "$DRIVE" -daemonize 2>&1)"
check_eq "$?" 1 "an overlay qemu-img cannot make fails the boot"
check_eq "$([ -e "$FAKE_LOG/qemu-args" ] && echo started)" "" "  before QEMU starts"
check_eq "$(leftovers)" "" "  and leaves no file behind"
check_contains "$out" "qemu-img: failed" "  saying what qemu-img said"

reset
out="$("$WRAP" qemu-system-x86_64 -drive "$DRIVE" 2>&1)"
check_eq "$?" 1 "a QEMU without -daemonize is refused: there would be no moment to unlink its overlay"
check_contains "$out" "-daemonize" "  saying so"
check_eq "$([ -e "$FAKE_LOG/qemu-args" ] && echo started)$(leftovers)" "" "  without starting QEMU or leaving a file"

reset
: > "$M/flth-boot-overlay.stale123.qcow2"
"$WRAP" qemu-system-x86_64 -drive "$DRIVE" -daemonize
check_eq "$(leftovers)" "" "an overlay an interrupted boot left beside the disk is removed by the next"

out="$("$WRAP" 2>&1)"
check_eq "$?" 2 "without a QEMU binary the wrapper says how it is used"
check_contains "$out" "usage:" "  with its usage"

finish qemu-boot-overlay
