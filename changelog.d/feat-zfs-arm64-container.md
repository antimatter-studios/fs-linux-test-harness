### Added

- The ZFS profile builds its pinned module in a container for **both** architectures: `run-profiles/zfs.toml` gives `[profile]` the same `prepare`/`setup` pair, and `run-profiles/build-zfs.sh` builds with `--platform linux/amd64` or `linux/arm64` from `FLTH_PROFILE_ARCH`. The arm64 guest installs the same `zfs-modules-<release>` package as the amd64 one, so `run-profiles/prepare-zfs-arm64.sh` (DKMS in the guest) is gone.

### Changed

- `run-profiles/prepare-zfs.sh` accepts either architecture; `tests/smoke-zfs/run.sh` checks only `zfs-modules-*` at the pinned version.
