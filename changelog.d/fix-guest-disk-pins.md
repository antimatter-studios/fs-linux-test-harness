### Fixed

- **A guest's base disk boots with the QEMU engine.** The pins the base-disk
  publisher wrote were checked in as `UNPUBLISHED`, so `scripts/published-disk.py`
  selected nothing and `FLTH_ENGINE=qemu` refused a machine with no run profile.
  The four disks that publisher built — Debian 12 and Debian 13 on amd64 and
  aarch64 — are pinned with the manifest digests it wrote. The disk stays the
  box's, unchanged, and the engine prepares it the way the Vagrant engine
  prepares the box it boots: a first boot boots it `--persist`, checks the
  disk-backed `/tmp` and the masked `tmp.mount`, powers it off, and every later
  disposable boot chains from that kept disk.
