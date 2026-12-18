#!/usr/bin/env bash
# The ZFS disk trial installs the arm64 QEMU option ROM (#432).
# On Ubuntu 24.04 arm64, qemu-system-arm only Recommends ipxe-qemu, which
# provides efi-virtio.rom. With --no-install-recommends, the virtio-net-pci
# boot fails before the guest starts: `failed to find romfile "efi-virtio.rom"`
# in run 50301220636.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

trial="$REPO/.github/zfs-vm-disk-trial.sh"

# The trial's package selection for one architecture, run as the trial runs it.
packages_for() {
    local arch="$1" script="$2"
    sed -n '/^case "\$disk_arch" in$/,/^esac$/p' "$script" > "$SANDBOX/case.sh"
    # shellcheck disable=SC2034,SC1091  # case.sh reads disk_arch and machine
    ( disk_arch="$arch"; qemu_packages=(); machine=(); . "$SANDBOX/case.sh"; printf '%s\n' "${qemu_packages[*]}" )
}

has_ipxe() { case " $1 " in *" ipxe-qemu "*) echo yes ;; *) echo no ;; esac; }

arm64="$(packages_for arm64 "$trial")"
check_contains " $arm64 " " qemu-system-arm " "arm64 installs qemu-system-arm"
check_contains " $arm64 " " qemu-efi-aarch64 " "arm64 installs the UEFI firmware"
check_eq "$(has_ipxe "$arm64")" yes "arm64 installs ipxe-qemu, which provides efi-virtio.rom"

# The refusal, against a copy of what main had: the arm64 package list
# without ipxe-qemu.
sed 's/ ipxe-qemu//' "$trial" > "$SANDBOX/trial-no-ipxe.sh"
check_eq "$(has_ipxe "$(packages_for arm64 "$SANDBOX/trial-no-ipxe.sh")")" no \
    "an arm64 package list without ipxe-qemu is refused"

finish zfs-trial-qemu-packages
