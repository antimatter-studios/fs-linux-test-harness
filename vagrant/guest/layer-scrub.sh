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
# A line is that key only if its type and key are Vagrant's published insecure ones
# (github.com/hashicorp/vagrant, keys/vagrant.pub), with nothing before them: a comment
# says nothing, and options change what a key may do. The one exception is in root's file:
# cloud-init (disable_root) puts a command before the key that refuses the login, and that
# exact command is taken off before the key is compared.
box_keys='ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA6NF8iallvQVp22WDkTkyrtvp9eWW6A8YVr+kz4TjGYe7gHzIw+niNltGEFHzD8+v1I2YJ6oXevct1YeS0o9HZyN1Q9qgCgzUFtdOKLv6IedplqoPkcmF0aYet2PkEDo3MlTBckFXPITAMzF8dJSIFo9D8HfdOV0IAdx4O7PtixWKn5y2hMNG0zQPyUecp4pzC6kivAIhyfHilFR61RGL+GPXQ2MWZWFYbAGjyiYJnAmCP3NOTd0jMZEnDkbUvxhMmBYSdETk1rRgm+R4LOzFUGaHqHDLKLX+FIPKcF96hrucXzcWyLbIbEgE98OHlnVYCzRdK8jlqm8tehUc9c9WhQ=='
box_keys="$box_keys|ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN1YdxBpNlzxDqfJyw/QKow1F+wvG9hXGoqiysfJOn5Y"
# THE BUILDING ENGINE'S OWN KEY IS TAKEN OUT FIRST: the QEMU engine seeds a key
# of its own into the guest to run the setup, and a layer must not keep it. What
# is left must still be the box's, or another key stops the layer.
seed_keys="${FLTH_LAYER_SEED_KEY:-}"
for keys in "${root:?}"/root/.ssh/authorized_keys "${root:?}"/home/*/.ssh/authorized_keys; do
    [ -f "$keys" ] || continue
    if [ -n "$seed_keys" ]; then
        awk -v seed="$seed_keys" '
            ($1 " " $2) == seed { next }
            { print }' "$keys" > "$keys.seed-key" && mv "$keys.seed-key" "$keys"
    fi
    root_file=0
    [ "$keys" != "${root:?}/root/.ssh/authorized_keys" ] || root_file=1
    if ! awk -v allowed="$box_keys" -v root_file="$root_file" '
        BEGIN { n = split(allowed, line, "[|]"); for (i = 1; i <= n; i++) ok[line[i]] = 1 }
        root_file { sub(/^no-port-forwarding,no-agent-forwarding,no-X11-forwarding,command="echo \047Please login as the user \\"([a-z_][a-z0-9_-]*|NONE)\\" rather than the user \\"root\\"[.]\047;echo;sleep 10;exit 142" /, "") }
        !/^[[:space:]]*($|#)/ && !(($1 " " $2) in ok) { other = 1 }
        END { exit other }' "$keys"; then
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
rm -f "${root:?}/etc/hostid"
# Debian's open-iscsi writes a new initiator name at start when the file asks for one.
[ ! -f "${root:?}/etc/iscsi/initiatorname.iscsi" ] ||
    printf 'GenerateName=yes\n' > "${root:?}/etc/iscsi/initiatorname.iscsi"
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
