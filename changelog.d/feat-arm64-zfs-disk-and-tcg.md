### Added

- `FLTH_ACCELERATOR=tcg` boots the shared Vagrant guest with software emulation on every supported host, and the guest is then the same Debian cloud box everywhere.
- `FLTH_VM_MEM` and `FLTH_GUEST_MEM` configure the TCG translation cache cap and guest RAM for low-memory runs.
- `FLTH_BUILD_PREBUILT=1` makes `guest-test` test an existing build instead of running the [build] step, so a pipeline can build in one job and test in another.
- `FLTH_HOST_MEMORY_RESERVE_MIB` sets how much memory a guest boot leaves for the host (2048 MiB by default), and on Linux the free memory measured is capped by the cgroup's memory limit, so a CI runner pod is judged by its own limit; the group's inactive file cache does not count as used, since the kernel reclaims it first.
- `FLTH_HOST_MEMORY_WAIT_SECONDS` lets a guest boot wait for memory to become free instead of being refused at once.
- `FLTH_GUEST_ARCH` (`x86_64` or `aarch64`) with `FLTH_ACCELERATOR=tcg` picks the emulated guest's architecture on any host, Apple Silicon included.

- **The Debian 13 ZFS profile can boot a verified arm64 disk.** The harness
  checks the pinned manifest and disk before boot. Guests without a matching
  disk pin prepare ZFS with DKMS.

### Fixed

- The CI setup bounds only the download of an apt-get install, not its unpacking: a timeout that cut dpkg off on a slow disk left it interrupted, and every retry then failed.
- An emulated (TCG) boot is given 1200 s per attempt instead of 600, and two attempts instead of three: an aarch64 guest on a busy shared runner could not reach SSH in 600 s, and each retry started the boot over.
