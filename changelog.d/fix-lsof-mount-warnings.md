### Fixed

- **Abandoned QEMU memory and socket pidfiles are reclaimed on container
  hosts.** Mount warnings from `lsof` no longer block cleanup. Open files
  and files that cannot be inspected are still kept.
