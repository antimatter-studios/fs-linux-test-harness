### Fixed

- **A run profile prepared in the guest boots on the QEMU engine.** A profile
  with a guest-side `setup` and no host `prepare` has no published disk of its
  own, and the engine refused its preparation boot with "boots only a published
  disk". That boot now starts from the guest's pinned base disk, as one for a
  machine with no profile does: the base is prepared there, the profile's setup
  runs on it, and the disk the boot keeps is the profile.
