### Changed

- **On GitHub Actions the 3072 MiB QEMU budget is the job's, not each guest's.**
  A boot adds the estimates of the guests the job already runs, so two guests
  that each fit alone but not together are refused before the second boots,
  and the message names both estimates, the budget and the 4096 MiB job
  ceiling it comes from. Each admitted boot records its estimate as
  `qemu-memory-mib` in its machine directory; a guest that has stopped no
  longer counts (#314).
