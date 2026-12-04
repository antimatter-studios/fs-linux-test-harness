### Added

- **`scripts/tool-object.sh`: anything a script installs can be built once and used by every runner.** `key <recipe>` names an object by the content of the recipe, the files it names, its versions, the architecture and the base OS release; `get <recipe> <dest>` takes it from a read-only mount, else from a cache directory, else runs the recipe, and says which and how many bytes it wrote; `publish <recipe>` builds and publishes it, on a push to main only. A half-written, wrong-key, changed or unsafe object, or one from a place others can write, is refused and the recipe runs. Two recipes come with it: Rust 1.95.0 minimal with rustfmt and clippy, and a guest's Debian packages.

- **A prepared guest layer, off unless one is there.** `scripts/layer-build.sh` boots a guest, runs a setup script in it, scrubs and seals what it installed as a qcow2 over the box, keyed by its inputs and the week. With `FLTH_LAYER_DIR` and `FLTH_LAYER_SETUP` set, new Linux machines are made over a layer that passes every check, and a machine made over another one is made again. Nothing publishes a layer.

### Fixed
- Guest profile seals hash the kernel and initrd in bounded chunks.

- A prepared default guest keeps its disk and SSH key in a separate cache from
  harness versions that regenerate the key on every boot. The first boot after
  upgrading prepares the new cache and retains the old contents. If Vagrant
  exhausts its SSH authentication wait, the harness names the stage and stops
  the failed boot without attempting it again with the same credentials.
