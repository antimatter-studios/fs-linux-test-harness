#!/usr/bin/env bash
# Run inside a prepared guest: exercise a file-backed pool through export/import.
set -euo pipefail
# The kernel opens file vdevs by path. Use a directory visible from the
# guest's initial mount namespace as well as the suite's namespace.
work="$(mktemp -d "${1:?pool fixture needs a guest-global directory}/flth-zfs.XXXXXXXX")"
pool="flth_${work##*.}"
mountpoint="$work/mount"
vdev="$work/vdev"
created=0
exported=0
cleanup() {
    local status=$?
    trap - EXIT
    if [ "$created" = 1 ]; then
        if [ "$exported" = 1 ]; then
            zpool import -d "$work" "$pool" || status=1
        fi
        zpool destroy "$pool" || status=1
    fi
    if [ "$status" = 0 ]; then
        rm -rf "$work"
    else
        echo "ZFS smoke failed; artifacts retained at $work" >&2
    fi
    exit "$status"
}
trap cleanup EXIT
mkdir "$mountpoint"
truncate -s 256M "$vdev"
zpool create -o cachefile=none -m "$mountpoint" "$pool" "$vdev"
created=1
printf 'harness pool data\n' > "$mountpoint/proof"
zpool export "$pool"
exported=1
zpool import -d "$work" "$pool"
exported=0
[ "$(cat "$mountpoint/proof")" = 'harness pool data' ]
zpool destroy "$pool"
created=0
