### Added

- **A guest layer builds on the QEMU engine too.** `scripts/layer-build.sh`
  asks the engine for the disk its building boot kept (`engine_layer_disk`)
  instead of globbing a Vagrant path, and names the box through the layer tool's
  own pin (`guest-layer.sh box-pin`) instead of the engine's. The QEMU engine
  seeds a key of its own into the guest that runs the setup, so the scrub takes
  that key out before the layer is sealed: a layer keeps the box's key only, and
  any other key still stops the build.
