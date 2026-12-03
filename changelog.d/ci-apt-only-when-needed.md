### Changed

- **A runner that already has QEMU reads no package index.** `ci-setup-linux.sh`
  fetches Ubuntu's index and installs QEMU only where a package is missing.
