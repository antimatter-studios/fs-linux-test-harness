### Fixed

- **A CI runner with no engine set boots on the QEMU engine.** Since v0.15.0
  `scripts/ci-setup-linux.sh` installs no Vagrant, but the engine still
  defaulted to Vagrant, so a consumer that set no `FLTH_ENGINE` failed in
  `host-tools.sh` (`missing: vagrant`) before any test ran. The setup now makes
  an unset engine `qemu`, for its own host check and, through `$GITHUB_ENV`,
  for every later step; any other engine is refused there, naming itself
  (#416). Outside CI the default engine is unchanged.
