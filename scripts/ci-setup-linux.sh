#!/usr/bin/env bash
#
# ci-setup-linux.sh — make a hosted x86_64 Linux CI runner able to boot
# the VM: accelerator access, QEMU, Vagrant from HashiCorp's apt
# repository, and the stock vagrant-qemu plugin, all pinned.
#
#   ci-setup-linux.sh                    set the runner up
#   ci-setup-linux.sh --box-cache-key    print the box cache key only; changes nothing
#   ci-setup-linux.sh --add-box          fetch the pinned amd64 box into Vagrant's cache
#
# The harness's own CI runs it (through .github/actions/install-vagrant-qemu)
# and so does every consumer's, from its sibling checkout:
#
#   - run: ../fs-linux-test-harness/scripts/ci-setup-linux.sh
#     id: vm-host
#   - uses: actions/cache/restore@v4
#     with:
#       path: ~/.vagrant.d/boxes
#       key: ${{ steps.vm-host.outputs.box-cache-key }}
#
# Restore only, in jobs that run in the merge queue: an entry a queue run saves
# sits on its own ref, which no other queue run can read. Save the entry from
# main instead, with actions/cache/save under the same key, on every push and
# on a schedule, as the harness's own .github/workflows/box-cache.yml does
# (#148).
#
# virtiofsd comes first, from the harness's install-virtiofsd action (upstream's
# release build; the distribution's is too old, #274):
#
#   - uses: antimatter-studios/fs-linux-test-harness/.github/actions/install-virtiofsd@<the harness tag this checkout pins>
#
# One implementation, so a consumer cannot drift from the setup the
# harness proves in its own smoke job.
#
# Under GitHub Actions it writes `box-cache-key` to $GITHUB_OUTPUT: the
# box and version the Vagrantfile pins, and the guest architecture, so a
# cache is never restored for a different box.
#
# Environment (defaults are the pins the harness is tested with):
#   FLTH_ACCELERATOR            tcg to opt into software emulation
#   FLTH_VAGRANT_VERSION        2.4.9
#   FLTH_VAGRANT_QEMU_VERSION   0.6.3
#   FLTH_APT_TIMEOUT            240: the seconds each apt-get attempt may take
#                               before it is cut off (lib/apt.sh)
#   FLTH_APT_ATTEMPTS           3: the attempts each apt-get call makes before
#                               it fails naming itself (lib/apt.sh)
#   FLTH_APT_SOURCES            the Ubuntu-only lists to read and switch on a stall
#                               (default: /etc/apt/sources.list.d/ubuntu.sources)
#   FLTH_APT_MIRRORS            archive.ubuntu.com, then mirrors.edge.kernel.org:
#                               the mirrors an attempt after a stall moves to
#   FLTH_VM_GUEST               the guest whose box is cached: the consumer's
#                               `[vm] guest`, read from the config found from
#                               the working directory, or debian-12 without one
#
# It uses sudo and apt-get and changes the machine: it is for disposable
# CI runners, not for a workstation (see README "Host setup").
set -euo pipefail

VAGRANT_VERSION="${FLTH_VAGRANT_VERSION:-2.4.9}"
VAGRANT_QEMU_VERSION="${FLTH_VAGRANT_QEMU_VERSION:-0.6.3}"
HARNESS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/apt.sh
. "$HARNESS/scripts/lib/apt.sh"

# The guest whose box this runner caches: FLTH_VM_GUEST, else the
# consumer's `[vm] guest`, else debian-12, every guest's default.
ci_guest() {
    if [ -n "${FLTH_VM_GUEST:-}" ]; then
        echo "$FLTH_VM_GUEST"
        return
    fi
    local config
    # shellcheck source=lib/config.sh
    . "$HARNESS/scripts/lib/config.sh"
    if config="$(flth_find_config 2>/dev/null)" && flth_config_load "$config" 2>/dev/null; then
        echo "$CFG_vm_guest"
    else
        echo debian-12
    fi
}

# Read the same pin the Vagrantfile uses, for both the cache key and prefetch.
box_version() {
    local guest="$1" version
    version="$(grep -F "\"$guest\" => [\"cloud-image/$guest\", " "$HARNESS/vagrant/Vagrantfile" \
        | sed -n 's/.*=> \["cloud-image\/[^"]*", "\([^"]*\)"\].*/\1/p')" || true
    if [ -z "$version" ]; then
        echo "ci-setup-linux: could not read the pinned Linux box for $guest from vagrant/Vagrantfile" >&2
        return 1
    fi
    printf '%s\n' "$version"
}

box_arch() {
    case "${FLTH_GUEST_ARCH:-x86_64}" in
        aarch64) echo arm64 ;;
        *) echo amd64 ;;
    esac
}

box_cache_key() {
    local guest version
    guest="$(ci_guest)"
    version="$(box_version "$guest")" || return 1
    printf 'vagrant-box-cloud-image-%s-%s-%s\n' "$guest" "$version" "$(box_arch)"
}

add_box() {
    local guest version arch output rc=0
    guest="$(ci_guest)"
    version="$(box_version "$guest")" || return
    arch="$(box_arch)"
    output="$(VAGRANT_NO_COLOR=1 vagrant box add --box-version "$version" --provider libvirt \
        --architecture "$arch" "$HARNESS/vagrant/boxes/$guest.json" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        printf '%s\n' "$output"
        return 0
    fi

    # Vagrant checks name, version, provider and architecture before fetching.
    # This error also covers another process installing the same box first.
    if grep -Fq "The box you're attempting to add already exists." <<<"$output"; then
        printf 'The pinned %s box %s (libvirt, %s) is already installed.\n' "$guest" "$version" "$arch"
        return 0
    fi
    printf '%s\n' "$output" >&2
    return "$rc"
}

case "${1:-}" in
    --box-cache-key)
        box_cache_key
        exit
        ;;
    --add-box)
        add_box
        exit
        ;;
esac

if [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != x86_64 ]; then
    echo "ci-setup-linux: for x86_64 Linux CI runners; this is $(uname -s) $(uname -m)." >&2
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
if [ "$(box_arch)" = arm64 ]; then
    qemu="qemu-system-aarch64"
    qemu_packages=(qemu-system-arm qemu-efi-aarch64 qemu-utils)
else
    qemu="qemu-system-x86_64"
    qemu_packages=(qemu-system-x86 qemu-utils)
fi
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

group "Vagrant $VAGRANT_VERSION and vagrant-qemu $VAGRANT_QEMU_VERSION"
if ! vagrant --version 2>/dev/null | grep -x "Vagrant $VAGRANT_VERSION" >/dev/null; then
    curl -fsSL https://apt.releases.hashicorp.com/gpg |
        sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
    hashicorp_list="$apt_scope/hashicorp.list"
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
        > "$hashicorp_list"
    # Explicit vendor source for the pinned Vagrant package. Refresh it alone,
    # then allow Ubuntu dependencies during the install.
    FLTH_APT_SOURCES=/dev/null FLTH_APT_SOURCE_PARTS=- FLTH_APT_SOURCE_LIST="$hashicorp_list" \
        flth_apt "HashiCorp's package index" update -qq
    FLTH_APT_SOURCE_LIST="$hashicorp_list"
    flth_apt "Vagrant $VAGRANT_VERSION" install -y -qq "vagrant=${VAGRANT_VERSION}-*"
fi
vagrant --version
if ! vagrant plugin list 2>/dev/null | grep "^vagrant-qemu ($VAGRANT_QEMU_VERSION" >/dev/null; then
    vagrant plugin install vagrant-qemu --plugin-version "$VAGRANT_QEMU_VERSION"
fi
vagrant plugin list
endgroup

key="$(box_cache_key)"
echo "box cache key: $key"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "box-cache-key=$key" >> "$GITHUB_OUTPUT"
fi
"$HARNESS/scripts/host-tools.sh"
