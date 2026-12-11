### Fixed

- **The published ZFS disk pin names the profile it was built from.** The
  pin was built before the profile's recipe changed, so its
  `profile_fingerprint` no longer matched what `run-profiles/zfs.toml`
  resolves and `scripts/published-disk.py` selected nothing: with
  `FLTH_ENGINE=qemu` the zfs profile had no disk to boot. The pin is the
  one the publish trial produced from the current profile.
