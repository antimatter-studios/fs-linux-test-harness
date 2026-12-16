#!/usr/bin/env bash
#
# engine-common-vagrant.sh — tests/engine-common.sh on the Vagrant engine, by name (#355).
# engine-common.sh runs on whichever engine is the default; this pins vagrant, so
# what the engine contract promises keeps Vagrant's coverage when the default flips.
set -uo pipefail
FLTH_ENGINE=vagrant exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-common.sh"
