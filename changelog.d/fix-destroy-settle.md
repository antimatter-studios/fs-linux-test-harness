### Fixed

- `vm.sh destroy` gives QEMU the bounded time a profile preparation's halt is given (`FLTH_HALT_SETTLE_SECS`, 30 seconds) to leave the process table before it takes the guest for still running. A QEMU that does not leave still fails the destroy.
