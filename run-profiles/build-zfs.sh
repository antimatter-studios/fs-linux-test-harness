#!/usr/bin/env bash
# build-zfs.sh — the profile's host half: the pinned ZFS module is built in a
# container, not in the guest.
#
#   scripts/lib/profile.sh (profile_host_prepare) runs it on the host before the
#   machine boots. It writes $FLTH_SHARE/zfs-<release>.tar, which the guest's
#   prepare-zfs.sh installs. Idempotent by the tar: a prepared profile is not
#   built again.
set -euo pipefail

if [ "${FLTH_GUEST:-}" = 1 ]; then
    echo "build-zfs.sh runs on the host, never in the guest" >&2
    exit 1
fi

release="${FLTH_PROFILE_RELEASE:?the profile names no kernel release}"
share="${FLTH_SHARE:?the harness names no share directory}"
zfs_version=2.3.9-0+deb13u1
# The profile directory, not this script's: the harness decodes the payload to
# a temp file, so BASH_SOURCE names /tmp and the Dockerfile beside it is not
# there. A run by hand from the profile directory has no such variable, and
# this file is then beside the Dockerfile.
dir="${FLTH_PROFILE_DIR:-}"
[ -n "$dir" ] || dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
[ -f "$dir/Dockerfile.zfs" ] || {
    echo "build-zfs.sh: no $dir/Dockerfile.zfs to build" >&2
    exit 1
}
tar="$share/zfs-$release.tar"

case "$release" in
    '' | *[!a-zA-Z0-9._+-]*)
        echo "build-zfs.sh: invalid kernel release $release" >&2
        exit 1 ;;
esac

if [ -f "$tar" ]; then
    echo "build-zfs: $tar is already built" >&2
    # The harness reads the last line of stdout as the artifact it carries.
    printf '%s\n' "$tar"
    exit 0
fi

# THE CONTAINER'S ARCHITECTURE IS THE GUEST'S. A module names its kernel, and
# the kernel's headers are the host architecture's: an arm64 container builds
# the module for the arm64 guest. On an arm64 host that is native; an x86_64
# host needs Docker's binfmt for it (docker run --privileged --rm
# tonistiigi/binfmt --install arm64).
arch="${FLTH_PROFILE_ARCH:-$(uname -m)}"
case "$arch" in
    x86_64) platform=linux/amd64 ;;
    aarch64) platform=linux/arm64 ;;
    *)
        echo "build-zfs.sh: no container for the $arch guest" >&2
        exit 1 ;;
esac
mkdir -p "$share"
# A docker tag cannot carry `+`; the tar and the package keep the exact release.
image="zfs-modules:$(printf '%s' "$release" | sed 's/[^a-zA-Z0-9_.-]/-/g')"
echo "build-zfs: building the pinned zfs module for $release in a container" >&2
docker build --platform "$platform" \
    --build-arg "release=$release" --build-arg "zfs=$zfs_version" \
    -t "$image" -f "$dir/Dockerfile.zfs" "$dir"

# ONLY /out, NOT THE BUILD IMAGE. An export of the build image is 732 MB -- the
# compiler, the headers and the whole DKMS tree -- and the guest needs one .deb.
name="zfs-modules-export-$$"
docker create --name "$name" "$image" >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
rm -rf "$tar.d"
docker cp "$name:/out" "$tar.d"
docker rm -f "$name" >/dev/null
trap - EXIT
tar -C "$tar.d" -cf "$tar.partial" .
rm -rf "$tar.d"
mv -f "$tar.partial" "$tar"
echo "build-zfs: $tar ($(du -h "$tar" | cut -f1))" >&2
# The harness reads the last line of stdout as the artifact it carries.
printf '%s\n' "$tar"
