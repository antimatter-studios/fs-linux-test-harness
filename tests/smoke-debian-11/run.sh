#!/usr/bin/env bash
# Boot the published Debian 11 amd64 disk with KVM and check its kernel over SSH.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
vm="$repo/scripts/vm.sh"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/flth-d11.XXXXXXXX")"
mkdir "$work/consumer"
export FLTH_CONFIG="$work/consumer/fs-linux-test-harness.toml"
export FLTH_CACHE_DIR="$work/cache" FLTH_STATE_DIR="$work/state"
export FLTH_ENGINE=qemu FLTH_QEMU_ACCEL=kvm FLTH_GUEST_ARCH=x86_64
unset FLTH_VM_PROFILE FLTH_VM_PROFILE_DIR FLTH_ACCELERATOR

cat > "$FLTH_CONFIG" <<'TOML'
[project]
name = "flth-debian-11-smoke"

[vm]
guest = "debian-11"

[setup]
script = "setup.sh"
TOML
printf 'true\n' > "$work/consumer/setup.sh"

cleanup() {
    local status=$?
    if "$vm" destroy; then
        rm -rf "$work"
    else
        echo "Debian 11 smoke could not destroy its guest; state retained at $work" >&2
        status=1
    fi
    exit "$status"
}
trap cleanup EXIT

if ! release="$("$vm" run uname -r 2> "$work/boot.log")"; then
    cat "$work/boot.log" >&2
    exit 1
fi
cat "$work/boot.log" >&2
if ! grep -Fq '[vm] using the verified published debian-11 disk (' "$work/boot.log"; then
    echo 'Debian 11 smoke did not boot from the verified published disk' >&2
    exit 1
fi
if [[ "$release" != 5.10.* ]]; then
    printf 'Debian 11 smoke expected a 5.10 kernel over SSH, got %s\n' "$release" >&2
    exit 1
fi
printf 'Debian 11 smoke booted the verified published disk; SSH reported %s\n' "$release"
