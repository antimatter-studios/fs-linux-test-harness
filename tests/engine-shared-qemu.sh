#!/usr/bin/env bash
#
# engine-shared-qemu.sh — tests/engine-shared.sh again, on the QEMU engine (#355).
# engine-shared.sh runs on the default engine, this on qemu, so the process match
# and the run rules both engines share are held to each.
set -uo pipefail
FLTH_ENGINE=qemu exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-shared.sh"
