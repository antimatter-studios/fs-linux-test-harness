#!/usr/bin/env bash
#
# layer-setup.sh -- run a layer's setup in the building guest (scripts/layer-build.sh), as
# root, and fail if it changed a kernel: a machine over a layer boots as the box does, and
# the layer's key names the box's kernel.
#
# LAYER_SETUP_FILE is the setup script. LAYER_BOOT_DIR names a stand-in for /boot, for tests;
# without it this refuses to run anywhere but in a harness guest.
set -euo pipefail

if [ -z "${LAYER_BOOT_DIR:-}" ] && [ "${FLTH_GUEST:-}" != 1 ]; then
    echo "layer-setup: not in a harness guest; nothing was run" >&2
    exit 1
fi
boot="${LAYER_BOOT_DIR:-/boot}"

# Every kernel image by name and content.
kernels() {
    local file
    for file in "$boot"/vmlinuz*; do
        [ ! -f "$file" ] || sha256sum "$file" 2>/dev/null || shasum -a 256 "$file"
    done
}

before="$(kernels)"
FLTH_PROJECT=layer bash "${LAYER_SETUP_FILE:?}" </dev/null >&2
if [ "$(kernels)" != "$before" ]; then
    echo "layer-setup: the setup changed the kernel; no layer is made" >&2
    exit 1
fi
