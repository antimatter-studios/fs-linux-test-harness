### Added

- **`chore vm:disk`, `vm:state`, `vm:ssh`, `vm:attach` and `vm:detach`** join `vm:up`, `vm:down` and
  `vm:destroy` as the front door to the guest, whichever engine runs it. `vm:state` prints `running`,
  `stopped`, `absent` or `unknown`, and a state that cannot be read is `unknown`, never `stopped`.
  `vm:disk` fetches the guest's published disk and verifies its checksum (`FLTH_ENGINE=qemu`).
