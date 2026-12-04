#!/usr/bin/env bash
#
# qemu-boot-overlay.sh <qemu-system-ARCH> <QEMU arguments...>
#
# A DISPOSABLE BOOT'S WRITES OUT OF THE HOST PAGE CACHE (FLTH_DIRECT_OVERLAY=1).
# The Vagrantfile names this as the provider's QEMU binary. It runs QEMU with
# the arguments it was given, except that each disk opened `snapshot=on` is
# given an overlay of its own instead: a qcow2 file backed by that disk, made
# beside it, attached with cache=none (O_DIRECT) and gone as soon as QEMU has
# it open.
#
# Why: QEMU's own snapshot=on overlay is a temporary file opened with the
# host's default caching (QEMU block.c, bdrv_append_temp_snapshot), so every
# block the guest writes sits in the host page cache as well, charged to the
# memory cgroup of whatever started the boot. A suite that writes a few GiB
# took a CI job to its memory ceiling that way; with this overlay the same job
# peaked at under 1 GiB.
#
# What does not change: the disk is still never written (the overlay is its
# only writer), discard=unmap still gives freed clusters back as holes, and
# the overlay is unlinked once QEMU has it open, so it goes when QEMU exits,
# however it exits. QEMU is started with -daemonize, whose parent returns only
# once the guest's devices are open; that return is when the files are
# unlinked. A failure before that removes them too (EXIT trap).
#
# The overlay is made beside the disk, in the machine's own directory: the
# harness finds this machine's QEMU by that directory in its command line
# (engine_vagrant_kill_qemu, scripts/qemu-artifacts.rb).
#
# cache=none needs a filesystem that takes O_DIRECT. tmpfs does not, and QEMU
# then refuses to start, naming the file; leave FLTH_DIRECT_OVERLAY unset there.
set -euo pipefail

if [ "$#" -lt 1 ]; then
    echo "qemu-boot-overlay: usage: qemu-boot-overlay.sh <qemu-system-ARCH> <QEMU arguments...>" >&2
    exit 2
fi
qemu="$1"
shift

# What a disposable disk looks like on the provider's command line
# (vagrant-qemu driver.rb): <prefix>,format=qcow2,file=<disk>,snapshot=on,discard=unmap
suffix=",snapshot=on,discard=unmap"
marker=",format=qcow2,file="

overlays=()
cleanup() {
    if [ "${#overlays[@]}" -gt 0 ]; then
        rm -f -- "${overlays[@]}"
    fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

daemonize=0
for arg; do
    [ "$arg" = -daemonize ] && daemonize=1
done

args=()
for arg; do
    case "$arg" in
        *"$marker"*"$suffix")
            if [ "$daemonize" != 1 ]; then
                echo "qemu-boot-overlay: QEMU is not started with -daemonize, so there is no moment" \
                    "to unlink the boot overlay; refusing rather than leaving it on disk" >&2
                exit 1
            fi
            prefix="${arg%%"$marker"*}"
            disk="${arg#*"$marker"}"
            disk="${disk%"$suffix"}"
            case "$disk" in
                *,*)
                    echo "qemu-boot-overlay: cannot read the disk path out of: $arg" >&2
                    exit 1
                    ;;
            esac
            dir="$(dirname -- "$disk")"
            # Only an `up` that died between making a file and unlinking it can
            # leave one here: QEMU's own file is already unlinked, and the
            # machine's lock lets one `up` run at a time.
            rm -f -- "$dir"/flth-boot-overlay.*.qcow2
            overlay="$(mktemp "$dir/flth-boot-overlay.XXXXXXXX")"
            overlays+=("$overlay" "$overlay.qcow2")
            mv -f -- "$overlay" "$overlay.qcow2"
            overlay="$overlay.qcow2"
            qemu-img create -q -f qcow2 -F qcow2 -b "$disk" "$overlay"
            # detect-zeroes=unmap: a block of zeroes the guest writes becomes a
            # hole in the overlay instead of written clusters.
            arg="$prefix${marker}$overlay,discard=unmap,detect-zeroes=unmap,cache=none"
            ;;
    esac
    args+=("$arg")
done

if [ "${#overlays[@]}" -eq 0 ]; then
    exec "$qemu" "$@"
fi
"$qemu" "${args[@]}"
