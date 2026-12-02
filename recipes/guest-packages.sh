#!/usr/bin/env bash
# tool-object: name guest-packages
# tool-object: file guest-packages.txt
# tool-object: weekly
#
# The Debian packages a guest installs, with what they depend on, as .deb files, so a boot
# installs them without a download: `dpkg -i <dest>/debs/*.deb` in the guest. Run IN THE
# GUEST (or an image of the same release), as root: the base OS release in the key is the
# guest's. The packages are what the distribution has on the day it is built; the key holds
# the ISO week, so security updates arrive weekly. The download skips what the
# building system already has, so build it on the pinned box, not on a used guest.
set -euo pipefail
dest="${1:?usage: guest-packages.sh <dest>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$dest/debs/partial"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# shellcheck disable=SC2046  # one package a line
apt-get install -y -qq --download-only --no-install-recommends \
    -o Dir::Cache::archives="$dest/debs" $(grep -v '^#' "$here/guest-packages.txt")
rm -rf "${dest:?}/debs/partial" "${dest:?}/debs/lock"
ls "$dest/debs"/*.deb >/dev/null
