#!/usr/bin/env bash
# Boot the Pi's published disk with the QEMU engine on an arm64 Linux runner
# under TCG (or an Apple Silicon macOS runner under TCG/HVF), check its
# architecture over SSH, and require the engine's line naming the verified
# published rpi disk. Default GitHub-hosted runners have no nested HVF and no
# Pi hardware, so this is the arm64 smoke leg for #355 criterion 3.
set -euo pipefail

case "$(uname -s):$(uname -m)" in
    Linux:aarch64 | Linux:arm64 | Darwin:arm64) ;;
    *)
        echo 'Pi smoke needs an arm64 Linux or Apple Silicon macOS host' >&2
        exit 1
        ;;
esac
if [ "$(uname -s)" = Linux ] && [ -z "${FLTH_ACCELERATOR:-}" ]; then
    echo 'Pi smoke on Linux needs FLTH_ACCELERATOR=tcg (hosted arm64 runners expose no KVM)' >&2
    exit 1
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
vm="$repo/scripts/vm.sh"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/flth-rpi.XXXXXXXX")"
mkdir "$work/consumer"
export FLTH_CONFIG="$work/consumer/fs-linux-test-harness.toml"
export FLTH_CACHE_DIR="$work/cache" FLTH_STATE_DIR="$work/state"
export FLTH_ENGINE=qemu FLTH_GUEST_BOX=rpi FLTH_GUEST_ARCH=aarch64
unset FLTH_VM_PROFILE FLTH_VM_PROFILE_DIR FLTH_QEMU_ACCEL FLTH_FIRMWARE_CODE FLTH_FIRMWARE_VARS

cat > "$FLTH_CONFIG" <<'TOML'
[project]
name = "flth-rpi-smoke"

[vm]
guest = "debian-12"

[setup]
script = "setup.sh"
TOML
printf 'true\n' > "$work/consumer/setup.sh"

cleanup() {
    local status=$?
    if "$vm" destroy; then
        rm -rf "$work"
    else
        echo "Pi smoke could not destroy its guest; state retained at $work" >&2
        status=1
    fi
    exit "$status"
}
trap cleanup EXIT

if ! arch="$("$vm" run uname -m 2> "$work/boot.log")"; then
    cat "$work/boot.log" >&2
    exit 1
fi
cat "$work/boot.log" >&2
if ! grep -Fq '[vm] using the verified published rpi disk (' "$work/boot.log"; then
    echo 'Pi smoke did not boot from the verified published disk' >&2
    exit 1
fi
if [ "$arch" != aarch64 ]; then
    printf 'Pi smoke expected an aarch64 guest over SSH, got %s\n' "$arch" >&2
    exit 1
fi
printf 'Pi smoke booted the verified published disk; SSH reported %s\n' "$arch"
