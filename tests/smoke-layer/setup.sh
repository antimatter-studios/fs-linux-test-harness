#!/usr/bin/env bash
# The setup of CI's throwaway layer: one package and a marker the guest is asked for.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq e2fsprogs exfatprogs >/dev/null
echo built-into-the-layer > /etc/flth-layer-marker
