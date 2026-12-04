### Added

- VM runs report their guest's sampled peak memory and the host job's cgroup peak, including when a guest command fails.
- Linux test VMs return free pages to the host while the guest stays up, including while a virtiofs share is mounted.
