### Added

- **A QEMU engine without Vagrant, chosen with `FLTH_ENGINE=qemu`.** It runs
  `qemu-system-$(uname -m)` itself, with KVM or else TCG, on the same command line
  Vagrant built, and boots a run profile's published disk from its read-only base
  under a qcow2 overlay for each boot, which is deleted when QEMU exits unless the
  boot was `--persist`. For now it boots only that disk, on an x86_64 Linux host.
  Vagrant stays the default, and neither engine boots beside a guest the other is
  running for the same machine (#355).
