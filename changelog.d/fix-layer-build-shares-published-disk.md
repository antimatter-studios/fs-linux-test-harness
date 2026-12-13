### Fixed

- The building machine shares the caller's pinned base disk instead of
  downloading it again. `layer-build.sh` gave its machine a cache directory of
  its own, so the 429 MiB disk a leg had just verified was fetched a second time
  inside the build: run 49161330087 fetched it into `cache/published-disks/` at
  20:44 and again into `layers/.machine.*/published-disks/` at 20:48, the second
  time for 36 minutes at about 121 KB/s, which was the rest of that job's budget.
  The read-only entry is hard-linked into the machine (copied across
  filesystems); a damaged one is still replaced inside the machine, whose cleanup
  drops only its own links.
