### Fixed

- **A guest that is shutting down is reported as a power-off, not a hang.** A
  stuck stop job (`systemd-random-seed` waited 25 s) drops the connection long
  before QEMU ends, and the lost-guest report called it a hang after five looks
  three seconds apart. While the console says the guest is shutting down, the
  report now waits for QEMU up to the window a power-off confirmation gets, and
  names it a power-off.
- **A killed `up` no longer keeps the machine it booted.** An `up` killed by a
  caller's signal and not yet reaped still answers `kill -0`, so a session's end
  believed the machine was in use and left an interrupted boot running with no
  shares. A zombie holds nothing: the lock counts as free, and the boot is
  stopped.
