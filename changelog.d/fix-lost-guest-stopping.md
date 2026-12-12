### Fixed

- A lost connection whose guest still answers is no longer called a guest that
  is up when the guest is in fact stopping. systemd stops ssh late in the
  shutdown, so the connection taken just after the call broke succeeds, and
  that answer was believed at once: the report said "not the guest: it is up
  and answers" over a console that records the shut-down, the guest was kept,
  and the step after it found it still running (CI run 48941972472). The
  report now reads the console before it believes an answer, and while that
  console records the system going down — `Stopped target multi-user.target`,
  `Reached target shutdown`, `Power down` or `System halted`, none of which a
  session's end prints — it waits for QEMU to end and names the power-off.
