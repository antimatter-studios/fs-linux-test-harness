### Added

- **A prepared guest layer, off unless one is there.** `scripts/layer-build.sh` boots a guest, runs a setup script in it, scrubs and seals what it installed as a qcow2 over the box, keyed by its inputs and the week. With `FLTH_LAYER_DIR` and `FLTH_LAYER_SETUP` set, new Linux machines are made over a layer that passes every check, and a machine made over another one is made again. Nothing publishes a layer.
