#!/usr/bin/env bash
#
# engine-common-qemu.sh — tests/engine-common.sh again, on the QEMU engine (#355).
# What the engine contract promises both engines is held to each: engine-common.sh
# runs on the default engine, this on qemu.
set -uo pipefail
FLTH_ENGINE=qemu exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-common.sh"
