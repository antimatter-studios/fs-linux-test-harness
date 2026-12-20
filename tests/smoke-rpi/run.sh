#!/usr/bin/env bash
# Boot the Pi's published disk with the QEMU engine under HVF on an Apple
# Silicon Mac, check its architecture over SSH, and require the engine's line
# naming the verified published rpi disk.
set -euo pipefail

if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
    echo 'Pi smoke needs an Apple Silicon macOS host: the Pi box boots its own kernel under HVF' >&2
    exit 1
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
vm="$repo/scripts/vm.sh"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/flth-rpi.XXXXXXXX")"
mkdir "$work/consumer"
export FLTH_CONFIG="$work/consumer/fs-linux-test-harness.toml"
export FLTH_CACHE_DIR="$work/cache" FLTH_STATE_DIR="$work/state"
export FLTH_ENGINE=qemu
unset FLTH_VM_PROFILE FLTH_VM_PROFILE_DIR FLTH_ACCELERATOR FLTH_QEMU_ACCEL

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
