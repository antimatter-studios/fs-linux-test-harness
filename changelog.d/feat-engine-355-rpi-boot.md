### Added

- The Pi guest's published artifact carries its kernel, initrd and root command line beside the disk, and `published-disk.py` verifies each by checksum.
- The QEMU engine selects the published Pi disk on macOS under HVF and boots it from those published boot files with no UEFI firmware.

### Changed

- A Pi pin whose manifest lacks the boot files is refused rather than booted.
