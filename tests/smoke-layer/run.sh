#!/usr/bin/env bash
#
# Builds a throwaway guest layer with a real VM and boots from it: Linux with KVM. The same
# tests run on a fresh machine (made over the box) and on a machine made over the layer.
# Nothing of the layer leaves the work folder, and the folder is removed.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
VM="$REPO/scripts/vm.sh"
export RUNNER_TEMP="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "$RUNNER_TEMP/smoke-layer.XXXXXX")" || exit 1
export FLTH_CONFIG="$REPO/tests/smoke-consumer/fs-linux-test-harness.toml"
export FLTH_CACHE_DIR="$work/cache" FLTH_LAYER_DIR="$work/layers" FLTH_LAYER_SETUP="$REPO/tests/smoke-layer/setup.sh"
cd "$REPO/tests/smoke-consumer" || exit 1
trap 'bash "$VM" destroy >/dev/null 2>&1; chmod -R u+w "${work:?}"; rm -rf "${work:?}"' EXIT

failed=0
check() {
    if "${@:2}"; then echo "ok    $1"; else echo "FAIL  $1"; failed=1; fi
}
# shellcheck disable=SC2329  # called through check
in_guest() { bash "$VM" run "$1"; }
# What the machine is made over: Vagrant's linked box image, or the layer the
# QEMU engine records its machine was made over.
disk_backing() {
    local disk record
    disk="$(find "$FLTH_CACHE_DIR/machines" -name linked-box.img | head -n 1)"
    if [ -n "$disk" ]; then
        qemu-img info -U "$disk" | sed -n 's/^backing file: \([^ ]*\).*/\1/p'
        return
    fi
    record="$(find "$FLTH_CACHE_DIR/machines" -name layer | head -n 1)"
    [ -n "$record" ] && awk '{ print $1 }' "$record"
}

# What a consumer would run, the same on both machines: its host test, which must pass and
# must fail on a corrupted image, and its in-guest test.
same_tests() {
    check "$1: the consumer's tests pass" bash "$VM" test
    check "$1: and fail on a corrupted image" expect_failure bash "$VM" test corrupt
    check "$1: the in-guest tests pass" bash "$VM" guest-test
}
# shellcheck disable=SC2329  # called through check
expect_failure() { ! "$@"; }

FLTH_LAYER_DIR='' bash "$VM" up || { echo "FAIL  a fresh guest boots"; exit 1; }
check "fresh: nothing of a layer" in_guest 'test ! -e /etc/flth-layer-marker'
FLTH_LAYER_DIR='' same_tests fresh
FLTH_LAYER_DIR='' bash "$VM" destroy

bash "$REPO/scripts/layer-build.sh" || { echo "FAIL  the layer builds"; exit 1; }
layer="$(find "$FLTH_LAYER_DIR" -name layer.qcow2)"
echo "layer: $(du -h "$layer" | cut -f1)"

bash "$VM" up || { echo "FAIL  a guest boots from the layer"; exit 1; }
if [ "${FLTH_ENGINE:-vagrant}" = qemu ]; then
    check "the machine is made over the layer" test "$(disk_backing)" = "$(basename "$(dirname "$layer")")"
else
    check "the machine's disk is over the layer" test "$(disk_backing)" = "$layer"
fi
check "the guest holds what the layer's setup installed" in_guest 'test -f /etc/flth-layer-marker && command -v mkfs.exfat >/dev/null'
check "with a machine id and SSH host keys of its own" in_guest 'test -s /etc/machine-id && test -f /etc/ssh/ssh_host_ed25519_key'
same_tests layer
bash "$VM" down

# Another week is another key, with no layer: the machine is made again, over the box.
export FLTH_LAYER_WEEK=another
bash "$VM" up || { echo "FAIL  a guest boots with no layer for its key"; exit 1; }
check "the machine was made again over the box" test "$(disk_backing)" != "$layer"
check "which holds nothing of the layer" in_guest 'test ! -e /etc/flth-layer-marker'

[ "$failed" = 0 ] && echo "PASS  smoke-layer"
exit "$failed"
