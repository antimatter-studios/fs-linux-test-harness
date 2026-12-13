#!/usr/bin/env bash
#
# layer-build.sh -- build the guest layer for the consumer's guest, with a real VM.
#
#   FLTH_LAYER_DIR=<root> FLTH_LAYER_SETUP=<script> layer-build.sh
#
# Run from the consumer. The setup runs as root in a new guest with no /repo and no
# /share. The building machine is its own, under <root>, and is destroyed afterwards; the
# shared guest is not touched. scripts/guest-layer.sh says who may build.
set -uo pipefail

FLTH_HARNESS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
root="${FLTH_LAYER_DIR:?set FLTH_LAYER_DIR to the folder the layer goes in}"
setup="${FLTH_LAYER_SETUP:?set FLTH_LAYER_SETUP to the script that installs what the layer holds}"
[ "$(uname -s)" = Linux ] || { echo "layer-build: Linux hosts only" >&2; exit 1; }
[ -f "$setup" ] || { echo "layer-build: no setup script: $setup" >&2; exit 1; }
# Before anything is made or booted.
# shellcheck source=scripts/guest-layer.sh
. "$FLTH_HARNESS/scripts/guest-layer.sh"
layer_root "$root" || exit 1
machine="$(mktemp -d "$root/.machine.XXXXXX")" || exit 1
# The building machine keeps its own state, but not its own copy of the pinned
# base disk: the caller's cache already holds it, and that disk is read-only, so
# hard links share it (a copy when the two are on different filesystems). A
# damaged entry is replaced inside the machine, and the machine's cleanup drops
# only its links. Without this the build downloads the whole disk again: run
# 49161330087 fetched the same 429 MiB twice, the second time for 36 minutes at
# about 121 KB/s, and that was the rest of the job's budget.
if [ -d "${FLTH_CACHE_DIR:-}/published-disks" ]; then
    cp -al "$FLTH_CACHE_DIR/published-disks" "$machine/" 2>/dev/null ||
        cp -a "$FLTH_CACHE_DIR/published-disks" "$machine/"
fi
export FLTH_CACHE_DIR="$machine" FLTH_VM_LAYER_BUILD=1

# shellcheck source=scripts/lib/common.sh
. "$FLTH_HARNESS/scripts/lib/common.sh"
flth_load || exit 1
engine_prepare

built_down=0
cleanup() {
    [ "$built_down" = 1 ] || engine_down --force >/dev/null 2>&1
    engine_destroy >/dev/null 2>&1
    rm -rf "${machine:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# A boot that fails says what the guest printed, before the machine is destroyed.
step_boot() {
    engine_up --persist && return 0
    echo "layer-build: the boot failed; the end of the guest's console:" >&2
    tail -n 120 "$(engine_console_log)" 2>/dev/null | tr -d '\r' | sed 's/^/[console] /' >&2
    return 1
}
step_setup() {
    local payload
    payload="$(base64 < "$setup")" || return
    engine_run "set -euo pipefail
tmp=\"\$(mktemp)\"
printf '%s\n' '$payload' | base64 -d > \"\$tmp\"
export LAYER_SETUP_FILE=\"\$tmp\"
$(cat "$FLTH_HARNESS/vagrant/guest/layer-setup.sh")
rm -f \"\$tmp\""
}
# THE KEY THE ENGINE SEEDED IS TAKEN OUT TOO: a layer keeps the box's key and
# nothing else, so the one this build reached the guest with is named to the scrub.
step_scrub() {
    local seed=""
    seed="$(engine_seed_key 2>/dev/null)" || seed=""
    engine_run "export FLTH_LAYER_SEED_KEY='$seed'
$(cat "$FLTH_HARNESS/vagrant/guest/layer-scrub.sh")"
}
# Over the connection already open: the scrub removed the guest's host keys, so no new one
# can be made.
step_down() {
    engine_run 'sync; systemd-run --quiet --on-active=1s /usr/bin/systemctl poweroff' || return
    engine_vagrant_confirm_poweroff || return
    engine_down "" >&2 || return
    built_down=1
}
step_disk() { engine_layer_disk; }
export LAYER_BOOT=step_boot LAYER_SETUP=step_setup LAYER_SCRUB=step_scrub LAYER_DOWN=step_down LAYER_DISK=step_disk

pin="$(layer_box_pin "$CFG_vm_guest")" || { echo "layer-build: no pinned box for $CFG_vm_guest" >&2; exit 1; }
box="${pin% *}"
version="${pin#* }"
image="$(layer_box_image "$box" "$version")" || {
    echo "layer-build: no box image for $box $version: its catalogue entry or the download failed" >&2
    exit 1
}
key="$(layer_key "$box" "$version" box "$CFG_vm_disk" "$setup")" || exit 1
layer_build "$root" "$key" "$image"
