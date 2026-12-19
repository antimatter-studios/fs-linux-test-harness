#!/usr/bin/env bash
#
# engine-shared.sh — what both engines share, held to each (#355): engine_alive's
# process match, which liveness and the reaper rest on, and engine_run's rule
# that a script is only sent twice when the connection changed. Both engines use
# the same code for these, so the same checks run on each: this file on the
# engine FLTH_ENGINE names (Vagrant by default), engine-shared-qemu.sh on qemu.
# Stubbed `vagrant`, `ssh`, `ps` and `pgrep`; a real guest is the smoke run's.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox
export FLTH_RESOURCE_PROFILE=low
ENGINE="${FLTH_ENGINE:-vagrant}"

BIN="$SANDBOX/bin"
mkdir -p "$BIN"
export STUBDIR="$SANDBOX/stubdir"
mkdir -p "$STUBDIR"
# On a Mac under HVF the guest is the Pi box, whose SSH uses Vagrant's
# insecure key. The stand-in host supplies it, as tests/engine-qemu.sh does, so
# the test needs no Vagrant installation or real key.
mkdir -p "$SANDBOX/vagrant-home"
printf 'fixture private key\n' > "$SANDBOX/vagrant-home/insecure_private_key"
export VAGRANT_HOME="$SANDBOX/vagrant-home"
printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
# vagrant: `ssh-config` prints $STUBDIR/ssh-config; everything is logged.
cat > "$BIN/vagrant" <<'STUB'
#!/usr/bin/env bash
echo "vagrant $*" >> "$STUBDIR/log"
[ "$1" != ssh-config ] || cat "$STUBDIR/ssh-config"
exit 0
STUB
# ssh: runs the script from stdin locally; exits $STUBDIR/ssh-exit
# (default: the script's own status); logs every call.
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
echo "ssh $*" >> "$STUBDIR/ssh-log"
if [ -f "$STUBDIR/ssh-exit" ]; then cat > /dev/null; exit "$(cat "$STUBDIR/ssh-exit")"; fi
tee "$STUBDIR/stdin" | bash -s
STUB
cat > "$BIN/ps" <<'STUB'
#!/usr/bin/env bash
[ -f "$STUBDIR/ps-fails" ] && exit 1
# `ps -p <pids>` for pids that have all exited prints nothing and exits 1.
[ "${1:-}" = -p ] && [ -f "$STUBDIR/ps-p-gone" ] && exit 1
cat "$STUBDIR/ps" 2>/dev/null
STUB
# pgrep finds the pids in $STUBDIR/pgrep, and nothing when there is none: never a
# QEMU some other run on this host has up.
cat > "$BIN/pgrep" <<'STUB'
#!/usr/bin/env bash
[ -s "$STUBDIR/pgrep" ] || exit 1
cat "$STUBDIR/pgrep"
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
# The QEMU engine on macOS boots the Pi box, whose SSH config uses Vagrant's
# insecure key; a stand-in host here has none, so provide the fixture key.
mkdir -p "$SANDBOX/vagrant-home"
printf 'fixture private key\n' > "$SANDBOX/vagrant-home/insecure_private_key"
export VAGRANT_HOME="$SANDBOX/vagrant-home"

make_consumer "$SANDBOX/c" "engine-shared-$ENGINE"
export FLTH_CONFIG="$SANDBOX/c/fs-linux-test-harness.toml"
. "$REPO/scripts/lib/common.sh"
flth_load
engine_prepare
ID="$(engine_identity)"
check_eq "$(if type -t engine_qemu_args >/dev/null; then echo qemu; else echo vagrant; fi)" "$ENGINE" "the $ENGINE engine is the one under test"

# Where each engine reads the guest's SSH port from: Vagrant's ssh-config, or
# the port the QEMU engine recorded when it booted.
set_port() {
    if [ "$ENGINE" = qemu ]; then
        mkdir -p "$(engine_qemu_dir)"
        echo "$1" > "$(engine_qemu_dir)/ssh-port"
    else
        printf 'Host default\n  Port %s\n' "$1" > "$STUBDIR/ssh-config"
    fi
}

# --- engine_alive ---------------------------------------------------------

alive() { rc=0; engine_alive "$ID" || rc=$?; echo "$rc"; }
printf '%s\n' "/usr/bin/qemu-system-aarch64 -machine virt -drive file=$ID/machines/default/qemu/vq_x/linked-box.img" > "$STUBDIR/ps"
check_eq "$(alive)" 0 "a qemu-system process naming the machine's disk is alive"
printf '%s\n' "qemu-system-x86_64 -drive file=$ID/machines/default/qemu/x/linked-box.img" > "$STUBDIR/ps"
check_eq "$(alive)" 0 "matched by process name, with or without a path"
printf '%s\n' "bash -c pgrep -f $ID/machines/default/qemu" "vim $ID/notes" > "$STUBDIR/ps"
check_eq "$(alive)" 1 "a shell whose command line merely mentions the path is not a VM"
printf '%s\n' "qemu-system-aarch64 -drive file=${ID}-old/machines/default/linked-box.img" > "$STUBDIR/ps"
check_eq "$(alive)" 1 "another machine whose path merely starts with this one's is not this VM"
touch "$STUBDIR/ps-fails"
check_eq "$(alive)" 2 "an unreadable process table is 2, not 'not running'"
rm -f "$STUBDIR/ps-fails"; : > "$STUBDIR/ps"
check_eq "$(alive)" 2 "and so is an empty one"
printf 'init\n' > "$STUBDIR/ps"
# A QEMU THAT EXITS BETWEEN pgrep FINDING IT AND ps READING IT (#205). A guest that
# powered itself off was reported as "the process table could not be read", and the
# console that said it powered off was never read. The pid pgrep gave is gone, so
# `ps -p` finds nothing: that is a VM that has stopped, not an unreadable table.
bash -c 'exit 0' & gone=$!; wait "$gone"
printf '%s\n' "$gone" > "$STUBDIR/pgrep"
: > "$STUBDIR/ps-p-gone"
check_eq "$(alive)" 1 "a QEMU that exited after pgrep found it is not running, not an unreadable table"
rm -f "$STUBDIR/pgrep" "$STUBDIR/ps-p-gone"

# --- engine_run -----------------------------------------------------------

set_port 50122
rm -f "$FLTH_MACHINE_DIR/ssh-config"
out="$(engine_run 'echo "quoted  spaces"; echo err >&2; exit 6' 2>"$SANDBOX/err")"
check_eq "$?" 6 "run returns the script's exit status"
check_eq "$out" "quoted  spaces" "and its stdout, quoting intact"
check_eq "$(cat "$SANDBOX/err")" "err" "and its stderr"
if [ "$ENGINE" = qemu ]; then
    check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "Port 50122" "ssh settings are cached from the port QEMU recorded"
else
    check_eq "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "$(cat "$STUBDIR/ssh-config")" "ssh settings are cached from vagrant ssh-config"
fi
check_contains "$(cat "$STUBDIR/ssh-log")" "-F $FLTH_MACHINE_DIR/ssh-config" "ssh is plain ssh with those settings"
check_contains "$(cat "$STUBDIR/ssh-log")" "default -T sudo bash -s" "with the script on stdin, run as root"
check_contains "$(cat "$STUBDIR/ssh-log")" "-o ControlPath=$FLTH_STATE_DIR/ssh/" "over a shared connection, whose socket is short and outside every repository"
check_contains "$(cat "$STUBDIR/ssh-log")" "-o ControlMaster=yes" "the master is opened deliberately"
check_contains "$(cat "$STUBDIR/stdin")" "export FLTH_GUEST=1" "a command run in the guest is told it is in the guest"
check_contains "$(cat "$STUBDIR/ssh-log")" "-N -f default" "detached, with no command and none of the caller's streams"
check_lacks "$(grep 'bash -s' "$STUBDIR/ssh-log")" "ControlMaster" "and the call that carries the script is only a client of it"

: > "$STUBDIR/log"; : > "$STUBDIR/ssh-log"
if [ "$ENGINE" = qemu ]; then
    mv "$(engine_qemu_dir)/ssh-port" "$SANDBOX/ssh-port"
    engine_run 'true'
    check_eq "$?" 0 "a cached config needs no recorded port"
    mv "$SANDBOX/ssh-port" "$(engine_qemu_dir)/ssh-port"
else
    engine_run 'true'
    check_eq "$(grep -c ssh-config "$STUBDIR/log" | tr -d ' ')" 0 "a cached config costs no vagrant call"
fi

echo 255 > "$STUBDIR/ssh-exit"; : > "$STUBDIR/ssh-log"
engine_run 'true'; rc=$?
check_eq "$rc" 255 "a 255 with unchanged settings is returned, not retried"
check_eq "$(grep -c 'bash -s' "$STUBDIR/ssh-log" | tr -d ' ')" 1 "so a script that may already have run is sent once"

set_port 50123; : > "$STUBDIR/ssh-log"
engine_run 'true'
check_eq "$(grep -c 'bash -s' "$STUBDIR/ssh-log" | tr -d ' ')" 2 "a 255 after which the settings changed is sent again"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "50123" "with the refreshed settings"
rm -f "$STUBDIR/ssh-exit"

# The keepalive gives up on a lost guest after about two minutes. The smoke run's
# lost-guest step sets a shorter one for its own call, on a master of its own.
: > "$STUBDIR/ssh-log"
engine_run 'true'
check_contains "$(cat "$STUBDIR/ssh-log")" "-o ServerAliveInterval=15 -o ServerAliveCountMax=8" "the keepalive gives up after two minutes by default"
shared_control="$(engine_ssh_control)"
: > "$STUBDIR/ssh-log"
FLTH_TEST_SSH_ALIVE_INTERVAL=2 FLTH_TEST_SSH_ALIVE_COUNT=3 engine_run 'true'
short_alive="$(FLTH_TEST_SSH_ALIVE_INTERVAL=2 FLTH_TEST_SSH_ALIVE_COUNT=3 engine_ssh_control; cat "$STUBDIR/ssh-log")"
check_contains "$short_alive" "-o ServerAliveInterval=2 -o ServerAliveCountMax=3" "a test's shorter keepalive reaches ssh"
check_lacks "$short_alive" "ServerAliveInterval=15" "in place of the default"
short_control="$(printf '%s\n' "$short_alive" | sed -n 1p)"
if [ -n "$short_control" ] && [ "$short_control" != "$shared_control" ]; then
    ok "on a master of its own, so the shared one keeps its keepalive"
else
    bad "a shorter keepalive shares the default's master ($short_control)"
fi
check_contains "$short_alive" "ControlPath=$short_control" "and its calls go through that master"

finish "engine-shared-$ENGINE"
