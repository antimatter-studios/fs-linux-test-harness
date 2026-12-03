#!/usr/bin/env bash
#
# late-writeback.sh -- have the guest keep what it writes in memory, and write
# out only what is still there later. Runs as root in the guest on every
# disposable boot.
#
# Linux writes a changed page out after 30 s, and commits its root filesystem
# every 5 s (ext4) or 30 s (btrfs). Both serve a machine that may lose power and
# wants its files back. A disposable guest's disk is thrown away with it, so a
# scratch image a test writes and deletes seconds later is written to the host's
# drive for nothing. With this, most of it is deleted before it is written.
#
# fsync, sync, O_SYNC and O_DIRECT are untouched: a test about durability gets
# the disk it asks for. Memory still bounds what waits: writeback starts when
# 30% of the available memory is changed pages, and writers wait at 60%.
#
# It does not stop the boot: a guest that writes more is still a guest that runs.
set -uo pipefail

set_vm() {
    local out
    if ! out="$(sysctl -q -w "vm.$1=$2" 2>&1)"; then
        echo "late-writeback: vm.$1 was not set, so the guest writes more: $out" >&2
    fi
}
set_vm dirty_background_ratio 30
set_vm dirty_ratio 60
set_vm dirty_expire_centisecs 60000
set_vm dirty_writeback_centisecs 6000

if ! out="$(mount -o remount,commit=600 / 2>&1)"; then
    echo "late-writeback: the root refused commit=600, so it commits as often as before: $out" >&2
fi
exit 0
