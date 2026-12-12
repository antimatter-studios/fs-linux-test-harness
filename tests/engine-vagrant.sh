#!/usr/bin/env bash
#
# engine-vagrant.sh — scripts/lib/engine-vagrant.sh against stubbed
# `vagrant`, `ssh`, `ps` and `uname`.
#
# What is pinned: the mapping of Vagrant's states onto the engine's four,
# with `unknown` wherever the answer was not actually given; waiting out
# Vagrant's machine lock; the process match that liveness and the reaper
# rest on; and the rule that a script is only sent twice when the
# connection changed.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox
# These check the low profile's defaults.
export FLTH_RESOURCE_PROFILE=low

BIN="$SANDBOX/bin"
mkdir -p "$BIN"
export STUBDIR="$SANDBOX/stubdir"
mkdir -p "$STUBDIR"
printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"

# vagrant: `status` answers from $STUBDIR/status (a Vagrant state name),
# refusing with the lock message $STUBDIR/locked times first; `ssh-config`
# prints $STUBDIR/ssh-config; everything is logged.
cat > "$BIN/vagrant" <<'STUB'
#!/usr/bin/env bash
echo "vagrant $* cwd=$PWD dot=$VAGRANT_DOTFILE_PATH disposable=${FLTH_VM_DISPOSABLE:-unset} port=${FLTH_VM_SSH_PORT:-unset} tmpdir=${TMPDIR:-}" >> "$STUBDIR/log"
[ "$1" != up ] || echo "boot kernel=${FLTH_VM_BOOT_KERNEL:-} initrd=${FLTH_VM_BOOT_INITRD:-} cmdline=${FLTH_VM_BOOT_CMDLINE:-}" >> "$STUBDIR/log"
n="$(cat "$STUBDIR/locked" 2>/dev/null || echo 0)"
if [ "$n" -gt 0 ]; then
    echo $((n - 1)) > "$STUBDIR/locked"
    echo "An action 'status' was attempted on the machine 'default', but another process is already executing an action on the machine. Vagrant locks each machine for access by only one process at a time." >&2
    exit 1
fi
case "$1" in
    destroy)
        if [ -f "$STUBDIR/destroy-error" ]; then
            cat "$STUBDIR/destroy-error" >&2
            exit 7
        fi
        ;;
    status)
        [ -f "$STUBDIR/status" ] || { echo "boom" >&2; exit 1; }
        echo "1700000000,default,metadata,provider,qemu"
        echo "1700000000,default,state,$(cat "$STUBDIR/status")"
        ;;
    ssh-config) cat "$STUBDIR/ssh-config" ;;
esac
exit 0
STUB
# ssh: runs the script from stdin locally; exits $STUBDIR/ssh-exit
# (default: the script's own status); counts invocations.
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
# `ps -o stat= -p PID`: the state of the pid Vagrant's qemu.pid names.
if [ "${1:-}" = -o ] && [ "${2:-}" = stat= ]; then
    [ -s "$STUBDIR/ps-stat" ] || exit 1
    cat "$STUBDIR/ps-stat"; exit 0
fi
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

make_consumer "$SANDBOX/c" engine-test
export FLTH_CONFIG="$SANDBOX/c/fs-linux-test-harness.toml"
. "$REPO/scripts/lib/common.sh"
flth_load
engine_prepare
ID="$(engine_identity)"
engine_vagrant_prepare_disk_tmp() { :; }

check_eq "$VAGRANT_DOTFILE_PATH" "$FLTH_CACHE_DIR/machines/shared-debian-12-disk-tmp/vagrant" "machine state goes to the shared guest's machine directory"
check_eq "$VAGRANT_CWD" "$REPO/vagrant" "the Vagrantfile is the harness's own"
check_eq "$FLTH_VM_NAME|$FLTH_VM_MEMORY|$FLTH_VM_CPUS|$FLTH_VM_DISK|$FLTH_VM_SSH_PORT|$FLTH_VM_DEADLINE_MINUTES" \
    "shared-debian-12-disk-tmp|2G|2|64G|50200|480" "the low resource profile reaches the Vagrantfile through FLTH_VM_*"
check_eq "${FLTH_SHARE_DIR-unset}|${FLTH_REPO_DIR-unset}" "unset|unset" "and no host directory to share at boot: a run attaches its own (#222)"
# shellcheck disable=SC2153  # exported by engine_prepare
check_contains "$FLTH_VM_QMP" "$FLTH_STATE_DIR/qmp/" "QMP's socket is under FLTH_STATE_DIR, where a socket path is short"
check_eq "$FLTH_VM_SLOTS|$FLTH_VM_MEM_DIR" "32|$FLTH_STATE_DIR/tmp" "32 slots for runs' trees on every profile, and the memory backend beside the overlay"
check_eq "$ID" "$VAGRANT_DOTFILE_PATH" "the identity is the dotfile path, which QEMU's disk path contains"

# --- firmware links, by host ---------------------------------------------

fw_for() {
    # fw_for <uname -s> <uname -m>
    printf '#!/bin/sh\ncase "$1" in -s) echo %s ;; -m) echo %s ;; esac\n' "$1" "$2" > "$BIN/uname"
    chmod +x "$BIN/uname"
    # flth_load exported the real host's architecture as the guest's; each case
    # here is a host booting a guest of its own architecture.
    unset FLTH_QEMU_DIR FLTH_GUEST_ARCH
    rm -rf "$FLTH_CACHE_DIR/firmware"
    FLTH_FIRMWARE_CODE=/fw/code.fd FLTH_FIRMWARE_VARS=/fw/vars.fd engine_prepare
}
fw_for Linux aarch64
check_eq "${FLTH_QEMU_DIR:-}" "$FLTH_CACHE_DIR/firmware" "Linux aarch64 gets a firmware directory"
check_eq "$(readlink "$FLTH_QEMU_DIR/edk2-aarch64-code.fd")|$(readlink "$FLTH_QEMU_DIR/edk2-arm-vars.fd")" \
    "/fw/code.fd|/fw/vars.fd" "linking the provider's names to the host's firmware"
fw_for Linux x86_64
check_eq "${FLTH_QEMU_DIR:-unset}" unset "Linux x86_64 needs no firmware (SeaBIOS)"
fw_for Darwin arm64
check_eq "${FLTH_QEMU_DIR:-unset}" unset "macOS uses Homebrew QEMU's own firmware"
rm -f "$BIN/uname"

# --- the guest layer: the machine matches it ------------------------------

# shellcheck disable=SC2030  # each case in a subshell of its own, on purpose
(
    engine_state() { cat "$STUBDIR/layer-state"; }
    engine_destroy() { echo destroy >> "$STUBDIR/layer-log"; rm -f "$(engine_vagrant_layer_record)"; }
    want=''
    engine_vagrant_find_layer() { ENGINE_VAGRANT_LAYER_ID="$want"; }
    record="$(engine_vagrant_layer_record)"
    apply() { echo "$1" > "$STUBDIR/layer-state"; want="$2"; : > "$STUBDIR/layer-log"; engine_vagrant_apply_layer 2>/dev/null; }
    seen() { printf '%s|%s' "$(cat "$record" 2>/dev/null)" "$(cat "$STUBDIR/layer-log")"; }
    rm -f "$record"
    apply stopped ''; check_eq "$(seen)" '|' "with no layer nothing happens to a machine"
    apply absent k1; check_eq "$(seen)" 'k1|' "a new machine records its layer's key"
    apply stopped k1; check_eq "$(seen)" 'k1|' "the same key keeps the machine"
    apply stopped k2; check_eq "$(seen)" 'k2|destroy' "another key destroys it and records the new one"
    apply stopped ''; check_eq "$(seen)" '|destroy' "a layer gone destroys the machine made over it"
    apply stopped k3; check_eq "$(seen)" 'k3|destroy' "a machine made over the box is made again over a layer"
    apply unknown k4; check_eq "$?|$(seen)" '1|k3|' "an unread state destroys nothing and does not boot"
    rm -f "$record"
    # A check inside this subshell counts only if the subshell says so.
    [ "$fails" = 0 ] || exit 1
) || bad "a layer case failed"
# shellcheck disable=SC2031
(
    unset FLTH_LAYER_DIR FLTH_LAYER_SETUP
    FLTH_VM_LAYER=/stale engine_vagrant_find_layer
    check_eq "${FLTH_VM_LAYER:-}|$ENGINE_VAGRANT_LAYER_ID" '|' "layers are off unless configured"
    CFG_vm_guest=debian-13
    check_contains "$(bash "$REPO/scripts/guest-layer.sh" box-pin debian-13)" "cloud-image/debian-13 " \
        "the box and version come from the Vagrantfile"
)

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

# --- engine_state ---------------------------------------------------------

state_for() { rm -f "$STUBDIR/status"; [ -n "$1" ] && echo "$1" > "$STUBDIR/status"; engine_state 2>/dev/null; }
check_eq "$(state_for not_created)" absent "not_created is absent"
check_eq "$(state_for stopped)" stopped "stopped (the stock provider and the macOS fork) is stopped"
check_eq "$(state_for poweroff)" stopped "poweroff is stopped"
check_eq "$(state_for paused)" unknown "a state it does not know is unknown"
check_eq "$(state_for '')" unknown "a status Vagrant could not give is unknown"
check_eq "$(state_for running)" unknown "Vagrant's 'running' with no VM process is a disagreement: unknown"
# A QEMU KILLED ABRUPTLY THAT NOTHING HAS REAPED YET. vagrant-qemu calls a machine
# running when kill(0) reaches the pid in its qemu.pid, and kill(0) reaches a zombie.
# The process table, read by args, has no QEMU of ours: the VM has stopped. The
# pid file goes, so Vagrant says `stopped` too and the next `up` boots (smoke run
# 46746619323, "an abrupt QEMU stop", debian-13).
export VAGRANT_HOME="$SANDBOX/vagrant-home"
mkdir -p "$VAGRANT_DOTFILE_PATH/machines/default/qemu" "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test"
echo vq_test > "$VAGRANT_DOTFILE_PATH/machines/default/qemu/id"
echo 4242 > "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test/qemu.pid"
echo 'Z' > "$STUBDIR/ps-stat"
check_eq "$(state_for running)" stopped "Vagrant's 'running' over a QEMU that is a zombie is stopped"
check_eq "$([ -e "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test/qemu.pid" ] && echo kept || echo removed)" removed \
    "and the zombie's pid file is removed, so Vagrant agrees"
echo 4242 > "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test/qemu.pid"
echo 'S' > "$STUBDIR/ps-stat"
check_eq "$(state_for running)" unknown "a live process under that pid that is not our QEMU is still a disagreement"
check_eq "$([ -e "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test/qemu.pid" ] && echo kept || echo removed)" kept \
    "and its pid file is left alone"
rm -f "$STUBDIR/ps-stat" "$VAGRANT_HOME/tmp/vagrant-qemu/vq_test/qemu.pid"
check_eq "$(state_for running)" unknown "with no pid file to read, the disagreement stands"
printf '%s\n' "qemu-system-aarch64 -drive file=$ID/machines/default/qemu/x/linked-box.img" > "$STUBDIR/ps"
: > "$STUBDIR/log"
check_eq "$(state_for stopped)" running "a live VM process is running"
check_eq "$(grep -c 'vagrant status' "$STUBDIR/log" | tr -d ' ')" 0 "without asking Vagrant (it costs seconds per call)"
touch "$STUBDIR/ps-fails"
check_eq "$(state_for running)" running "with the process table unreadable, Vagrant's answer stands"
rm -f "$STUBDIR/ps-fails"; printf 'init\n' > "$STUBDIR/ps"

echo 3 > "$STUBDIR/locked"; : > "$STUBDIR/log"
check_eq "$(state_for stopped)" stopped "a state behind Vagrant's machine lock is waited for"
check_eq "$(grep -c 'vagrant status' "$STUBDIR/log" | tr -d ' ')" 4 "retrying until the lock is released"
check_contains "$(cat "$STUBDIR/log")" "cwd=$REPO/vagrant" "running vagrant from the harness's Vagrantfile directory"

# --- engine_run -----------------------------------------------------------

printf 'Host default\n  Port 50122\n' > "$STUBDIR/ssh-config"
rm -f "$FLTH_MACHINE_DIR/ssh-config"
out="$(engine_run 'echo "quoted  spaces"; echo err >&2; exit 6' 2>"$SANDBOX/err")"
check_eq "$?" 6 "run returns the script's exit status"
check_eq "$out" "quoted  spaces" "and its stdout, quoting intact"
check_eq "$(cat "$SANDBOX/err")" "err" "and its stderr"
check_eq "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "$(cat "$STUBDIR/ssh-config")" "ssh settings are cached from vagrant ssh-config"
check_contains "$(cat "$STUBDIR/ssh-log")" "-F $FLTH_MACHINE_DIR/ssh-config" "ssh is plain ssh with those settings"
check_contains "$(cat "$STUBDIR/ssh-log")" "default -T sudo bash -s" "with the script on stdin, run as root"
check_contains "$(cat "$STUBDIR/ssh-log")" "-o ControlPath=$FLTH_STATE_DIR/ssh/" "over a shared connection, whose socket is short and outside every repository"
check_contains "$(cat "$STUBDIR/ssh-log")" "-o ControlMaster=yes" "the master is opened deliberately"
check_contains "$(cat "$STUBDIR/stdin")" "export FLTH_GUEST=1" "a command run in the guest is told it is in the guest"
check_contains "$(cat "$STUBDIR/ssh-log")" "-N -f default" "detached, with no command and none of the caller's streams"
check_lacks "$(grep 'bash -s' "$STUBDIR/ssh-log")" "ControlMaster" "and the call that carries the script is only a client of it"

: > "$STUBDIR/log"; : > "$STUBDIR/ssh-log"
engine_run 'true'
check_eq "$(grep -c ssh-config "$STUBDIR/log" | tr -d ' ')" 0 "a cached config costs no vagrant call"

echo 255 > "$STUBDIR/ssh-exit"; : > "$STUBDIR/ssh-log"
engine_run 'true'; rc=$?
check_eq "$rc" 255 "a 255 with unchanged settings is returned, not retried"
check_eq "$(grep -c 'bash -s' "$STUBDIR/ssh-log" | tr -d ' ')" 1 "so a script that may already have run is sent once"

printf 'Host default\n  Port 50123\n' > "$STUBDIR/ssh-config"; : > "$STUBDIR/ssh-log"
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

# --- the virtiofs socket's directory ---------------------------------------

# The macOS provider creates each virtiofs socket as
# $TMPDIR/vqemu-<machine id>-virtiofs<n>.sock, and a Unix socket path is
# limited to about 104 bytes. The caller's TMPDIR can be anything — a
# consumer's scratch directory inside its checkout — so `vagrant up` is
# given a short one the harness controls.
: > "$STUBDIR/log"
deep="$SANDBOX/a-consumer-checkout-somewhere/with/a/scratch/directory/that/is/deep/enough/to/overflow/tmp"
mkdir -p "$deep"
# The state directory is short here on purpose: the sandbox lives under
# whatever TMPDIR ran this test, which is the very thing being ruled out.
short_state="$(mktemp -d "${FLTH_TEST_SOCKET_ROOT:-/tmp}/flth.XXXXXX")"
FLTH_STATE_DIR="$short_state" TMPDIR="$deep" engine_up 2>/dev/null
check_eq "$?" 0 "up succeeds with a deep caller TMPDIR"
up_tmp="$(sed -n 's/^vagrant up .* tmpdir=//p' "$STUBDIR/log")"
check_eq "$up_tmp" "$short_state/tmp" "vagrant up is given the harness's own short TMPDIR, not the caller's"
mode="$(stat -c %a "$up_tmp" 2>/dev/null || stat -f %Lp "$up_tmp")"
check_eq "${mode: -3}" 700 "a directory only this user can use"
rm -rf "$short_state"

long_state="$SANDBOX/$(printf 'x%.0s' $(seq 1 80))"
printf '#!/bin/sh\ncase "$1" in -s) echo Darwin ;; -m) echo arm64 ;; esac\n' > "$BIN/uname"; chmod +x "$BIN/uname"
: > "$STUBDIR/log"
out="$(FLTH_STATE_DIR="$long_state" TMPDIR="$deep" engine_up 2>&1)"
check_eq "$?" 1 "on macOS, up refuses when even the harness's socket directory is too long for a socket"
check_contains "$out" "$long_state/tmp" "naming the path"
check_contains "$out" "$(( ${#long_state} + 4 + 36 )) bytes" "and how long the socket path would be"
check_eq "$(grep -c 'vagrant up' "$STUBDIR/log" | tr -d ' ')" 0 "without starting a boot that cannot share"
printf '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac\n' > "$BIN/uname"
FLTH_STATE_DIR="$long_state" TMPDIR="$deep" engine_up 2>/dev/null
check_eq "$?" 0 "on Linux, which shares over 9p and makes no socket, the same path boots"
rm -f "$BIN/uname"

# --- disposable and provisioning boots ---------------------------------------

# The Vagrantfile is evaluated by every vagrant command, `status` and
# `halt` included, so the flag is always exported; only `up` reads it.
check_eq "${FLTH_VM_DISPOSABLE:-unset}" 1 "every Vagrant call sees a disposable machine unless told otherwise"
: > "$STUBDIR/log"
engine_up 2>/dev/null
check_contains "$(grep '^vagrant up' "$STUBDIR/log")" "disposable=1" "a plain up boots disposable: the run's writes are discarded"
: > "$STUBDIR/log"
engine_up --persist 2>/dev/null

key="$VAGRANT_DOTFILE_PATH/machines/default/qemu/private_key"
mkdir -p "$(dirname "$key")"
printf shared-private-key > "$key"
engine_up --persist 2>/dev/null
check_eq "$(cat "$key" 2>/dev/null)" shared-private-key "a prepared shared disk keeps its matching SSH key"
check_contains "$(grep '^vagrant up' "$STUBDIR/log")" "disposable=0" "up --persist boots a machine whose writes reach its disk"
check_eq "${FLTH_VM_DISPOSABLE:-unset}" 1 "and only that boot: the next Vagrant call is back to disposable"

mkdir -p "$(dirname "$key")"
printf profile-private-key > "$key"
FLTH_PROFILE_ID=profile-fingerprint engine_up --persist 2>/dev/null
check_eq "$(cat "$key" 2>/dev/null)" profile-private-key "a profile preparation retry keeps the key its persistent disk authorized"
FLTH_PROFILE_ID=profile-fingerprint engine_up 2>/dev/null
check_eq "$(cat "$key" 2>/dev/null)" profile-private-key "a disposable profile boot keeps that same matching SSH key"
engine_destroy 2>/dev/null
check_eq "$([ -f "$key" ] && echo stale)" '' "destroy forgets the key when its prepared disk goes"

# --- the serial console (#61) -----------------------------------------------

# The Vagrantfile logs the guest's console here; a failed boot prints it.
# Every boot starts it afresh, and one that never reached QEMU must not
# show the last boot's console as if it were its own.
check_eq "${FLTH_VM_CONSOLE_LOG:-unset}" "$FLTH_MACHINE_DIR/console.log" \
    "the Vagrantfile is told to log the console in the machine directory"
check_eq "$(engine_console_log)" "$FLTH_MACHINE_DIR/console.log" "and engine_console_log names the same file"
echo "the last boot's console" > "$FLTH_MACHINE_DIR/console.log"
engine_up 2>/dev/null
check_eq "$(test -e "$FLTH_MACHINE_DIR/console.log" && echo stale || echo cleared)" cleared \
    "a boot clears the last boot's console before it starts"

# --- engine_copy ------------------------------------------------------------

echo data > "$SANDBOX/img.bin"
check_eq "$(engine_copy "$SANDBOX/img.bin")" "/share/img.bin" "copy prints the guest path"
check_eq "$(cat "$FLTH_SHARE_HOST/img.bin")" data "and the file is in the share"

# --- the SSH forward port (#49) ---------------------------------------------

# QEMU cannot forward a port another socket holds, and the configured one
# sits inside Linux's ephemeral range, so any outgoing connection on the
# host can be holding it at boot. A boot takes the configured port when it
# is free and another free one when it is not, on every attempt, so a
# retry routes around the busy port instead of failing on it again.
command -v perl >/dev/null || { fail "perl is required to hold a port (it is in every macOS and Debian base install)"; finish engine-vagrant; }
bindable() { perl -MIO::Socket::INET -e 'exit(IO::Socket::INET->new(LocalAddr => "0.0.0.0", LocalPort => $ARGV[0], Proto => "tcp", Listen => 1) ? 0 : 1)' "$1"; }
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(LocalAddr => "0.0.0.0", LocalPort => 0, Proto => "tcp", Listen => 1) or die; open(my $f, ">", $ARGV[0]) or die; print $f $s->sockport, "\n"; close $f; sleep 60' "$SANDBOX/held-port" &
holder=$!
held=""
for _ in $(seq 50); do held="$(cat "$SANDBOX/held-port" 2>/dev/null)"; [ -n "$held" ] && break; perl -e 'select(undef, undef, undef, 0.1)'; done
make_consumer "$SANDBOX/ported" port-test '[vm]' "ssh_port = $held"
export FLTH_CONFIG="$SANDBOX/ported/fs-linux-test-harness.toml"
flth_load
engine_prepare
: > "$STUBDIR/log"
# A short state directory: the machine's SSH control socket lives there,
# and a socket path is limited to about 100 bytes.
port_state="$(mktemp -d "${FLTH_TEST_SOCKET_ROOT:-/tmp}/flth.XXXXXX")"
FLTH_STATE_DIR="$port_state" engine_up 2>/dev/null
rm -rf "$port_state"
got="$(grep '^vagrant up' "$STUBDIR/log" | sed -n 's/.* port=\([0-9a-z]*\).*/\1/p')"
check_eq "$(case "$got" in ('' | *[!0-9]*) echo "no port: '$got'" ;; ("$held") echo same ;; (*) echo moved ;; esac)" moved "a configured port another socket holds is not handed to the boot ($held)"
check_eq "$( [ -n "$got" ] && [ "$got" != unset ] && bindable "$got" && echo free || echo "not free: $got")" free "the boot gets a port nothing holds"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

# Profiles export exact boot assets on every host, including the captured root.
mkdir -p "$FLTH_MACHINE_DIR/boot"
printf '6.12-profile\n' > "$FLTH_MACHINE_DIR/boot/release"
printf kernel > "$FLTH_MACHINE_DIR/boot/vmlinuz"
printf initrd > "$FLTH_MACHINE_DIR/boot/initrd.img"
printf 'root=UUID=profile-root ro console=ttyS0\n' > "$FLTH_MACHINE_DIR/boot/cmdline"
: > "$STUBDIR/log"
engine_up 2>/dev/null
check_contains "$(cat "$STUBDIR/log")" "kernel=$FLTH_MACHINE_DIR/boot/vmlinuz initrd=$FLTH_MACHINE_DIR/boot/initrd.img cmdline=root=UUID=profile-root ro console=ttyS0" \
    "the engine passes exact profile boot assets and command line to Vagrant"
engine_forget_kernel
check_eq "$([ -e "$FLTH_MACHINE_DIR/boot/cmdline" ] && echo stale)" '' "forgetting a prepared kernel also forgets its root command line"

# --- destruction behind another Vagrant action (#240) ----------------------

# The real abrupt-stop smoke hit this after a new boot. A stub holds the
# exact same machine action lock for a fixed number of attempts.
: > "$STUBDIR/log"
echo 2 > "$STUBDIR/locked"
rc=0
engine_destroy 2>"$SANDBOX/destroy-retry.err" || rc=$?
check_eq "$rc" 0 "destroy waits out a transient Vagrant machine lock"
check_eq "$(grep -c '^vagrant destroy ' "$STUBDIR/log")" 3 "destroy retries until the other Vagrant action releases the lock"
check_lacks "$(cat "$SANDBOX/destroy-retry.err")" 'Vagrant locks each machine' "successful destruction hides intermediate lock diagnostics"

# Exhaustion must leave the disks' credentials and boot metadata intact.
key="$VAGRANT_DOTFILE_PATH/machines/default/qemu/private_key"
mkdir -p "$(dirname "$key")" "$FLTH_MACHINE_DIR/boot"
printf key > "$key"
printf kernel > "$FLTH_MACHINE_DIR/boot/vmlinuz"
: > "$STUBDIR/log"
echo 4 > "$STUBDIR/locked"
rc=0
ENGINE_VAGRANT_LOCK_TRIES=2 engine_destroy 2>"$SANDBOX/destroy-exhausted.err" || rc=$?
check_eq "$rc" 1 "destroy refuses after its machine-lock retry bound"
check_eq "$(grep -c '^vagrant destroy ' "$STUBDIR/log")" 3 "persistent contention gets only the bounded number of attempts"
check_contains "$(cat "$SANDBOX/destroy-exhausted.err")" '[vagrant]' "exhausted destruction reports the final Vagrant diagnostic"
check_eq "$(cat "$key" "$FLTH_MACHINE_DIR/boot/vmlinuz" 2>/dev/null)" keykernel "failed destruction preserves the private key, cache and boot assets"

# A failure unrelated to contention is not retryable.
echo 0 > "$STUBDIR/locked"
printf 'destroy failed for another reason\n' > "$STUBDIR/destroy-error"
: > "$STUBDIR/log"
rc=0
engine_destroy 2>"$SANDBOX/destroy-failed.err" || rc=$?
check_eq "$rc" 7 "destroy keeps a non-lock failure status"
check_eq "$(grep -c '^vagrant destroy ' "$STUBDIR/log")" 1 "a non-lock destruction failure is never retried"
check_contains "$(cat "$SANDBOX/destroy-failed.err")" 'destroy failed for another reason' "the original non-lock diagnostic is preserved"

finish engine-vagrant
