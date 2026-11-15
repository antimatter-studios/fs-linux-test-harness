### Fixed

- A consumer whose setup was refused for installing a kernel the shared guest does not run is refused before that same setup runs on a later boot, instead of after it, and the message says the setup was not run again (#207).

### Documentation

- The README names the 2 TiB file limit of the Debian 12 guest's root disk, which has no `huge_file`, and the supported workaround of a tmpfs mounted in the run's own namespace; `chore smoke` checks both (#219).
