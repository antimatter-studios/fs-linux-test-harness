### Added

- **The parts of a prepared guest layer.** `scripts/guest-layer.sh` keys, builds (from main only) and checks a qcow2 over the box image holding what a guest's setup installs, with a new key each week; `FLTH_VM_LAYER` boots a machine over one. A layer that fails any check is refused. No run builds or uses one yet.
