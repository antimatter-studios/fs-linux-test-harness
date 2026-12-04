#!/usr/bin/env bash
#
# engine-qemu.sh — scripts/lib/engine-qemu.sh (#355) against a stand-in
# `qemu-system-*`, `qemu-img`, `ssh`, `ps`, `pgrep` and `uname`.
#
# What is pinned: the QEMU command line is the one vagrant-qemu and the
# Vagrantfile built, with the binary named after the host's architecture and the
# accelerator KVM, or TCG when asked; the published base is never written, a
# disposable boot's overlay is gone once QEMU has it, and --persist keeps one;
# the four states, with `unknown` for an unread process table and for a guest the
# other engine booted (both ways round), and no second QEMU beside a running one;
# what the Vagrantfile provisioned is run in the guest in its order; a stop is
# confirmed by the state; and a run's tree is attached and detached over the
# stand-in QMP. A real guest is the smoke run's.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# Short on purpose: the QMP and virtiofsd sockets are under FLTH_STATE_DIR.
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox

BIN="$SANDBOX/bin"
mkdir -p "$BIN"
export STUBDIR="$SANDBOX/stubdir"
mkdir -p "$STUBDIR"
printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
printf '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) cat "$STUBDIR/arch" 2>/dev/null || echo x86_64 ;; esac\n' > "$BIN/uname"

# qemu-system-*: logs its arguments one a line, notes whether its disk exists,
# then, unless $STUBDIR/qemu-exit says otherwise, "daemonizes": a real process
# that stands for it ($STUBDIR/pid), its pidfile, and the stand-in QMP.
cat > "$BIN/qemu-system-x86_64" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUBDIR/qemu-args"
echo "launch" >> "$STUBDIR/qemu-launches"
disk="$(printf '%s\n' "$@" | sed -n 's/^if=virtio,id=disk0,format=qcow2,file=\([^,]*\).*/\1/p')"
[ -f "$disk" ] && echo present > "$STUBDIR/disk-at-start"
echo "TMPDIR=$TMPDIR" > "$STUBDIR/qemu-env"
if [ -f "$STUBDIR/qemu-exit" ]; then echo "qemu: failed on purpose" >&2; exit "$(cat "$STUBDIR/qemu-exit")"; fi
/bin/sleep 600 </dev/null >/dev/null 2>&1 &
pid=$!
echo "$pid" > "$STUBDIR/pid"
pidfile="$(printf '%s\n' "$@" | sed -n '/^-pidfile$/{n;p;}')"
echo "$pid" > "$pidfile"
printf 'qemu-system-x86_64 %s\n' "$*" > "$STUBDIR/ps-line"
"$FLTH_TEST_QMP_START" "$pid"
STUB
cp "$BIN/qemu-system-x86_64" "$BIN/qemu-system-aarch64"
# qemu-img create: logs, and makes the file it names.
cat > "$BIN/qemu-img" <<'STUB'
#!/usr/bin/env bash
echo "qemu-img $*" >> "$STUBDIR/qemu-img-log"
[ "$1" = create ] || exit 0
[ -f "$STUBDIR/qemu-img-fails" ] && exit 1
args=("$@")
printf 'overlay\n' > "${args[$(($# - 2))]}"
STUB
# ssh: logs; a script on stdin (a -T call) is kept, never run; exits $STUBDIR/ssh-exit or 0.
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
echo "ssh $*" >> "$STUBDIR/ssh-log"
case " $* " in *" -T "*) cat >> "$STUBDIR/ssh-stdin" ;; esac
[ -f "$STUBDIR/ssh-exit" ] && exit "$(cat "$STUBDIR/ssh-exit")"
exit 0
STUB
# ps and pgrep see the stand-in QEMU while its process lives, with the command
# line in $STUBDIR/ps-line; `init` otherwise, so the table is read and empty of
# QEMU. $STUBDIR/ps-fails is a table that cannot be read.
cat > "$BIN/ps" <<'STUB'
#!/usr/bin/env bash
[ -f "$STUBDIR/ps-fails" ] && exit 1
pid="$(cat "$STUBDIR/pid" 2>/dev/null)"
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ -s "$STUBDIR/ps-line" ]; then
    case "$*" in *pid=*) printf '%s %s\n' "$pid" "$(cat "$STUBDIR/ps-line")" ;; *) cat "$STUBDIR/ps-line" ;; esac
    exit 0
fi
[ "${1:-}" = -p ] && exit 1
echo "1 init"
STUB
cat > "$BIN/pgrep" <<'STUB'
#!/usr/bin/env bash
[ -f "$STUBDIR/ps-fails" ] && exit 1
pid="$(cat "$STUBDIR/pid" 2>/dev/null)"
[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ -s "$STUBDIR/ps-line" ] && { echo "$pid"; exit 0; }
exit 1
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
# The stand-in guest never powers itself off, so a graceful halt waits only briefly.
export FLTH_QEMU_ACCEL=kvm FLTH_ENGINE=qemu FLTH_QEMU_HALT_WAIT=2

stand_in_gone() {
    local pid
    pid="$(cat "$STUBDIR/pid" 2>/dev/null)"
    [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null
    rm -f "$STUBDIR/pid"
}
FLTH_AT_EXIT='stand_in_gone'

make_consumer "$SANDBOX/c" engine-qemu
export FLTH_CONFIG="$SANDBOX/c/fs-linux-test-harness.toml" FLTH_SHARED_SLOTS=3
. "$REPO/scripts/lib/common.sh"
flth_load
engine_prepare
ID="$(engine_identity)"
state() { engine_state 2>/dev/null; }
up() { local rc=0; engine_up "$@" 2>"$SANDBOX/up-err" || rc=$?; echo "$rc"; }
arg_after() { sed -n "/^$1\$/{n;p;}" "$STUBDIR/qemu-args"; }

check_eq "$(type -t engine_qemu_args)" function "FLTH_ENGINE=qemu sources the qemu engine (lib/engine.sh)"
check_eq "$ID" "$FLTH_MACHINE_DIR/qemu" "the identity is a directory of the machine's, which QEMU's pidfile names"
check_eq "$(state)" absent "a machine never booted is absent"

# --- the engine switch ------------------------------------------------------------

check_eq "$(FLTH_ENGINE=vagrant bash -c '. "$1/scripts/lib/common.sh"; type -t engine_qemu_args || echo none' _ "$REPO")" none \
    "FLTH_ENGINE=vagrant keeps the Vagrant engine"
check_eq "$(bash -c 'unset FLTH_ENGINE; . "$1/scripts/lib/common.sh"; type -t engine_qemu_args || echo none' _ "$REPO")" none \
    "and Vagrant is the default"
out="$(FLTH_ENGINE=bogus bash -c '. "$1/scripts/lib/common.sh"; . "$1/scripts/lib/engine.sh"' _ "$REPO" 2>&1)"
check_contains "$out" "FLTH_ENGINE must be vagrant or qemu" "an unknown engine is refused by name"

# --- no published disk ------------------------------------------------------------

check_eq "$(up)" 1 "with no published disk the qemu engine does not boot"
check_contains "$(cat "$SANDBOX/up-err")" "only a run profile's published disk" "and says so"
check_eq "$([ -s "$STUBDIR/qemu-launches" ] && echo started || echo none)" none "no QEMU was started"

# --- a disposable boot ------------------------------------------------------------

BASE="$SANDBOX/published/disk.qcow2"
mkdir -p "${BASE%/*}"
printf 'base\n' > "$BASE"
chmod 444 "$BASE"
printf '%s\n' "$BASE" > "$FLTH_MACHINE_DIR/published-base"
RUN_DISK="$(engine_qemu_run_disk)"

check_eq "$(up)" 0 "a disposable boot on the published disk succeeds ($(tail -n 3 "$SANDBOX/up-err" | tr '\n' ' '))"
check_eq "$(state)" running "and the machine is running"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "create -q -f qcow2 -F qcow2 -b $BASE $RUN_DISK $CFG_vm_disk" \
    "the run disk is an overlay of the published base, of the configured size"
check_eq "$(cat "$STUBDIR/disk-at-start" 2>/dev/null)" present "QEMU is given the overlay"
check_eq "$([ -e "$RUN_DISK" ] && echo kept || echo gone)" gone "and it is unlinked once QEMU has it, so it goes with QEMU however it stops"
check_eq "$(cat "$BASE")|$([ -w "$BASE" ] && echo writable || echo read-only)" "base|read-only" "the base is untouched and read-only"
check_eq "$(cat "$STUBDIR/qemu-env")" "TMPDIR=$(engine_overlay_dir)" "QEMU's TMPDIR is the harness's overlay directory"
check_eq "$(arg_after -machine)" "q35,accel=kvm" "q35 with KVM, as the Vagrantfile asked"
check_eq "$(arg_after -cpu)" host "the host's CPU"
check_eq "$(arg_after -smp)" "cpus=$CFG_vm_cpus,sockets=1,cores=$CFG_vm_cpus,threads=1" "the provider's smp"
check_eq "$(arg_after -m)" "$CFG_vm_memory" "the profile's memory"
check_eq "$(grep -c '^-accel$' "$STUBDIR/qemu-args")" 0 "and no separate accelerator under KVM"
check_eq "$(arg_after -netdev)" "user,id=net0,hostfwd=tcp::$FLTH_VM_SSH_PORT-:22" "user networking forwarding the boot's SSH port"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-net-pci,netdev=net0" "on a virtio-net-pci device"
check_contains "$(cat "$STUBDIR/qemu-args")" "if=virtio,id=disk0,format=qcow2,file=$RUN_DISK,discard=unmap,detect-zeroes=unmap" \
    "a virtio disk0 that gives freed and zeroed blocks back (#105)"
check_contains "$(cat "$STUBDIR/qemu-args")" "file=$FLTH_MACHINE_DIR/nocloud-seed/seed.iso,media=cdrom,format=raw,readonly=on" "the NoCloud seed, read-only"
check_eq "$([ -s "$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" ] && [ -s "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key" ] && echo made)" made \
    "made fresh for the boot, with its key"
check_contains "$(cat "$STUBDIR/qemu-args")" "socket,id=mon0,path=$(engine_qemu_socket mon),server=on,wait=off" "the readline monitor the lost-guest report reads"
check_contains "$(cat "$STUBDIR/qemu-args")" "socket,id=ser0,path=$(engine_qemu_socket ser),server=on,wait=off,logfile=$(engine_console_log),logappend=off" \
    "the serial console, logged afresh each boot (#61)"
check_eq "$(arg_after -pidfile)" "$ID/qemu.pid" "a pidfile in the identity directory, which liveness matches"
check_eq "$(grep -A1 -x -- -vga "$STUBDIR/qemu-args" | grep -v -- '^-' | paste -sd, -)" "none,std" "-vga none then -vga std (#70)"
check_contains "$(cat "$STUBDIR/qemu-args")" "memory-backend-memfd,id=flth_mem,size=$CFG_vm_memory,share=on" "shared memory virtiofsd can reach"
check_contains "$(cat "$STUBDIR/qemu-args")" "pcie-root-port,id=flth_rp1,bus=pcie.0,chassis=1,slot=1,io-reserve=0,addr=0x11.0,multifunction=on" "root ports for runs' trees"
check_eq "$(grep -c '^pcie-root-port' "$STUBDIR/qemu-args")" 3 "one for each slot"
check_eq "$(arg_after -qmp)" "unix:$FLTH_VM_QMP,server=on,wait=off" "and QMP"
check_eq "$(grep -c '^-kernel$' "$STUBDIR/qemu-args")" 0 "no kernel of its own without a run profile's"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "Port $FLTH_VM_SSH_PORT" "the SSH settings name the forwarded port"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "IdentityFile $FLTH_MACHINE_DIR/nocloud-seed/ssh-key" "and the seed's key"
provision="$(cat "$STUBDIR/ssh-stdin")"
check_contains "$provision" "cloud-init status --wait" "provisioning waits for cloud-init"
check_contains "$provision" "set -- verify" "verifies the disk-backed /tmp on a disposable boot"
check_contains "$provision" "set -- 480" "and arms the guest's own deadline"
check_eq "$(grep -c "^set -- ''" <<<"$provision")" 0 "a step given no arguments gets no empty one (apt-ready.sh reads \${1-300})"
check_contains "$provision" "export FLTH_GUEST=1" "as the harness runs every guest command"
for step in cloud-init disk-tmp apt-ready online-discard late-writeback deadline; do
    check_contains "$(cat "$SANDBOX/up-err")" "provisioning: $step" "provisioning step $step runs"
done
check_eq "$(grep -o 'provisioning: [a-z-]*' "$SANDBOX/up-err" | cut -d' ' -f2 | paste -sd, -)" \
    "cloud-init,disk-tmp,apt-ready,online-discard,late-writeback,deadline" "in the Vagrantfile's order"

# --- never two at once ------------------------------------------------------------

check_eq "$(up)" 0 "booting a running machine succeeds"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 1 "without a second QEMU"
touch "$STUBDIR/ps-fails"
check_eq "$(state)" unknown "an unreadable process table is unknown, never stopped"
check_eq "$(up)" 1 "and nothing is booted on it"
rm -f "$STUBDIR/ps-fails"

# --- the monitor ------------------------------------------------------------------

check_eq "$(engine_vagrant_monitor 'info status' >/dev/null 2>&1; echo $?)" 1 "the monitor socket is found on the command line (none listens here)"

# --- a run's tree -----------------------------------------------------------------

mkdir -p "$SANDBOX/tree"
engine_attach_tree run-one "$SANDBOX/tree" 2>"$SANDBOX/err"
check_eq "$?" 0 "a tree is attached through the stand-in QMP ($(cat "$SANDBOX/err"))"
check_eq "$(engine_tree_attached run-one; echo $?)" 0 "and is on record with its daemon"
check_eq "$(engine_tree_record run-one tree)" "$SANDBOX/tree" "the record names the tree"
check_contains "$(cat "$FLTH_VM_QMP.log")" '"driver":"vhost-user-fs-pci","id":"fs-run-one","chardev":"c-run-one","tag":"run-one","bus":"flth_rp1"' \
    "on the first root port, tagged with the run id"
engine_detach_tree run-one 2>/dev/null
check_eq "$(engine_tree_attached run-one; echo $?)" 1 "detached, it is not on record"
check_contains "$(cat "$FLTH_VM_QMP.log")" '"execute":"device_del","arguments":{"id":"fs-run-one"}' "and its device was removed"
engine_attach_tree run-two "$SANDBOX/tree" 2>/dev/null
vfs_pid="$(engine_tree_record run-two pid)"

# --- down -------------------------------------------------------------------------

engine_down >/dev/null 2>&1
check_eq "$(state)" stopped "down stops it, as the state confirms"
check_contains "$(cat "$FLTH_VM_QMP.log")" '"execute":"system_powerdown"' "after asking the guest to power off over QMP"
check_eq "$(engine_tree_attached run-two; echo $?)" 1 "the gone guest's trees are forgotten"
n=0
while kill -0 "$vfs_pid" 2>/dev/null && [ "$n" -lt 40 ]; do /bin/sleep 0.05; n=$((n + 1)); done
check_eq "$(kill -0 "$vfs_pid" 2>/dev/null && echo alive || echo gone)" gone "and their daemons stopped"
check_eq "$([ -e "$ID/qemu.pid" ] || [ -e "$(engine_qemu_socket mon)" ] && echo left || echo clean)" clean "nothing of the boot is left"

# --- a failed boot ---------------------------------------------------------------

echo 1 > "$STUBDIR/qemu-exit"
check_eq "$(up)" 1 "a QEMU that does not start fails the boot"
check_contains "$(cat "$SANDBOX/up-err")" "[qemu] qemu: failed on purpose" "showing what QEMU said"
check_eq "$([ -e "$RUN_DISK" ] && echo kept || echo gone)" gone "and its overlay is not left behind"
check_eq "$(engine_box_failure; echo $?)" 1 "it is never a box download to wait for"
check_eq "$(state)" stopped "and the machine is still stopped"
rm -f "$STUBDIR/qemu-exit"

echo 255 > "$STUBDIR/ssh-exit"
check_eq "$(FLTH_QEMU_BOOT_TIMEOUT=0 ENGINE_QEMU_BOOT_TIMEOUT=0 up)" 1 "a guest that never answers SSH fails the boot"
check_contains "$(cat "$SANDBOX/up-err")" "did not answer SSH" "and says so"
rm -f "$STUBDIR/ssh-exit"
engine_down --force >/dev/null 2>&1
check_eq "$(state)" stopped "a forced down kills QEMU at once"

# --- the other engine's guest ---------------------------------------------------

# Not a job of this shell's, so its end is not announced.
(/bin/sleep 600 >/dev/null 2>&1 & echo $! > "$STUBDIR/pid")
printf 'qemu-system-x86_64 -drive if=virtio,id=disk0,format=qcow2,file=%s/vagrant/machines/default/qemu/vq_x/linked-box.img\n' "$FLTH_MACHINE_DIR" > "$STUBDIR/ps-line"
check_eq "$(state)" unknown "a guest Vagrant booted for this machine is unknown to the qemu engine"
check_contains "$(engine_state 2>&1 >/dev/null)" "Vagrant engine booted" "which says why"
check_eq "$(up)" 1 "and no guest is booted beside it"
printf 'qemu-system-x86_64 -pidfile %s/qemu.pid\n' "$ID" > "$STUBDIR/ps-line"
check_eq "$(FLTH_ENGINE=vagrant bash -c '. "$1/scripts/lib/common.sh"; flth_load; ENGINE_VAGRANT_LOCK_TRIES=0; engine_state 2>/dev/null' _ "$REPO" | tail -n 1)" unknown \
    "and the Vagrant engine reads a guest the qemu engine booted as unknown"
stand_in_gone
: > "$STUBDIR/ps-line"

# --- --persist ------------------------------------------------------------------

: > "$STUBDIR/qemu-img-log"
check_eq "$(up --persist)" 0 "a --persist boot succeeds"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $BASE $ID/disk.qcow2" "on a kept overlay of the base"
check_contains "$(cat "$STUBDIR/qemu-args")" "file=$ID/disk.qcow2" "which QEMU is given"
check_lacks "$(cat "$STUBDIR/qemu-args")" "detect-zeroes" "with no discard options: it is meant to be kept"
check_contains "$(cat "$STUBDIR/ssh-stdin")" "set -- prepare" "and the disk-backed /tmp is prepared, not verified"
engine_down >/dev/null 2>&1
check_eq "$([ -f "$ID/disk.qcow2" ] && echo kept)" kept "the kept overlay outlives the boot"
: > "$STUBDIR/qemu-img-log"
up >/dev/null
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $ID/disk.qcow2 $RUN_DISK" "a later disposable boot sits on it"
engine_down >/dev/null 2>&1

# --- TCG, and another architecture ----------------------------------------------

FLTH_QEMU_ACCEL=tcg up >/dev/null
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "q35|max" "without KVM: q35 and the emulated CPU"
check_contains "$(arg_after -accel)" "tcg,thread=multi,tb-size=" "on TCG with its translation cache sized (qemu-tcg-accel.sh)"
check_contains "$(cat "$SANDBOX/up-err")" "running the guest in software" "and says it is slow"
engine_down >/dev/null 2>&1
echo aarch64 > "$STUBDIR/arch"
: > "$STUBDIR/qemu-launches"
check_eq "$(up)" 1 "a host the engine has no machine for is refused"
check_contains "$(cat "$SANDBOX/up-err")" "does not boot a aarch64 host yet" "naming its architecture, from uname"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 0 "before QEMU is started"
rm -f "$STUBDIR/arch"

# --- destroy --------------------------------------------------------------------

up >/dev/null
engine_destroy >/dev/null 2>&1
check_eq "$(state)" absent "destroy leaves the machine absent"
check_eq "$([ -e "$ID" ] || [ -e "$FLTH_MACHINE_DIR/published-base" ] || [ -e "$FLTH_MACHINE_DIR/nocloud-seed" ] && echo left || echo clean)" clean \
    "with its overlay, its record of the published disk and its seed gone"
check_eq "$(cat "$BASE")" base "and the published disk itself untouched"

finish engine-qemu
