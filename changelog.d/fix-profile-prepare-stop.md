### Fixed

- **A run profile's preparation survives a slow QEMU exit.** A graceful halt
  returns before QEMU has left the process table, and on a loaded host the
  preparation took that for a halt that failed: it forced the guest down and
  refused the profile. The harness now waits up to 30 seconds
  (`FLTH_HALT_SETTLE_SECS`) for QEMU to exit before it decides. A guest that is
  still running after that wait is forced down and refused, as before.
