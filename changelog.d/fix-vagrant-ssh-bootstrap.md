### Fixed

- A prepared default guest keeps its disk and SSH key in a separate cache from
  harness versions that regenerate the key on every boot. The first boot after
  upgrading prepares the new cache and retains the old contents. If Vagrant
  exhausts its SSH authentication wait, the harness names the stage and stops
  the failed boot without attempting it again with the same credentials.
