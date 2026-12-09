### Added

- The Debian 13 ZFS profile builds its pinned module in a `debian:trixie` container on the host (`run-profiles/build-zfs.sh`, `[profile] prepare`) and the x86_64 guest installs the resulting `.deb`; the guest no longer installs `linux-headers` or `zfs-dkms` or compiles the module. The arm64 guest keeps DKMS until its container path is verified.
