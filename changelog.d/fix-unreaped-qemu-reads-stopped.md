### Fixed

- A VM whose QEMU was killed and not yet reaped now reads as stopped, and the next `vm.sh up` boots it. Before, Vagrant still called it running while no QEMU was in the process table, and `up` refused with "could not read the VM's state".
