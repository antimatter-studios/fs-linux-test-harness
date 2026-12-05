### Fixed

- **A CI runner pod keeps a smaller host reserve.** When a cgroup's memory limit is what caps the free memory measured, a guest boot leaves 1024 MiB for the host instead of 2048, so a 1664 MiB guest boots in a 4096 MiB pod again. A workstation still keeps 2048 MiB, and `FLTH_HOST_MEMORY_RESERVE_MIB` sets either.
