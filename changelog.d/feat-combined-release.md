### Added

- **`scripts/tool-object.sh`: anything a script installs can be built once and used by every runner.** `key <recipe>` names an object by the content of the recipe, the files it names, its versions, the architecture and the base OS release; `get <recipe> <dest>` takes it from a read-only mount, else from a cache directory, else runs the recipe, and says which and how many bytes it wrote; `publish <recipe>` builds and publishes it, on a push to main only. A half-written, wrong-key, changed or unsafe object, or one from a place others can write, is refused and the recipe runs. Two recipes come with it: Rust 1.95.0 minimal with rustfmt and clippy, and a guest's Debian packages.

- **A prepared guest layer, off unless one is there.** `scripts/layer-build.sh` boots a guest, runs a setup script in it, scrubs and seals what it installed as a qcow2 over the box, keyed by its inputs and the week. With `FLTH_LAYER_DIR` and `FLTH_LAYER_SETUP` set, new Linux machines are made over a layer that passes every check, and a machine made over another one is made again. Nothing publishes a layer.

- VM runs report their guest's sampled peak memory and the host job's cgroup peak, including when a guest command fails.
- Linux test VMs return free pages to the host while the guest stays up, including while a virtiofs share is mounted.

- `FLTH_ACCELERATOR=tcg` boots the shared Vagrant guest with software emulation on every supported host, and the guest is then the same Debian cloud box everywhere.
- `FLTH_VM_MEM` and `FLTH_GUEST_MEM` configure the TCG translation cache cap and guest RAM for low-memory runs.
- `FLTH_BUILD_PREBUILT=1` makes `guest-test` test an existing build instead of running the [build] step, so a pipeline can build in one job and test in another.
- `FLTH_HOST_MEMORY_RESERVE_MIB` sets how much memory a guest boot leaves for the host (2048 MiB by default), and on Linux the free memory measured is capped by the cgroup's memory limit, so a CI runner pod is judged by its own limit; the group's inactive file cache does not count as used, since the kernel reclaims it first.
- `FLTH_HOST_MEMORY_WAIT_SECONDS` lets a guest boot wait for memory to become free instead of being refused at once.
- `FLTH_GUEST_ARCH` (`x86_64` or `aarch64`) with `FLTH_ACCELERATOR=tcg` picks the emulated guest's architecture on any host, Apple Silicon included.

- **The Debian 13 ZFS profile can boot a verified arm64 disk.** The harness
  checks the pinned manifest and disk before boot. Guests without a matching
  disk pin prepare ZFS with DKMS.
- **`FLTH_DIRECT_OVERLAY=1`: a disposable guest boot writes to a per-boot overlay that bypasses the host page cache.** Each disk gets its own qcow2 overlay, attached with `cache=none`, `discard=unmap` and `detect-zeroes=unmap` and unlinked once QEMU has it open, in place of QEMU's buffered `snapshot=on` overlay. Off by default.

- **A QEMU engine without Vagrant, chosen with `FLTH_ENGINE=qemu`.** It runs
  `qemu-system-$(uname -m)` itself, with KVM or else TCG, on the same command line
  Vagrant built, and boots a run profile's published disk from its read-only base
  under a qcow2 overlay for each boot, which is deleted when QEMU exits unless the
  boot was `--persist`. For now it boots only that disk, on an x86_64 Linux host.
  Vagrant stays the default, and neither engine boots beside a guest the other is
  running for the same machine (#355).

- **Consumers can follow the `latest` tag.** Publishing a stable release
  advances the tag when its version is at least as high as the current one.
  Explicit version tags remain available for reproducing older runs.

### Changed

- **On GitHub Actions the 3072 MiB QEMU budget is the job's, not each guest's.**
  A boot adds the estimates of the guests the job already runs, so two guests
  that each fit alone but not together are refused before the second boots,
  and the message names both estimates, the budget and the 4096 MiB job
  ceiling it comes from. Each admitted boot records its estimate as
  `qemu-memory-mib` in its machine directory; a guest that has stopped no
  longer counts (#314).

- Vagrant and standalone TCG launches use a 128 MiB translation cache by default. Change it with `FLTH_TCG_TB_SIZE_MIB`. Vagrant also accepts the explicit `FLTH_VM_MEM` setting.

### Fixed

- Guest profile seals hash the kernel and initrd in bounded chunks.

- A prepared default guest keeps its disk and SSH key in a separate cache from
  harness versions that regenerate the key on every boot. The first boot after
  upgrading prepares the new cache and retains the old contents. If Vagrant
  exhausts its SSH authentication wait, the harness names the stage and stops
  the failed boot without attempting it again with the same credentials.

- The CI setup bounds only the download of an apt-get install, not its unpacking: a timeout that cut dpkg off on a slow disk left it interrupted, and every retry then failed.
- An emulated (TCG) boot is given 1200 s per attempt instead of 600, and two attempts instead of three: an aarch64 guest on a busy shared runner could not reach SSH in 600 s, and each retry started the boot over.

- A guest command that exits with status 137 reports the active build and test concurrency limits alongside the signal diagnostic.
