#!/usr/bin/env bash
#
# engine-common.sh — what the engine interface (lib/engine.sh) promises that both
# engines keep, held to each (#355): the environment engine_prepare hands the
# boot, engine_copy, the kernel a profile keeps, and the SSH port a boot takes.
# The QEMU engine inherits these from lib/engine-vagrant.sh, so this file runs on
# the engine FLTH_ENGINE names (Vagrant by default) and engine-common-qemu.sh on
# qemu. What only one engine does is tests/engine-vagrant.sh's or engine-qemu.sh's.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox
# These check the low profile's defaults.
export FLTH_RESOURCE_PROFILE=low
ENGINE="${FLTH_ENGINE:-vagrant}"

make_consumer "$SANDBOX/c" "engine-common-$ENGINE"
export FLTH_CONFIG="$SANDBOX/c/fs-linux-test-harness.toml"
. "$REPO/scripts/lib/common.sh"
flth_load
engine_prepare
check_eq "$(if type -t engine_qemu_args >/dev/null; then echo qemu; else echo vagrant; fi)" "$ENGINE" "the $ENGINE engine is the one under test"

# --- what engine_prepare exports -------------------------------------------

check_eq "$FLTH_VM_NAME|$FLTH_VM_MEMORY|$FLTH_VM_CPUS|$FLTH_VM_DISK|$FLTH_VM_SSH_PORT|$FLTH_VM_DEADLINE_MINUTES" \
    "shared-debian-12-disk-tmp|2G|2|64G|50200|480" "the low resource profile reaches the boot through FLTH_VM_*"
check_eq "${FLTH_SHARE_DIR-unset}|${FLTH_REPO_DIR-unset}" "unset|unset" "and no host directory to share at boot: a run attaches its own (#222)"
# shellcheck disable=SC2153  # exported by engine_prepare
check_contains "$FLTH_VM_QMP" "$FLTH_STATE_DIR/qmp/" "QMP's socket is under FLTH_STATE_DIR, where a socket path is short"
check_eq "$FLTH_VM_SLOTS|$FLTH_VM_MEM_DIR" "32|$FLTH_STATE_DIR/tmp" "32 slots for runs' trees on every profile, and the memory backend beside the overlay"
check_eq "$(engine_console_log)" "$FLTH_MACHINE_DIR/console.log" "the console log is the machine's"

# --- engine_copy ------------------------------------------------------------

echo data > "$SANDBOX/img.bin"
check_eq "$(engine_copy "$SANDBOX/img.bin")" "/share/img.bin" "copy prints the guest path"
check_eq "$(cat "$FLTH_SHARE_HOST/img.bin")" data "and the file is in the share"

# --- the kernel a profile keeps (#225) --------------------------------------

mkdir -p "$FLTH_MACHINE_DIR/boot"
printf '6.12-profile\n' > "$FLTH_MACHINE_DIR/boot/release"
printf kernel > "$FLTH_MACHINE_DIR/boot/vmlinuz"
printf initrd > "$FLTH_MACHINE_DIR/boot/initrd.img"
printf 'root=UUID=profile-root ro console=ttyS0\n' > "$FLTH_MACHINE_DIR/boot/cmdline"
engine_forget_kernel
check_eq "$([ -e "$FLTH_MACHINE_DIR/boot/cmdline" ] && echo stale)" '' "forgetting a prepared kernel also forgets its root command line"
check_eq "$([ -e "$FLTH_MACHINE_DIR/boot/vmlinuz" ] || [ -e "$FLTH_MACHINE_DIR/boot/initrd.img" ] || [ -e "$FLTH_MACHINE_DIR/boot/release" ] && echo stale)" '' "and the kernel, initrd and release beside it"
check_eq "$([ -d "$FLTH_MACHINE_DIR/boot" ] && echo kept || echo removed)" removed "leaving no empty directory"

# --- the SSH forward port (#49) ---------------------------------------------

# QEMU cannot forward a port another socket holds, and the configured one sits
# inside Linux's ephemeral range, so any outgoing connection on the host can be
# holding it at boot. Both engines pick the port with engine_vagrant_ssh_port: the
# configured one when it is free, and another free one when it is not.
command -v perl >/dev/null || { fail "perl is required to hold a port (it is in every macOS and Debian base install)"; finish "engine-common-$ENGINE"; }
bindable() { perl -MIO::Socket::INET -e 'exit(IO::Socket::INET->new(LocalAddr => "0.0.0.0", LocalPort => $ARGV[0], Proto => "tcp", Listen => 1) ? 0 : 1)' "$1"; }
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(LocalAddr => "0.0.0.0", LocalPort => 0, Proto => "tcp", Listen => 1) or die; open(my $f, ">", $ARGV[0]) or die; print $f $s->sockport, "\n"; close $f; sleep 60' "$SANDBOX/held-port" &
holder=$!
held=""
for _ in $(seq 50); do held="$(cat "$SANDBOX/held-port" 2>/dev/null)"; [ -n "$held" ] && break; perl -e 'select(undef, undef, undef, 0.1)'; done
got="$(engine_vagrant_ssh_port "$held")"
check_eq "$(case "$got" in ('' | *[!0-9]*) echo "no port: '$got'" ;; ("$held") echo same ;; (*) echo moved ;; esac)" moved "a configured port another socket holds is not handed to the boot ($held)"
check_eq "$( [ -n "$got" ] && bindable "$got" && echo free || echo "not free: $got")" free "the boot gets a port nothing holds"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
free="$(engine_vagrant_ssh_port "$got")"
check_eq "$free" "$got" "a configured port nothing holds is the one taken"

finish "engine-common-$ENGINE"
