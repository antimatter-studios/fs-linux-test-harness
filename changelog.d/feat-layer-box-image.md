### Changed

- **A guest layer's box image comes from the box itself.** `scripts/guest-layer.sh`
  unpacks `box.img` from the box its catalogue pins (`vagrant/boxes/*.json`),
  checks the box's SHA-256, and keeps the image read-only beside the layers, so
  `vagrant box add` is no longer what puts it there: a machine without Vagrant's
  box cache can build a layer. A box whose SHA-256 does not match, or a version
  the catalogue does not pin, is refused and leaves no image behind.
