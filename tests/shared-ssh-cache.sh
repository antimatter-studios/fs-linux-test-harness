#!/usr/bin/env bash
# Default guests prepared with a persistent SSH key must not use the state
# directory where older harness versions forgot it before every boot.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

make_consumer "$SANDBOX/one" ssh-cache-one
make_consumer "$SANDBOX/two" ssh-cache-two

legacy="$FLTH_CACHE_DIR/machines/shared-debian-12"
mkdir -p "$legacy/vagrant/machines/default/qemu"
touch "$legacy/disk-tmp-ready"
printf 'prepared guest key\n' > "$legacy/vagrant/machines/default/qemu/private_key"

machine_for() {
    (cd "$1" && "$REPO/scripts/vm.sh" config) | sed -n 's/^machine=//p'
}

machine="$(machine_for "$SANDBOX/one")"
check_eq "${machine#"$FLTH_CACHE_DIR"/machines/}" shared-debian-12-disk-tmp \
    'a persistent-key guest has its own cache identity'
check_eq "$(machine_for "$SANDBOX/two")" "$machine" \
    'consumers with the same boot contract still share one machine'
check_eq "$(test -f "$machine/disk-tmp-ready" && echo ready)" '' \
    'the marked legacy disk is never taken as a prepared current disk'
check_eq "$(cat "$legacy/vagrant/machines/default/qemu/private_key")" 'prepared guest key' \
    'the legacy cache and its key are left intact'

finish shared-ssh-cache
