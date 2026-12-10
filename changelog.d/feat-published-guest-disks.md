### Added

- **Published base disks for every guest.** Each guest's Vagrant box disk
  (Debian 12 and 13 on amd64 and arm64, and the Raspberry Pi OS box) is
  published unchanged to GHCR by a workflow on `main`, and pinned in
  `guest-disks/`. With `FLTH_ENGINE=qemu` and no run profile, a Linux host boots
  its guest's pinned disk with no Vagrant box. The disk is checked the same way
  as the ZFS disk: the pinned manifest digest, its chunk map and every chunk's
  SHA-256. A pin that is unpublished, or whose box no longer matches the
  Vagrantfile and its catalog, is not used (#355).
