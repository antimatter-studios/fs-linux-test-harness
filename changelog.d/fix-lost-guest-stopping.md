### Fixed

- A lost connection to a guest that is shutting down is no longer reported as
  "it is up and answers" while its console has not caught up. The report waits
  while the console records the shut-down, but the serial console lags it by
  seconds: on main the answer arrived before any of those lines reached it (CI
  run 49030795573), so a stopping guest was kept and the step after it found it
  still running. The answer now asks the guest as well — `engine_guest_answers`
  exits 3 when `systemctl is-system-running` says `stopping` — and the report
  names the power-off from that answer, including when QEMU ends with nothing on
  the console.
