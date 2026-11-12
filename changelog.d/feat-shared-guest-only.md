### Changed

- **Breaking: every consumer uses the shared guest, and nothing has to be set
  for it (#220).** The guest that `FLTH_SHARED_ROOT` used to opt into is now the
  only one: one machine per guest release, `machines/shared-<guest>/`, shared by
  every consumer and every worktree on the host. `FLTH_SHARED_ROOT` defaults to
  the directory holding the consumer's main checkout, found through
  `git rev-parse --git-common-dir`, so a worktree resolves to the same directory
  as the checkout it was added from; a tree git does not track is its own main
  checkout. An explicit `FLTH_SHARED_ROOT` still overrides it, a tree outside it
  is still refused, and the refusal now names the directory and how it was found.
  `vm.sh config` reports `shared.root.from=checkout` or `FLTH_SHARED_ROOT`, and
  `shared.relative=`. A shell without the variable no longer gets a VM of its
  own with one worktree mounted, which refused every other worktree of the same
  consumer and waited on the slot.
- **A session's end, `vm:test` and `vm:guest-test` leave the guest up** for the
  next run; they end their own run. `chore vm:down` stops the guest when nobody
  is using it, and its idle deadline (`FLTH_SHARED_DEADLINE`, 480 minutes by
  default) stops it when nobody asks. `vm.sh reap` stops only a boot that did not
  finish.
- **A consumer's `[vm] memory`, `cpus`, `disk`, `ssh_port` and `deadline_minutes`
  are read and not used.** The shared guest's are the host's:
  `FLTH_SHARED_MEMORY`, `FLTH_SHARED_CPUS`, `FLTH_SHARED_DISK` and the new
  `FLTH_SHARED_DEADLINE`.
- **The host's memory is checked before every boot attempt**, as the slot did:
  the guest's memory plus 2048 MiB for the host must be available, or the boot is
  refused naming the numbers.
- **A setup that installs a kernel cannot be run anywhere now.** The shared guest
  refuses that consumer's join, naming both kernels, and there is no guest of its
  own to send it to (#157, #207).
- **The stub engine (`tests/stubs/engine.sh`) runs no real mount tool.** Every
  boot now prepares the shared guest, and the engine puts logging stand-ins for
  `mount`, `umount`, `mountpoint`, `unshare`, `nsenter`, `losetup`, `flock`,
  `systemctl` and `tar` first on the `PATH` of every guest script it runs, as it
  does for `sync`, unless the test put its own in the stub's `bin`.

### Removed

- **Breaking: the private per-consumer VM and the machine-wide slot.**
  `scripts/vm-slot.sh`, the `vm:slot:status` and `vm:slot:release-force` tasks,
  `FLTH_SLOT_WAIT`, `FLTH_SLOT_COUNT`, `FLTH_SLOT_BOOT_GRACE`,
  `FLTH_SLOT_ABSENT_GRACE` and `FLTH_SLOT_RENEW_SECS` are gone, and so are the
  provisioning boot, the per-worktree record (`mounted-worktree`) and the
  `disk.setup=` and `slot=` lines of `vm.sh config`.
- **`FLTH_KEEP_VM`.** The guest stays up after every run, so there is nothing for
  it to keep.

### Migrating

- Remove any `vm:slot:*` task, `vm-slot.sh` call (`vm-slot.sh renew` before a
  `vagrant reload` included: use `chore vm:reload`) and `FLTH_SLOT_*` or
  `FLTH_KEEP_VM` setting. Nothing replaces them.
- Remove `export FLTH_SHARED_ROOT=...` where it names the directory holding the
  consumer's checkout: that is now the default. Keep it only to name a different
  directory, and keep it the same for every consumer that shares the guest.
- A consumer's `[vm]` sizes and deadline may be dropped from its config; set
  `FLTH_SHARED_MEMORY`, `FLTH_SHARED_CPUS`, `FLTH_SHARED_DISK` or
  `FLTH_SHARED_DEADLINE` on a host that needs other values.
- A script guard that drives `tests/stubs/engine.sh` now sees every boot prepare
  the shared guest through the engine's own mount stand-ins, and a declared
  `[cache]` is a directory of the guest's that goes with the boot (#186).
