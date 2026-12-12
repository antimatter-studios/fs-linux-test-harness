### Added

- **A QEMU machine boots a prepared guest layer.** The engine finds the layer
  for the configured guest (`engine_qemu_find_layer`) and makes the machine over
  it (`engine_qemu_apply_layer`), so the chain is box ← layer ← run disk and the
  layer, which is read-only, is never written. A machine records the layer's key
  and SHA-256, and a changed layer — or one that is gone — destroys it and makes
  it again. A layer is prepared already, so a boot over one runs no disk-scratch
  preparation of its own.
