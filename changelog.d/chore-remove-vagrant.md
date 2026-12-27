### Removed
- The Vagrant engine, its box catalogue workflow, provider helpers and guest-disk `Vagrantfile` dependency are removed; QEMU is the only engine (#355).
- The dual-engine test wrappers and Vagrant-only test suites are removed, with the remaining engine contract and engine tests run on QEMU.

### Changed
- `FLTH_ENGINE` defaults to `qemu` and any other engine value is refused.
- Guest provisioning scripts moved from `vagrant/guest/` to `guest/`; box catalogues moved to `guest-disks/boxes/`.
- Host setup and checks no longer require Vagrant or its plugins; the Pi key is shipped at `guest-disks/rpi-insecure-key`.
- This is a breaking release for consumers that still set `FLTH_ENGINE=vagrant` or install Vagrant on hosts.
