### Added

- `FLTH_GUEST_BOX=debian|rpi` selects the guest box explicitly, so the Pi's
  published disk boots under TCG on arm64 Linux as well as under HVF on macOS.
- CI runs the Pi-arm64 smoke leg on GitHub's default `ubuntu-24.04-arm` runner
  and the macOS arm64 smoke leg on the default `macos-15` runner, both under
  TCG with the published `rpi` disk; `install-virtiofsd` now builds upstream's
  pinned release from source on arm64 Linux, and `ci-setup-linux.sh` accepts
  arm64 runners.

### Fixed

- The Pi box boots its published disk with no cloud-init seed disk attached, so
  its root filesystem stays `/dev/vda2` instead of becoming `/dev/vdb2`.
- The Pi box's shipped private key is the ed25519 Vagrant insecure key its
  published disk trusts, so SSH authentication succeeds on the arm64 legs.
- The smoke assertions follow the effective guest box: the Pi box is checked
  for its own image hostname and its live kernel's page-reporting and balloon
  support, and the Debian 12 kernel/profile steps run only on the Debian box.

### Changed

- The TCG exec per-call budget is 5000 ms (owner decision, 2026-12-29), leaving
  42% headroom over the 3521.6 ms measured on hosted `ubuntu-24.04-arm`; the
  native KVM/HVF 500 ms budget and the 0.8 SSH reuse-ratio check are unchanged.
