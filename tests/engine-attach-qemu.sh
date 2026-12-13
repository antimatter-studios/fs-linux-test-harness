#!/usr/bin/env bash
#
# engine-attach-qemu.sh — tests/engine-attach.sh again, on the QEMU engine (#355).
# The attach and detach rules are the engine contract's, so the same checks hold
# both engines to them: engine-attach.sh runs on the default engine, this on qemu.
set -uo pipefail
FLTH_ENGINE=qemu exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-attach.sh"
