#!/usr/bin/env bash
#
# ci-setup-linux.sh — make a hosted x86_64 or arm64 Linux CI runner able to
# boot the VM: accelerator access and QEMU, both pinned.
#
#   ci-setup-linux.sh    set the runner up
#
# The harness's own CI runs it, and so does every consumer's, from its sibling
# checkout:
#
#   - run: ../fs-linux-test-harness/scripts/ci-setup-linux.sh
#
# A guest's disk comes from the pin its engine reads (guest-disks/<guest>-
# <arch>.json, or run-profiles/<profile>-disk.json), so nothing here downloads
# or caches a box.
#
# virtiofsd comes first, from the harness's install-virtiofsd action (upstream's
# release build; the distribution's is too old, #274):
#
#   - uses: antimatter-studios/fs-linux-test-harness/.github/actions/install-virtiofsd@<the harness tag this checkout pins>
#
# One implementation, so a consumer cannot drift from the setup the
# harness proves in its own smoke job.
#
# Environment (defaults are the pins the harness is tested with):
#   FLTH_ACCELERATOR            tcg to opt into software emulation
#   FLTH_APT_TIMEOUT            240: the seconds each apt-get attempt may take
#                               before it is cut off (lib/apt.sh)
#   FLTH_APT_ATTEMPTS           3: the attempts each apt-get call makes before
#                               it fails naming itself (lib/apt.sh)
#   FLTH_APT_SOURCES            the Ubuntu-only lists to read and switch on a stall
#                               (default: /etc/apt/sources.list.d/ubuntu.sources)
#   FLTH_APT_MIRRORS            archive.ubuntu.com, then mirrors.edge.kernel.org:
#                               the mirrors an attempt after a stall moves to
#   FLTH_GUEST_ARCH              aarch64 to prepare for an emulated arm guest
#   FLTH_ENGINE                 qemu, the only engine this setup prepares: unset
#                               becomes qemu, here and in $GITHUB_ENV (#416)
#
# It uses sudo and apt-get and changes the machine: it is for disposable
# CI runners, not for a workstation (see README "Host setup").
set -euo pipefail

HARNESS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/apt.sh
. "$HARNESS/scripts/lib/apt.sh"

host_arch="$(uname -m)"
case "$host_arch" in
    arm64) host_arch=aarch64 ;;
    x86_64 | aarch64) ;;
    *)
        echo "ci-setup-linux: for x86_64 or arm64 Linux CI runners; this is $(uname -s) $(uname -m)." >&2
        echo "                Other hosts: README 'Host setup'." >&2
        exit 1
        ;;
esac
if [ "$(uname -s)" != Linux ]; then
    echo "ci-setup-linux: for Linux CI runners; this is $(uname -s) $(uname -m)." >&2
    echo "                Other hosts: README 'Host setup'." >&2
    exit 1
fi

group() { [ -n "${GITHUB_ACTIONS:-}" ] && echo "::group::$1" || echo "== $1"; }
endgroup() { [ -z "${GITHUB_ACTIONS:-}" ] || echo "::endgroup::"; }

configure_kvm() {
    group "KVM access"
    # The hosted image ships /dev/kvm as root:kvm 0660. The udev rule covers a
    # later re-creation of the node; on the 2026-09 image the trigger did not
    # change the existing node (and /etc/udev/rules did not exist), so the
    # mode is also set directly. Checked afterwards rather than assumed.
    if [ ! -e /dev/kvm ]; then
        echo "ci-setup-linux: this runner has no /dev/kvm; use FLTH_ACCELERATOR=tcg for software emulation." >&2
        exit 1
    fi
    # The host can briefly expose the node before applying its udev rule.
    kvm_ready() { [ -r /dev/kvm ] && [ -w /dev/kvm ]; }
    for ((attempt = 0; attempt < 20; attempt++)); do
        kvm_ready && break
        sleep 0.5
    done
    if ! kvm_ready; then
        # Runner pods rely on the host's rule and cannot administer its udev.
        if ! sudo udevadm control --ping >/dev/null 2>&1; then
            echo "ci-setup-linux: runner ${RUNNER_NAME:-$(hostname)} has no read-write /dev/kvm and cannot contact udevd" >&2
            ls -l /dev/kvm >&2
            exit 1
        fi
        sudo mkdir -p /etc/udev/rules
        echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' |
            sudo tee /etc/udev/rules/99-kvm4all.rules >/dev/null
        sudo udevadm control --reload-rules
        sudo udevadm trigger --name-match=kvm
        sudo chmod 0666 /dev/kvm
    fi
    ls -l /dev/kvm
    if ! kvm_ready; then
        echo "ci-setup-linux: /dev/kvm is not read-write for $(id -un)" >&2
        exit 1
    fi
    endgroup
}

case "${FLTH_ACCELERATOR:-}" in
    tcg) ;;
    '') configure_kvm ;;
    *) echo "ci-setup-linux: set FLTH_ACCELERATOR=tcg or leave it unset for KVM." >&2; exit 1 ;;
esac

group "QEMU"
# The runner image carries other vendors' source lists. Give apt a directory
# containing only our Ubuntu lists. Links keep mirror switches visible to apt.
ubuntu_sources="$(flth_apt_sources)"
if [ -z "$ubuntu_sources" ]; then
    echo "ci-setup-linux: Ubuntu source list is missing: ${FLTH_APT_SOURCES:-/etc/apt/sources.list.d/ubuntu.sources}" >&2
    exit 1
fi
apt_scope="$(mktemp -d)"
trap 'rm -rf "$apt_scope"' EXIT
FLTH_APT_SOURCE_PARTS="$apt_scope/ubuntu"
FLTH_APT_SOURCE_LIST=-
mkdir "$FLTH_APT_SOURCE_PARTS"
source_number=0
while IFS= read -r source; do
    source_number=$((source_number + 1))
    ln -s "$(cd "$(dirname "$source")" && pwd -P)/$(basename "$source")" \
        "$FLTH_APT_SOURCE_PARTS/$source_number-${source##*/}"
done <<< "$ubuntu_sources"

# Each apt-get retries, times out, is bounded and tried again after a stall
# (lib/apt.sh): a stalled mirror once held this group for 26 minutes,
# printing nothing (#77). The attempt after a stall uses another Ubuntu
# mirror, since a stall can outlast every fresh attempt on one (#200).
#
# A runner image that already has them reads no index: it is 23 s and a
# hundred megabytes of a job for an install with nothing to do.
guest_arch="${FLTH_GUEST_ARCH:-$host_arch}"
case "$guest_arch" in
    arm64 | aarch64)
        qemu="qemu-system-aarch64"
        qemu_packages=(qemu-system-arm qemu-utils)
        # The Pi box boots its own published kernel directly; Debian arm64 guests
        # need UEFI firmware.
        [ "${FLTH_GUEST_BOX:-}" = rpi ] || qemu_packages+=(qemu-efi-aarch64)
        ;;
    x86_64)
        qemu="qemu-system-x86_64"
        qemu_packages=(qemu-system-x86 qemu-utils)
        ;;
    *)
        echo "ci-setup-linux: FLTH_GUEST_ARCH must be x86_64 or aarch64, got '$guest_arch'." >&2
        exit 1
        ;;
esac
qemu_installed() {
    local package
    for package in "${qemu_packages[@]}"; do
        [ "$(dpkg-query -W -f '${db:Status-Abbrev}' "$package" 2>/dev/null)" = "ii " ] || return 1
    done
}
# virtiofsd, which serves each run's tree to the guest (#222), is not the
# distribution's: Ubuntu packages 1.10.0, which panics in setxattr on an
# extended attribute name that is not UTF-8 (#274). The install-virtiofsd
# action installs upstream's 1.14.0 before this runs, and the host check at the
# end refuses anything older.
if ! qemu_installed || ! command -v ruby >/dev/null 2>&1; then
    flth_apt "the package index" update -qq
    if ! command -v ruby >/dev/null 2>&1; then
        flth_apt "Ruby" install -y -qq ruby
    fi
    if ! qemu_installed; then
        flth_apt "QEMU" install -y -qq --no-install-recommends "${qemu_packages[@]}"
    fi
fi
"$qemu" --version | sed -n 1p   # not head: SIGPIPE under pipefail
endgroup

group "Engine"
# The QEMU engine is the only engine (#355) and boots from a pin. An unset
# engine is made qemu here, for host-tools.sh and, through $GITHUB_ENV, every
# later step of the job (#416). Any other value is refused.
case "${FLTH_ENGINE:-qemu}" in
    qemu) ;;
    *)
        echo "ci-setup-linux: FLTH_ENGINE=$FLTH_ENGINE cannot boot here: qemu is the only engine (#355). Unset it, or set FLTH_ENGINE=qemu." >&2
        exit 1
        ;;
esac
export FLTH_ENGINE=qemu
[ -z "${GITHUB_ENV:-}" ] || echo "FLTH_ENGINE=qemu" >> "$GITHUB_ENV"
echo "engine: qemu"
endgroup

"$HARNESS/scripts/host-tools.sh"
