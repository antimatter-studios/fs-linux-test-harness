### Fixed

- **The ZFS disk inspect accepts the module the profile installs.**
  `run-profiles/Dockerfile.zfs` builds `zfs-modules-<release>`, and
  `run-profiles/prepare-zfs.sh` installs it before Debian's
  `zfsutils-linux` so that no compiler is pulled, which is also why it
  installs no header package and never installs `zfs-dkms`. The inspect
  required `zfs-dkms` and `linux-headers-<release>` anyway, and read the
  OpenZFS licence from `zfs-dkms`'s directory, so the publish trial
  refused every disk it built and no pin was ever republished. It now
  requires `zfs-modules-<release>` and `zfsutils-linux`, and reads the
  licence from `/usr/share/doc/zfsutils-linux/copyright`.
