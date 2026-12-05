### Added

- **The QEMU engine (`FLTH_ENGINE=qemu`) boots aarch64 guests and runs on macOS.**
  An aarch64 guest runs on the `virt` machine with UEFI firmware (AAVMF on Linux,
  Homebrew's edk2 on macOS, or the files `FLTH_FIRMWARE_CODE` and
  `FLTH_FIRMWARE_VARS` name). Each machine gets its own copy of the UEFI
  variables, and a disposable boot gets a copy that is deleted when QEMU exits.
  The accelerator is KVM on Linux, HVF on macOS, or TCG. `FLTH_QEMU_ACCEL` also
  accepts `hvf`, and an `FLTH_GUEST_ARCH` that differs from the host's
  architecture runs under TCG on `qemu-system-<guest arch>`. QEMU's pid, the
  forwarded SSH port and the machine's records are stored under
  `FLTH_STATE_DIR`. Kept disks stay in the cache (#355).
