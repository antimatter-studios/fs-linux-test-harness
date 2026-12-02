#!/usr/bin/env bash
#
# layer-scrub.sh -- take out of a guest's disk what no layer may keep, before it is
# shut down and sealed (scripts/guest-layer.sh). Runs as root IN THE GUEST.
#
# Fails, so that no layer is made, if the disk trusts an SSH key that is not the box's.
# LAYER_SCRUB_ROOT names a tree to scrub instead of the running system, for tests; without
# it the script refuses to run anywhere but in a harness guest.
set -euo pipefail

live=0
if [ -z "${LAYER_SCRUB_ROOT:-}" ]; then
    if [ "${FLTH_GUEST:-}" != 1 ]; then
        echo "layer-scrub: not in a harness guest; nothing was touched" >&2
        exit 1
    fi
    live=1
fi
# Never empty: every removal below is under it.
root="${LAYER_SCRUB_ROOT:-/}"

# The layer is built with the box's own key left in place (config.ssh.insert_key=false).
for keys in "${root:?}"/root/.ssh/authorized_keys "${root:?}"/home/*/.ssh/authorized_keys; do
    [ -f "$keys" ] || continue
    if awk '!/^[[:space:]]*($|#)/ && !/vagrant insecure public key/ { other = 1 } END { exit !other }' "$keys"; then
        echo "layer-scrub: $keys trusts a key that is not the box's; no layer is made" >&2
        exit 1
    fi
done

# Identity: each guest booted from the layer makes its own.
: > "${root:?}/etc/machine-id"
# The seed is saved again when its service stops at shutdown, so it is stopped first.
[ "$live" = 0 ] || systemctl stop systemd-random-seed.service
rm -f "${root:?}/var/lib/dbus/machine-id" "${root:?}/var/lib/systemd/random-seed"
# cloud-init's record of the instance that built the layer, and what it was given.
rm -rf "${root:?}"/var/lib/cloud/instance "${root:?}"/var/lib/cloud/instances "${root:?}"/var/lib/cloud/data
rm -f "${root:?}"/var/log/cloud-init.log "${root:?}"/var/log/cloud-init-output.log
rm -f "${root:?}"/etc/ssh/ssh_host_*
mkdir -p "${root:?}/etc/systemd/system/multi-user.target.wants"
cat > "${root:?}/etc/systemd/system/flth-host-keys.service" <<'UNIT'
[Unit]
Description=SSH host keys for a guest booted from a prepared layer
Before=ssh.service
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
UNIT
ln -sf ../flth-host-keys.service "${root:?}/etc/systemd/system/multi-user.target.wants/flth-host-keys.service"

# Caches, logs, histories, scratch.
rm -rf "${root:?}"/var/cache/apt/archives/*.deb "${root:?}"/var/cache/apt/*.bin "${root:?}"/var/lib/apt/lists/*
rm -rf "${root:?}"/var/log/journal/* "${root:?}"/tmp/* "${root:?}"/var/tmp/*
if [ -d "${root:?}/var/log" ]; then find "${root:?}/var/log" -type f -exec sh -c ': > "$1"' _ {} \;; fi
rm -f "${root:?}/root/.bash_history" "${root:?}"/home/*/.bash_history

# Give the freed blocks back, so that they are not in the layer.
if [ "$live" = 1 ]; then
    sync
    fstrim -a
fi
echo "layer-scrub: done"
