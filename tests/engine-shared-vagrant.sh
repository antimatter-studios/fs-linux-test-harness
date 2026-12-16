#!/usr/bin/env bash
#
# engine-shared-vagrant.sh — tests/engine-shared.sh on the Vagrant engine, by name (#355).
# engine-shared.sh runs on whichever engine is the default; this pins vagrant, so
# the process match and run rules keep Vagrant's coverage when the default flips.
set -uo pipefail
FLTH_ENGINE=vagrant exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-shared.sh"
