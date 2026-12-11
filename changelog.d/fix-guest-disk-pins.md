### Fixed

- **A guest's base disk boots with the QEMU engine.** The pins the base-disk
  publisher wrote were checked in as `UNPUBLISHED`, so `scripts/published-disk.py`
  selected nothing and `FLTH_ENGINE=qemu` refused a machine with no run profile,
  which is the boot #359 promises. The four disks that publisher built — Debian 12
  and Debian 13 on amd64 and aarch64 — are pinned here with the manifest digests
  it wrote, and `scripts/published-disk.py` selects each of them.
