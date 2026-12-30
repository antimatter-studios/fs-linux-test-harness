#!/usr/bin/env bash
#
# host-tools.sh — scripts/host-tools.sh on a macOS host, with `uname`,
# `brew` stubbed so a Mac's answers can be given anywhere.
#
# What is pinned: host-tools.sh checks the macOS tools and virtiofsd releases.
#
# And a virtiofsd older than the release that decodes an arm64 guest's
# open flags is refused, with the command that upgrades it.
#
# And the virtiofsd the engine would start must be a port release with the
# hard-link fix (christhomas/virtiofsd#9, released in 1.14.0.1). Its --version
# prints upstream's 1.14.0 whether or not it has the fix, so the release is
# read from --port-version; a build without that flag predates it and is
# refused (#276).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

BIN="$SANDBOX/bin"
mkdir -p "$BIN"
printf '#!/bin/sh\ncase "$1" in -s) echo Darwin ;; -m) echo arm64 ;; esac\n' > "$BIN/uname"
# `brew list --versions virtiofsd` answers from a file; every other brew
# query says the formula is installed.
cat > "$BIN/brew" <<STUB
#!/bin/sh
case "\$* " in
    "list --versions virtiofsd "*) cat "$SANDBOX/virtiofsd-versions" ;;
esac
exit 0
STUB
# virtiofsd prints upstream's version, and its port release from a file; with
# no file it is a build from before --port-version, and answers as clap does.
cat > "$BIN/virtiofsd" <<STUB
#!/bin/sh
case "\$1" in
    --version) echo "virtiofsd 1.14.0" ;;
    --port-version)
        if [ -e "$SANDBOX/virtiofsd-port-version" ]; then
            cat "$SANDBOX/virtiofsd-port-version"
        else
            echo "error: unexpected argument '--port-version' found" >&2
            exit 2
        fi ;;
esac
exit 0
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
unset FLTH_VIRTIOFSD
echo 1.14.0.2 > "$SANDBOX/virtiofsd-port-version"
echo "virtiofsd 1.14.0" > "$SANDBOX/virtiofsd-versions"

out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 0 "a Mac with every tool is ready"
check_contains "$out" "all present (Darwin arm64)" "and says so"

# Under TCG a Mac boots the Debian cloud box of either architecture: it needs that
# emulator, and UEFI firmware for an arm64 guest, from FLTH_QEMU_DIR or Homebrew.
mkdir -p "$SANDBOX/fw"
: > "$SANDBOX/fw/edk2-aarch64-code.fd"
out="$(FLTH_ACCELERATOR=tcg FLTH_GUEST_ARCH=aarch64 FLTH_QEMU_DIR="$SANDBOX/fw" bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 1 "a Mac under TCG without the arm64 guest's firmware is not ready"
check_contains "$out" "$SANDBOX/fw/edk2-arm-vars.fd" "  and is told which file is missing"
printf '#!/bin/sh\nexit 0\n' > "$BIN/qemu-system-aarch64"
printf '#!/bin/sh\nexit 0\n' > "$BIN/qemu-system-x86_64"
chmod +x "$BIN/qemu-system-aarch64" "$BIN/qemu-system-x86_64"
: > "$SANDBOX/fw/edk2-arm-vars.fd"
out="$(FLTH_ACCELERATOR=tcg FLTH_GUEST_ARCH=aarch64 FLTH_QEMU_DIR="$SANDBOX/fw" bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 0 "a Mac under TCG with both is ready for an arm64 guest"
out="$(FLTH_ACCELERATOR=tcg FLTH_GUEST_ARCH=x86_64 FLTH_QEMU_DIR="$SANDBOX/none" bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 0 "and for an x86_64 guest, which boots SeaBIOS and needs no firmware"
rm -f "$SANDBOX/fw/edk2-aarch64-code.fd" "$SANDBOX/fw/edk2-arm-vars.fd"
out="$(FLTH_ACCELERATOR=tcg FLTH_GUEST_BOX=rpi FLTH_QEMU_DIR="$SANDBOX/none" bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 0 "the Pi box under TCG needs no UEFI firmware"
out="$(FLTH_GUEST_BOX=bogus bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 1 "an unknown FLTH_GUEST_BOX is refused"
check_contains "$out" "FLTH_GUEST_BOX must be debian or rpi" "  by name"
out="$(FLTH_GUEST_ARCH=x86_64 bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 1 "an x86_64 guest on a Mac without TCG is refused"
check_contains "$out" "needs FLTH_ACCELERATOR=tcg" "  saying what it needs"
rm -f "$BIN/qemu-system-aarch64" "$BIN/qemu-system-x86_64"


# virtiofsd before 1.14.0 read an arm64 guest's O_DIRECT as O_DIRECTORY.
for v in "1.13.8" "1.13.8-rc1" "1.9.0" "1.13.8 1.13.7" ""; do
    echo "virtiofsd $v" > "$SANDBOX/virtiofsd-versions"
    out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
    check_eq "$?" 1 "a Mac whose virtiofsd is '$v' is not ready"
    check_contains "$out" "missing: virtiofsd 1.14.0 or newer" "  naming the version it needs"
    check_contains "$out" "brew upgrade antimatter-studios/tap/virtiofsd" "  and the command that upgrades it"
done
for v in "1.14.0" "1.14.0.1" "1.14.0_1" "1.15.2" "2.0.0" "1.13.8 1.14.0"; do
    echo "virtiofsd $v" > "$SANDBOX/virtiofsd-versions"
    out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
    check_eq "$?" 0 "a Mac whose virtiofsd is '$v' is ready"
done

# The port release with the hard-link fix is 1.14.0.1, and --version cannot
# tell it from 1.14.0 (#276). A build that does not know --port-version is
# from before it, 1.14.0.1 included, and is refused.
echo "virtiofsd 1.14.0.1" > "$SANDBOX/virtiofsd-versions"
rm -f "$SANDBOX/virtiofsd-port-version"
out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 1 "a Mac whose virtiofsd has no --port-version is not ready"
check_contains "$out" "missing: virtiofsd port release 1.14.0.1 or newer" "  naming the release it needs"
check_contains "$out" "no --port-version" "  and that the build cannot name its release"
check_contains "$out" "at $BIN/virtiofsd" "  naming the virtiofsd it checked"
check_contains "$out" "brew upgrade antimatter-studios/tap/virtiofsd" "  and the command that upgrades it"
for v in "1.14.0" "1.13.8" "1.14" "garbled" ""; do
    echo "$v" > "$SANDBOX/virtiofsd-port-version"
    out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
    check_eq "$?" 1 "a Mac whose virtiofsd is port release '$v' is not ready"
    check_contains "$out" "missing: virtiofsd port release 1.14.0.1 or newer" "  naming the release it needs"
    check_contains "$out" "brew upgrade antimatter-studios/tap/virtiofsd" "  and the command that upgrades it"
done
for v in "1.14.0.1" "1.14.0.2" "1.14.1" "1.15.0.1" "2.0.0"; do
    echo "$v" > "$SANDBOX/virtiofsd-port-version"
    out="$(bash "$REPO/scripts/host-tools.sh" 2>&1)"
    check_eq "$?" 0 "a Mac whose virtiofsd is port release '$v' is ready"
done

# FLTH_VIRTIOFSD names the virtiofsd the engine starts, so it is the one checked.
mkdir -p "$SANDBOX/other"
printf '#!/bin/sh\n[ "$1" = --port-version ] && echo 1.14.0\nexit 0\n' > "$SANDBOX/other/virtiofsd"
chmod +x "$SANDBOX/other/virtiofsd"
echo 1.14.0.2 > "$SANDBOX/virtiofsd-port-version"
out="$(FLTH_VIRTIOFSD="$SANDBOX/other/virtiofsd" bash "$REPO/scripts/host-tools.sh" 2>&1)"
check_eq "$?" 1 "a Mac whose FLTH_VIRTIOFSD is an older port release is not ready"
check_contains "$out" "(found '1.14.0' at $SANDBOX/other/virtiofsd)" "  naming it, not the one on PATH"
