#!/usr/bin/env bash
#
# host-tools.sh — check this host can run the test VM, and say exactly
# what to install when it cannot.
#
#   host-tools.sh           report every requirement, exit 1 if any is missing
#   host-tools.sh --quiet   print nothing when all is present
#
# It installs nothing. What it prints is the command that fixes each gap
# (a Homebrew formula on macOS, a Debian package on Linux), so a new
# machine learns what it needs from the harness rather than from an
# engine error.
#
# The guest architecture is the host's: arm64 guests on Apple Silicon
# and arm64 Linux, x86_64 guests on x86_64 Linux. TCG is an explicit opt-in
# on any of them, and FLTH_GUEST_ARCH then picks either architecture.
set -uo pipefail

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

missing=0
report=()

need() {
    # need <what> <why> <install>
    report+=("  missing: $1")
    report+=("           $2")
    report+=("           install: $3")
    missing=$((missing + 1))
}

have() { command -v "$1" >/dev/null 2>&1; }


# The oldest virtiofsd the macOS path works with. Before it, the macOS
# port read an arm64 guest's open flags with x86_64's values: the guest's
# O_DIRECT became O_DIRECTORY, so every direct-I/O open of a shared file
# failed with ENOTDIR (christhomas/virtiofsd#3, released in v1.14.0).
VIRTIOFSD_MIN=1.14.0

# The oldest macOS port release the macOS path works with. Before it, a file
# whose first hard link was removed could not be opened through another, and
# one whose first name another file was renamed over opened that other file
# (christhomas/virtiofsd#9). Its --version prints upstream's 1.14.0 like the
# build before it, so the release is read from --port-version, which builds
# from 1.14.0.2 print; one that does not know the flag is older (#276).
VIRTIOFSD_PORT_MIN=1.14.0.1

# The oldest virtiofsd the Linux path works with: upstream's own release, not
# the macOS port. Every release before it panics in setxattr on an extended
# attribute name that is not UTF-8, and the guest's request is never answered,
# so the call hangs (#274). Ubuntu 24.04 packages 1.10.0.
VIRTIOFSD_LINUX_MIN=1.14.0

# The oldest forwarder plugin that stops what it starts. Before it, a watcher
# outlives its VM with nothing left to end it (#164), and a host that boots VMs all
# day collects them.
NOTIFY_FORWARDER_MIN=0.7.7

version_at_least() {
    # version_at_least <have> <want>: numeric, component by component, so
    # 1.14.0.1 is newer than 1.14.0 and 1.9 is older than 1.14.
    awk -v have="$1" -v want="$2" 'BEGIN {
        nh = split(have, h, "."); nw = split(want, w, ".")
        n = nh > nw ? nh : nw
        for (i = 1; i <= n; i++) {
            if (h[i] !~ /^[0-9]*$/ || w[i] !~ /^[0-9]*$/) exit 1
            if (h[i] + 0 > w[i] + 0) exit 0
            if (h[i] + 0 < w[i] + 0) exit 1
        }
        exit 0
    }'
}

check_vagrant() {
    local install="$1" version
    # Perl picks the SSH forward port at boot (#49); bash cannot bind one.
    have perl || need "perl" "picks a free host port for the VM's SSH forward" "it ships with every macOS and Debian base install"
    # The qemu engine (lib/engine-qemu.sh) runs QEMU itself.
    [ "${FLTH_ENGINE:-vagrant}" != qemu ] || return 0
    if ! have vagrant; then
        need "vagrant (2.4 or newer)" "drives the VM" "$install"
        return
    fi
    version="$(vagrant --version 2>/dev/null | awk '{print $2}')"
    if ! printf '%s\n' "$version" | awk -F. '$1 > 2 || ($1 == 2 && $2 >= 4) { ok = 1 } END { exit !ok }'; then
        need "vagrant 2.4 or newer (found '${version:-unreadable}')" "older releases are untested with the QEMU provider" "$install"
    fi
}

check_macos() {
    if [ "$(uname -m)" != arm64 ]; then
        need "an Apple Silicon Mac" "the macOS path runs arm64 guests under HVF" "(not installable)"
        return
    fi
    if ! have brew; then
        need "homebrew" "installs the hypervisor and the sharing daemon" "see https://brew.sh"
        return
    fi
    check_vagrant "brew install --cask hashicorp/tap/hashicorp-vagrant"
    local f
    for f in qemu virtiofsd; do
        # `brew list`, not `command -v`: a stock qemu satisfies PATH while
        # lacking the patches this path depends on.
        brew list --formula "$f" >/dev/null 2>&1 ||
            need "$f (antimatter-studios tap)" "the macOS VM needs the tap's build" "brew install antimatter-studios/tap/$f"
    done
    if brew list --formula virtiofsd >/dev/null 2>&1; then
        # The last field: with several versions kept, brew lists the newest
        # last. A formula revision (`_1`) is the tap's, not the release's.
        local v
        v="$(brew list --versions virtiofsd 2>/dev/null | awk 'NF > 1 { sub(/_[0-9]+$/, "", $NF); print $NF }')"
        if [ -z "$v" ] || ! version_at_least "$v" "$VIRTIOFSD_MIN"; then
            need "virtiofsd $VIRTIOFSD_MIN or newer (found '${v:-unreadable}')" \
                "older builds read an arm64 guest's O_DIRECT as O_DIRECTORY, so a direct-I/O open of a shared file fails with ENOTDIR" \
                "brew upgrade antimatter-studios/tap/virtiofsd"
        fi
    fi
    if brew list --formula virtiofsd >/dev/null 2>&1; then
        # The virtiofsd the engine would start, which FLTH_VIRTIOFSD may name.
        local vfs port
        if ! vfs="$(engine_virtiofsd)"; then
            need "virtiofsd port release $VIRTIOFSD_PORT_MIN or newer" \
                "serves each run's tree to the guest, and none is on PATH (FLTH_VIRTIOFSD names another)" \
                "brew update && brew upgrade antimatter-studios/tap/virtiofsd"
        else
            port="$("$vfs" --port-version 2>/dev/null)" || port=""
            port="$(printf '%s\n' "$port" | awk 'NR == 1 && NF == 1 && $1 ~ /^[0-9]+(\.[0-9]+)*$/ { print $1 }')"
            if [ -z "$port" ] || ! version_at_least "$port" "$VIRTIOFSD_PORT_MIN"; then
                need "virtiofsd port release $VIRTIOFSD_PORT_MIN or newer (found '${port:-no --port-version}' at $vfs)" \
                    "older builds cannot open a hard-linked file once its first name is removed, and open another file once one is renamed over it (christhomas/virtiofsd#9)" \
                    "brew update && brew upgrade antimatter-studios/tap/virtiofsd"
            fi
        fi
    fi
    if have vagrant; then
        local p plugins said rc=0
        # Its errors are kept with its list: every read below is anchored on a
        # plugin's name at the start of a line, and a failure needs them (#261).
        plugins="$(vagrant plugin list 2>&1)" || rc=$?
        if [ "$rc" -ne 0 ]; then
            # A list that could not be read says nothing about what is installed.
            said="$(printf '%s\n' "$plugins" | head -n 5 | tr '\n' ' ' | sed 's/ *$//')"
            need "a working 'vagrant plugin list'" \
                "it failed (exit $rc), so which plugins are installed is unknown: ${said:-it printed nothing}" \
                "run 'vagrant plugin list' to see why; 'vagrant plugin repair' rebuilds a broken plugin set"
            return
        fi
        for p in vagrant-qemu-christhomas vagrant-notify-forwarder-christhomas; do
            printf '%s\n' "$plugins" | grep "^$p " >/dev/null ||
                need "$p" "the macOS QEMU provider and its required companion" "vagrant plugin install $p"
        done
        v="$(printf '%s\n' "$plugins" | sed -n 's/^vagrant-notify-forwarder-christhomas (\([0-9][0-9.]*\)[,)].*/\1/p')"
        if printf '%s\n' "$plugins" | grep '^vagrant-notify-forwarder-christhomas ' >/dev/null &&
            { [ -z "$v" ] || ! version_at_least "$v" "$NOTIFY_FORWARDER_MIN"; }; then
            need "vagrant-notify-forwarder-christhomas $NOTIFY_FORWARDER_MIN or newer (found '${v:-unreadable}')" \
                "older releases leave a watcher running for every folder of every VM after it stops" \
                "vagrant plugin update vagrant-notify-forwarder-christhomas"
        fi
        # The box is not checked for: it is published as a public GitHub
        # release, which the Vagrantfile names as its URL, so the first
        # boot on a Mac fetches it (#8).
    fi
    # Under TCG a Mac boots the Debian cloud box of either architecture: the
    # emulator for it, and for an arm64 guest the UEFI firmware Homebrew's QEMU
    # ships (FLTH_QEMU_DIR names another directory).
    if [ "${FLTH_ACCELERATOR:-}" = tcg ]; then
        local arch="${FLTH_GUEST_ARCH:-aarch64}" fw f
        have "qemu-system-$arch" ||
            need "qemu-system-$arch" "emulates the $arch guest under TCG" "brew install antimatter-studios/tap/qemu"
        if [ "$arch" = aarch64 ]; then
            fw="${FLTH_QEMU_DIR:-/opt/homebrew/share/qemu}"
            for f in edk2-aarch64-code.fd edk2-arm-vars.fd; do
                [ -r "$fw/$f" ] || need "$fw/$f" "UEFI firmware for the arm64 guest under TCG (FLTH_QEMU_DIR names another directory)" "brew install antimatter-studios/tap/qemu"
            done
        fi
    fi
}

# The virtiofsd the engine starts, in its order of choice
# (engine_vagrant_virtiofsd in lib/engine-vagrant.sh; tests/host-tools-linux.sh
# holds the two to the same order).
engine_virtiofsd() {
    local candidate
    for candidate in "${FLTH_VIRTIOFSD:-}" "$(command -v virtiofsd 2>/dev/null || true)" \
        /usr/libexec/virtiofsd /usr/lib/qemu/virtiofsd; do
        [ -n "$candidate" ] && [ -x "$candidate" ] && { printf '%s\n' "$candidate"; return 0; }
    done
    return 1
}

check_linux() {
    local arch qemu pkg kvm="/dev/kvm"
    arch="${FLTH_GUEST_ARCH:-$(uname -m)}"
    case "$arch" in
        aarch64 | arm64) qemu="qemu-system-aarch64"; pkg="qemu-system-arm" ;;
        x86_64) qemu="qemu-system-x86_64"; pkg="qemu-system-x86" ;;
        *) need "a supported CPU (aarch64 or x86_64, found $arch)" "guests run at the host's architecture" "(not installable)"; return ;;
    esac
    check_vagrant "HashiCorp's apt repository (x86_64), or Vagrant 2.4.x from source on arm64 — see README 'Host setup'"
    have "$qemu" || need "$qemu" "the hypervisor" "apt-get install $pkg"
    have qemu-img || need "qemu-img" "creates the VM's disk overlay" "apt-get install qemu-utils"
    # Each run's tree is attached to the running guest over virtiofs (#222), by
    # the virtiofsd the engine would start.
    local vfs v vfs_install
    vfs_install="upstream's release build: in CI, the install-virtiofsd action (README 'CI and automated merging'); elsewhere, built from upstream's v$VIRTIOFSD_LINUX_MIN as README 'Host setup' shows, on PATH or named in FLTH_VIRTIOFSD"
    if ! vfs="$(engine_virtiofsd)"; then
        need "virtiofsd $VIRTIOFSD_LINUX_MIN or newer" "serves each run's tree to the guest (FLTH_VIRTIOFSD names another)" "$vfs_install"
    else
        v="$("$vfs" --version 2>/dev/null | awk 'NR == 1 && $1 == "virtiofsd" && $2 ~ /^[0-9]/ { print $2 }')"
        if [ -z "$v" ] || ! version_at_least "$v" "$VIRTIOFSD_LINUX_MIN"; then
            need "virtiofsd $VIRTIOFSD_LINUX_MIN or newer (found '${v:-unreadable}' at $vfs)" \
                "each release before it panics in setxattr on an extended attribute name that is not UTF-8, and the guest's call never returns (#274)" \
                "$vfs_install"
        fi
    fi
    if [ "${FLTH_ENGINE:-vagrant}" = qemu ]; then
        # The qemu engine falls back to TCG, and says so at boot.
        :
    elif [ "${FLTH_ACCELERATOR:-}" != tcg ]; then
        if [ ! -e "$kvm" ]; then
            need "$kvm" "hardware acceleration for the default Linux guest" "enable KVM for this host (kvm module / nested virtualisation)"
        elif [ ! -r "$kvm" ] || [ ! -w "$kvm" ]; then
            need "read-write access to $kvm" "hardware acceleration for the default Linux guest" "add $(id -un) to the kvm group, then log in again"
        fi
    fi
    if [ "$qemu" = qemu-system-aarch64 ]; then
        local f
        for f in "${FLTH_FIRMWARE_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}" "${FLTH_FIRMWARE_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"; do
            [ -r "$f" ] || need "$f" "UEFI firmware for the arm64 guest (FLTH_FIRMWARE_CODE / FLTH_FIRMWARE_VARS override the paths)" "apt-get install qemu-efi-aarch64"
        done
    fi
    # The stock vagrant-qemu plugin is checked by the Vagrantfile itself,
    # which can see a plugin loaded through a bundler Gemfile as well as
    # one from `vagrant plugin install`; `vagrant plugin list` cannot.
}

host="$(uname -s)"
case "${FLTH_ACCELERATOR:-}" in
    '' | tcg) ;;
    *) echo "host tools: set FLTH_ACCELERATOR=tcg for software emulation, or leave it unset for the host's default." >&2; exit 1 ;;
esac
case "${FLTH_GUEST_ARCH:-}:${FLTH_ACCELERATOR:-}:$(uname -m)" in
    :* | x86_64:*:x86_64 | aarch64:*:aarch64 | aarch64:*:arm64 | x86_64:tcg:* | aarch64:tcg:*) ;;
    *) echo "host tools: FLTH_GUEST_ARCH=${FLTH_GUEST_ARCH} must be x86_64 or aarch64, and one of another architecture needs FLTH_ACCELERATOR=tcg." >&2; exit 1 ;;
esac

case "$host" in
    Darwin) check_macos ;;
    Linux) check_linux ;;
    *) need "macOS or Linux (found $(uname -s))" "the only hosts this harness drives" "(not installable)" ;;
esac

if [ "$missing" -eq 0 ]; then
    [ "$QUIET" = 1 ] || echo "host tools: all present ($(uname -s) $(uname -m))"
    exit 0
fi
echo "host tools: $missing requirement(s) missing on $(uname -s) $(uname -m):" >&2
printf '%s\n' "${report[@]}" >&2
exit 1
