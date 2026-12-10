#!/usr/bin/env bash
# Boot the shipped profile using the same settings consumers use in CI.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/flth-zfs.XXXXXXXX")"
vm="$repo/scripts/vm.sh"
consumer="$work/consumer"
mkdir "$consumer"
export FLTH_CONFIG="$consumer/fs-linux-test-harness.toml"
export FLTH_CACHE_DIR="$work/cache"
export FLTH_VM_PROFILE=zfs FLTH_SHARED_MEMORY=2G FLTH_SHARED_DISK=10G
export FLTH_SHARED_CPUS=1 FLTH_BUILD_JOBS=1 FLTH_TEST_JOBS=1
unset FLTH_VM_PROFILE_DIR
cleanup() {
    local status=$?
    if "$vm" destroy; then
        rm -rf "$work"
    else
        echo "ZFS smoke could not destroy its guest; state retained at $work" >&2
        status=1
    fi
    exit "$status"
}
trap cleanup EXIT

cat > "$FLTH_CONFIG" <<'TOML'
[project]
name = "flth-zfs-smoke"
[setup]
script = "setup.sh"
TOML
printf 'true\n' > "$consumer/setup.sh"
cp "$repo/tests/smoke-zfs/guest.sh" "$consumer/guest.sh"

"$vm" run 'set -euo pipefail
    test "$(blockdev --getsize64 /dev/vda)" = 10737418240
    awk '"'"'{printf "ZFS guest writes through provisioning: %.0f bytes\n", $7 * 512}'"'"' /sys/block/vda/stat
    test -c /dev/zfs
    test "$(cat /sys/module/zfs/parameters/zfs_arc_max)" = 268435456
    versions="$(zfs version)"
    printf "%s\n" "$versions"
    userland="$(printf "%s\n" "$versions" | sed -n "s/^zfs-\([0-9].*\)$/\1/p")"
    module="$(printf "%s\n" "$versions" | sed -n "s/^zfs-kmod-//p")"
    # THE MODULE ARRIVES AS A PACKAGE, NOT zfs-dkms: the profile builds it in a
    # container on the host and the guest installs zfs-modules-<release>, which
    # Provides: zfs-modules. The arm64 profile still builds with zfs-dkms, so
    # either package is accepted, at the same pinned version.
    test "$(dpkg-query -W -f="\${Version}" zfsutils-linux)" = 2.3.9-0+deb13u1
    module_package="$(dpkg-query -W -f="\${Package} \${Version}\n" "zfs-modules-*" 2>/dev/null || true)"
    [ -n "$module_package" ] || module_package="$(dpkg-query -W -f="\${Package} \${Version}" zfs-dkms)"
    test "${module_package##* }" = 2.3.9-0+deb13u1
    test "${module%%-*}" = 2.3.9
    test "${userland%%-*}" = 2.3.9
    bash /repo/guest.sh /var/lib
    echo "ZFS smoke: pool data verified after export and import; pool destroyed"'

# On the 4 GiB runner pod, check the whole job cgroup, including preparation,
# the QEMU process, page cache, helpers and the runner's own processes.
# shellcheck source=scripts/lib/host-memory-peak.sh
. "$repo/scripts/lib/host-memory-peak.sh"
peak="$(flth_host_memory_peak /proc/self/cgroup /proc/self/mountinfo)"
printf 'ZFS smoke job memory peak: %s MiB\n' "$peak"
if [ "${FLTH_REQUIRE_JOB_PEAK:-}" = 1 ] && { ! [[ "$peak" =~ ^[0-9]+$ ]] || [ "$peak" -ge 4096 ]; }; then
    echo 'ZFS smoke requires a measured job memory peak below 4096 MiB.' >&2
    exit 1
fi
