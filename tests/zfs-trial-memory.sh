#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

trial="$REPO/.github/zfs-vm-disk-trial.sh"
fixture="$SANDBOX/boot.sh"
# Exercise the publisher's boot function with its real machine arguments and
# preflight. Firmware copies, seed creation, QEMU and SSH are local stand-ins.
{
    sed -n '/^case "\$disk_arch" in$/,/^esac$/p' "$trial"
    sed -n '/^boot() {$/,/^}$/p' "$trial"
    cat <<'STUB'
fail() { printf '%s\n' "$*" >&2; exit 1; }
ssh-keygen() { printf 'fixture key\n' > "$7.pub"; }
cloud-localds() { :; }
cp() { :; }
qemu_stub() {
    printf '%s\n' "$*" > "$work/qemu-args"
    exec sleep 30
}
ssh_guest() { [ -s "$work/qemu-args" ]; }
await_cloud_init() { :; }
trap 'if [ -n "$pid" ]; then kill "$pid"; wait "$pid" 2>/dev/null || true; fi' EXIT
qemu=qemu_stub
phase=build
pid=
boot "$work/disk" off
STUB
} > "$fixture"

publisher_boot() (
    cd "$REPO" || exit 1
    rm -f "$SANDBOX/qemu-args"
    disk_arch=arm64 work="$SANDBOX" bash -euo pipefail "$fixture"
)

output="$(FLTH_TCG_TB_SIZE_MIB=64 FLTH_HOST_MEMORY_LIMIT_MIB=2495 publisher_boot 2>&1)"
check_eq "$?" 1 'the ARM64 publisher refuses one MiB below the standalone estimate'
check_contains "$output" 'accelerator=tcg ram_mib=2048 tb_mib=64 overhead_mib=384 total_mib=2496 limit_mib=2495' \
    'publisher refusal emits the shared admission evidence'
check_eq "$(test -e "$SANDBOX/qemu-args" && echo yes || echo no)" no 'a rejected boot never starts QEMU'

output="$(FLTH_TCG_TB_SIZE_MIB=64 FLTH_HOST_MEMORY_LIMIT_MIB=2496 publisher_boot 2>&1)"
check_eq "$?" 0 'the ARM64 publisher accepts equality with the standalone estimate'
check_contains "$(cat "$SANDBOX/qemu-args")" '-accel tcg,thread=multi,tb-size=64' 'QEMU uses the cache budgeted by preflight'
check_contains "$(cat "$SANDBOX/qemu-args")" '-m 2G' 'QEMU uses the RAM size budgeted by preflight'

finish zfs-trial-memory
