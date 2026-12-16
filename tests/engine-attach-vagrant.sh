#!/usr/bin/env bash
#
# engine-attach-vagrant.sh — tests/engine-attach.sh on the Vagrant engine, by name (#355).
# engine-attach.sh runs on whichever engine is the default; this pins vagrant, so
# the attach and detach rules keep Vagrant's coverage when the default flips.
set -uo pipefail
FLTH_ENGINE=vagrant exec bash "$(dirname "${BASH_SOURCE[0]}")/engine-attach.sh"
