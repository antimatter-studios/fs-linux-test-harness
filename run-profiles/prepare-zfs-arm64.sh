#!/usr/bin/env bash
# Keep the package pins in sync with prepare-zfs.sh, which the amd64 publisher hashes.
set -euo pipefail

if [ "${FLTH_GUEST:-}" != 1 ] || [ "${FLTH_KERNEL_ARCH:-}" != aarch64 ]; then
    echo 'The ZFS profile requires a Debian 13 arm64 harness guest.' >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
kernel_version=6.12.107-1
zfs_version=2.3.9-0+deb13u1
sources="$(mktemp --suffix=.list)"
trap 'rm -f "$sources"' EXIT
printf '%s\n' 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20260915T000000Z/ trixie main contrib' > "$sources"
chmod 644 "$sources"
apt_options=(-o "Dir::Etc::sourcelist=$sources" -o Dir::Etc::sourceparts=- -o Acquire::Retries=3 -o APT::Get::List-Cleanup=false)

# The profile is prepared on the box kernel, then boots the pinned kernel.
# Keep the ARC small before the first load, including a load from initramfs.
printf '%s\n' 'options zfs zfs_arc_max=268435456' > /etc/modprobe.d/flth-zfs.conf
mkdir -p /etc/dkms/framework.conf.d
printf '%s\n' 'parallel_jobs=1' > /etc/dkms/framework.conf.d/flth.conf
apt-get "${apt_options[@]}" update -q
apt-get "${apt_options[@]}" install -y --no-install-recommends \
    "linux-image-$FLTH_KERNEL_RELEASE=$kernel_version" \
    "linux-headers-$FLTH_KERNEL_RELEASE=$kernel_version"
apt-get "${apt_options[@]}" install -y --no-install-recommends \
    "zfs-dkms=$zfs_version" "zfsutils-linux=$zfs_version"
dkms autoinstall -k "$FLTH_KERNEL_RELEASE"
modinfo -k "$FLTH_KERNEL_RELEASE" zfs >/dev/null
apt-get "${apt_options[@]}" clean
