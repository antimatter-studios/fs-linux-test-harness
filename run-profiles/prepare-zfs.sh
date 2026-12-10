#!/usr/bin/env bash
# prepare-zfs.sh — the profile's guest half: install the module the host's
# build-zfs.sh made for this kernel, and the tools that read it.
set -euo pipefail

if [ "${FLTH_GUEST:-}" != 1 ]; then
    echo 'The ZFS profile requires a Debian 13 harness guest.' >&2
    exit 1
fi
# EITHER ARCHITECTURE: the host half built the module for this kernel, and
# what the guest installs is the same package on both.
case "${FLTH_KERNEL_ARCH:-}" in
    x86_64 | aarch64) ;;
    *) echo 'The ZFS profile requires a Debian 13 x86_64 or arm64 harness guest.' >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive
kernel_version=6.12.107-1
zfs_version=2.3.9-0+deb13u1
release="$FLTH_KERNEL_RELEASE"
# THE PROFILE'S PREPARATION BOOT HAS NO SHARE (#222): the harness unpacks the
# package into /var/tmp with the setup. A run has the share mounted, and either
# path is the same tar. Only the harness's copy is removed below; a run's tar is
# the share's, and the host owns it.
profile_tar=""
tar="/var/tmp/flth-profile.tar"
if [ -f "$tar" ]; then
    profile_tar="$tar"
else
    tar="/share/zfs-$release.tar"
fi
sources="$(mktemp --suffix=.list)"
trap 'rm -f "$sources"' EXIT
printf '%s\n' 'deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20260915T000000Z/ trixie main contrib' > "$sources"
chmod 644 "$sources"
apt_options=(-o "Dir::Etc::sourcelist=$sources" -o Dir::Etc::sourceparts=- -o Acquire::Retries=3 -o APT::Get::List-Cleanup=false)

[ -f "$tar" ] || {
    echo "prepare-zfs: $tar is not there. The host's run-profiles/build-zfs.sh builds it" >&2
    echo "              before this guest boots; run 'chore vm:destroy' and retry." >&2
    exit 1
}

# The profile is prepared on the box kernel, then boots the pinned kernel.
# Keep the ARC small before the first load, including a load from initramfs.
printf '%s\n' 'options zfs zfs_arc_max=268435456' > /etc/modprobe.d/flth-zfs.conf

apt-get "${apt_options[@]}" update -q
# The kernel the machine boots, and its modules directory. Headers are not
# installed: nothing here compiles a module.
apt-get "${apt_options[@]}" install -y --no-install-recommends \
    "linux-image-$release=$kernel_version"

# The module package the host built for this kernel. It is installed FIRST, so
# zfsutils-linux's dependency on zfs-modules is satisfied and it never pulls
# zfs-dkms and compiles one here.
tar -xf "$tar" -C /
deb="$(ls /var/lib/zfs-modules/zfs-modules-*.deb)"
dpkg -i "$deb" >/dev/null
# Not part of the guest: only what the package installs stays.
[ -z "$profile_tar" ] || rm -f "$profile_tar"

# The tools and libraries only, at the same version as the module.
apt-get "${apt_options[@]}" install -y --no-install-recommends \
    "zfsutils-linux=$zfs_version" >/dev/null
depmod -a "$release"
# Loaded here rather than at first use, so a guest without the module says so
# at its provision instead of at its first zfs command.
modprobe zfs
modinfo -k "$release" zfs >/dev/null
zfs version
apt-get "${apt_options[@]}" clean
