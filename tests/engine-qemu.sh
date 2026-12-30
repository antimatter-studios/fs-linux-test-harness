#!/usr/bin/env bash
#
# engine-qemu.sh — scripts/lib/engine-qemu.sh (#355) against a stand-in
# `qemu-system-*`, `qemu-img`, `ssh`, `ps`, `pgrep` and `uname`.
#
# What is pinned: the QEMU command line has the binary named after the guest's
# architecture and the accelerator KVM, HVF on macOS, or TCG when asked or for
# another architecture;
# an aarch64 guest on virt with UEFI and variables of its own; the engine's
# records (pid, SSH port, created) under FLTH_STATE_DIR; the published base is never written, a
# disposable boot's overlay is gone once QEMU has it, and --persist keeps one;
# the four states, with `unknown` for an unread process table, and no second
# QEMU beside a running one; the guest provisioning runs in its order; a stop is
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
printf '#!/bin/sh\ncase "$1" in -s) cat "$STUBDIR/os" 2>/dev/null || echo Linux ;; -m) cat "$STUBDIR/arch" 2>/dev/null || echo x86_64 ;; esac\n' > "$BIN/uname"

# qemu-system-*: logs its arguments one a line, notes whether its disk exists,
# then, unless $STUBDIR/qemu-exit says otherwise, "daemonizes": a real process
# that stands for it ($STUBDIR/pid), its pidfile, and the stand-in QMP.
cat > "$BIN/qemu-system-x86_64" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUBDIR/qemu-args"
echo "${0##*/}" > "$STUBDIR/qemu-binary"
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
# ssh: logs and keeps scripts sent on stdin without running them.
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
echo "ssh $*" >> "$STUBDIR/ssh-log"
case " $* " in
    *" -T "*)
        script="$(tee -a "$STUBDIR/ssh-stdin")"
        case "$script" in
            *"cloud-init status --wait"*)
                if [ -f "$STUBDIR/restart-ssh" ]; then
                    rm "$STUBDIR/restart-ssh"
                    exit 255
                fi
                [ ! -f "$STUBDIR/cloud-init-exit" ] || exit "$(cat "$STUBDIR/cloud-init-exit")"
                ;;
        esac
        ;;
esac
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
check_eq "$ID" "$FLTH_STATE_DIR/qemu/$(flth_hash8 "$FLTH_MACHINE_DIR")" "the identity is the machine's directory under FLTH_STATE_DIR, which QEMU's pidfile names"
check_eq "$(engine_console_log)" "$FLTH_MACHINE_DIR/console.log" "the console log is the machine's"
check_eq "$FLTH_VM_CONSOLE_LOG" "$(engine_console_log)" "and prepare exports it for the boot"
check_eq "$(state)" absent "a machine never booted is absent"

# --- the engine switch ------------------------------------------------------------

check_eq "$(bash -c 'unset FLTH_ENGINE; . "$1/scripts/lib/common.sh"; type -t engine_qemu_args || echo none' _ "$REPO")" function \
    "QEMU is the only engine and the default"
out="$(FLTH_ENGINE=bogus bash -c '. "$1/scripts/lib/common.sh"; . "$1/scripts/lib/engine.sh"' _ "$REPO" 2>&1)"
check_contains "$out" "FLTH_ENGINE must be qemu" "an unknown engine is refused by name"

# --- no published disk ------------------------------------------------------------

# THE ENGINE READS ITS PINS FROM THE HARNESS. This one has the same scripts and
# guest scripts and a pin of its own that is unpublished, so a published pin
# checked in to the repository cannot make this boot fetch a real disk.
HARNESS="$SANDBOX/harness"
mkdir -p "$HARNESS/guest-disks"
ln -sfn "$REPO/scripts" "$HARNESS/scripts"
ln -sfn "$REPO/guest" "$HARNESS/guest"
printf '{"manifest_digest": "UNPUBLISHED"}\n' > "$HARNESS/guest-disks/$CFG_vm_guest-amd64.json"

check_eq "$(FLTH_HARNESS="$HARNESS" up)" 1 "with no published disk the qemu engine does not boot"
check_contains "$(cat "$SANDBOX/up-err")" "boots only a published disk" "and says so"
check_eq "$([ -s "$STUBDIR/qemu-launches" ] && echo started || echo none)" none "no QEMU was started"

# --- a disposable boot ------------------------------------------------------------

BASE="$SANDBOX/published/disk.qcow2"
mkdir -p "${BASE%/*}"
printf 'base\n' > "$BASE"
chmod 444 "$BASE"
printf '%s\n' "$BASE" > "$FLTH_MACHINE_DIR/published-base"
# This machine stands for one whose base was prepared already: it is on record as
# created, its base carries the preparation, and it keeps no disk of its own. The
# preparation itself, on a base that never had one, is the last case here.
mkdir -p "$(engine_qemu_dir)"
: > "$(engine_qemu_dir)/created"
: > "$FLTH_MACHINE_DIR/disk-tmp-ready"
RUN_DISK="$(engine_qemu_run_disk)"

check_eq "$(up)" 0 "a disposable boot on the published disk succeeds ($(tail -n 3 "$SANDBOX/up-err" | tr '\n' ' '))"
check_eq "$(state)" running "and the machine is running"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "create -q -f qcow2 -F qcow2 -b $BASE $RUN_DISK $CFG_vm_disk" \
    "the run disk is an overlay of the published base, of the configured size"
check_eq "$(cat "$STUBDIR/disk-at-start" 2>/dev/null)" present "QEMU is given the overlay"
check_eq "$([ -e "$RUN_DISK" ] && echo kept || echo gone)" gone "and it is unlinked once QEMU has it, so it goes with QEMU however it stops"
check_eq "$(cat "$BASE")|$([ -w "$BASE" ] && echo writable || echo read-only)" "base|read-only" "the base is untouched and read-only"
check_eq "$(cat "$STUBDIR/qemu-env")" "TMPDIR=$(engine_overlay_dir)" "QEMU's TMPDIR is the harness's overlay directory"
check_eq "$(arg_after -machine)" "q35,accel=kvm" "q35 with KVM"
check_eq "$(arg_after -cpu)" host "the host's CPU"
check_eq "$(arg_after -smp)" "cpus=$CFG_vm_cpus,sockets=1,cores=$CFG_vm_cpus,threads=1" "the provider's smp"
check_eq "$(arg_after -m)" "$CFG_vm_memory" "the profile's memory"
check_eq "$(grep -c '^-accel$' "$STUBDIR/qemu-args")" 0 "and no separate accelerator under KVM"
# The boot's port: the configured one, or the next free one when another socket holds it.
PORT="$(cat "$ID/ssh-port")"
check_eq "$(arg_after -netdev)" "user,id=net0,hostfwd=tcp::$PORT-:22" "user networking forwarding the boot's SSH port"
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
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "Port $PORT" "the SSH settings name the forwarded port"
# Bash 3.2 (macOS) cannot parse a case statement inside $( ), so these
# classifications are functions.
is_port() { case "$1" in '' | *[!0-9]*) echo no ;; *) echo port ;; esac; }
is_live_pid() { case "$1" in '' | *[!0-9]*) echo no ;; *) kill -0 "$1" 2>/dev/null && echo live ;; esac; }
check_eq "$(is_port "$PORT")" port "which is on record under FLTH_STATE_DIR"
check_eq "$(cat "$ID/qemu.pid")" "$(cat "$STUBDIR/pid")" "with QEMU's pid"
check_eq "$([ -f "$ID/created" ] && echo made)" made "and that the machine was made"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-balloon-pci,free-page-reporting=on" "free pages go back to the host on Linux"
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
    "cloud-init,disk-tmp,apt-ready,online-discard,late-writeback,deadline" "in their order"

# --- never two at once ------------------------------------------------------------

check_eq "$(up)" 0 "booting a running machine succeeds"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 1 "without a second QEMU"
touch "$STUBDIR/ps-fails"
check_eq "$(state)" unknown "an unreadable process table is unknown, never stopped"
check_eq "$(up)" 1 "and nothing is booted on it"
rm -f "$STUBDIR/ps-fails"

# --- the monitor ------------------------------------------------------------------

check_eq "$(engine_monitor 'info status' >/dev/null 2>&1; echo $?)" 1 "the monitor socket is found on the command line (none listens here)"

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
check_eq "$(is_live_pid "$vfs_pid")" live \
    "the record names the run's virtiofsd by a live pid"
check_eq "$(engine_attached_runs)" run-two "and the run is listed as attached"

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

# --- --persist ------------------------------------------------------------------

: > "$STUBDIR/qemu-img-log"
check_eq "$(up --persist)" 0 "a --persist boot succeeds"
KEPT="$FLTH_MACHINE_DIR/qemu/disk.qcow2"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $BASE $KEPT" "on a kept overlay of the base, with the machine in the cache"
check_contains "$(cat "$STUBDIR/qemu-args")" "file=$KEPT" "which QEMU is given"
check_lacks "$(cat "$STUBDIR/qemu-args")" "detect-zeroes" "with no discard options: it is meant to be kept"
check_contains "$(cat "$STUBDIR/ssh-stdin")" "set -- prepare" "and the disk-backed /tmp is prepared, not verified"
engine_down >/dev/null 2>&1
check_eq "$([ -f "$KEPT" ] && echo kept)" kept "the kept overlay outlives the boot"
rm -rf "$ID"
check_eq "$(state)" stopped "a kept disk is a stopped machine even when the state was cleared"
: > "$STUBDIR/qemu-img-log"
up >/dev/null
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $KEPT $RUN_DISK" "a later disposable boot sits on it"
engine_down >/dev/null 2>&1

# --- TCG, and another architecture ----------------------------------------------

FLTH_QEMU_ACCEL=tcg up >/dev/null
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "q35|max" "without KVM: q35 and the emulated CPU"
check_contains "$(arg_after -accel)" "tcg,thread=multi,tb-size=" "on TCG with its translation cache sized (qemu-tcg-accel.sh)"
check_contains "$(cat "$SANDBOX/up-err")" "running the guest in software" "and says it is slow"
engine_down >/dev/null 2>&1

# The readiness probe succeeds, then the first cloud-init status call loses SSH
# when the guest restarts sshd (#426). The same boot must finish provisioning.
: > "$STUBDIR/qemu-launches"
: > "$STUBDIR/ssh-stdin"
touch "$STUBDIR/restart-ssh"
check_eq "$(FLTH_QEMU_ACCEL=tcg up)" 0 \
    "TCG survives sshd restarting during cloud-init ($(tail -n 2 "$SANDBOX/up-err" | tr '\n' ' '))"
check_eq "$(grep -c 'cloud-init status --wait' "$STUBDIR/ssh-stdin")" 2 "cloud-init status is checked again after the disconnect"
check_contains "$(cat "$SANDBOX/up-err")" "provisioning: deadline" "the same guest finishes provisioning"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 1 "only one QEMU launch is needed"
engine_down >/dev/null 2>&1

: > "$STUBDIR/ssh-stdin"
echo 1 > "$STUBDIR/cloud-init-exit"
check_eq "$(FLTH_QEMU_ACCEL=tcg up)" 1 "a cloud-init command failure still fails the boot"
check_eq "$(grep -c 'cloud-init status --wait' "$STUBDIR/ssh-stdin")" 1 "a cloud-init command failure is not retried"
check_lacks "$(cat "$SANDBOX/up-err")" "provisioning: disk-tmp" "a failed cloud-init does not start later provisioning"
rm "$STUBDIR/cloud-init-exit"
engine_down >/dev/null 2>&1

# --- an aarch64 host --------------------------------------------------------------

echo aarch64 > "$STUBDIR/arch"
export FLTH_GUEST_ARCH=aarch64
FW="$SANDBOX/firmware"
mkdir -p "$FW"
printf 'code\n' > "$FW/CODE.fd"
printf 'vars\n' > "$FW/VARS.fd"
chmod 444 "$FW/CODE.fd" "$FW/VARS.fd"
: > "$STUBDIR/qemu-launches"
check_eq "$(FLTH_FIRMWARE_CODE="$FW/missing.fd" up)" 1 "an aarch64 guest with no UEFI firmware is refused"
check_contains "$(cat "$SANDBOX/up-err")" "UEFI firmware $FW/missing.fd is not readable" "naming the file"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 0 "before QEMU is started"
export FLTH_FIRMWARE_CODE="$FW/CODE.fd" FLTH_FIRMWARE_VARS="$FW/VARS.fd"
RUN_VARS="$(engine_qemu_run_vars)"
check_eq "$(up)" 0 "an aarch64 guest boots under KVM ($(tail -n 2 "$SANDBOX/up-err" | tr '\n' ' '))"
check_eq "$(head -n 1 "$STUBDIR/qemu-args")" -machine "(the stand-in logs its arguments)"
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "virt,highmem=on,accel=kvm|host" "on virt, highmem, with the host's CPU"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-net-device,netdev=net0" "virtio-net-device, as the provider gave it"
check_contains "$(cat "$STUBDIR/qemu-args")" "if=pflash,format=raw,unit=0,file=$FW/CODE.fd,readonly=on" "the UEFI code, read-only"
check_contains "$(cat "$STUBDIR/qemu-args")" "if=pflash,format=raw,unit=1,file=$RUN_VARS" "and a copy of its variables for the boot"
check_eq "$([ -e "$RUN_VARS" ] && echo kept || echo gone)" gone "which goes with QEMU, like the overlay"
check_eq "$(cat "$FW/VARS.fd")" vars "and the template is untouched"
check_contains "$(cat "$STUBDIR/qemu-args")" "file=$FLTH_MACHINE_DIR/nocloud-seed/seed.iso,if=none,id=flth-seed,format=raw,readonly=on" \
    "the seed is a virtio disk: virt has no CD-ROM bus"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-blk-pci,drive=flth-seed" "on virtio-blk-pci"
check_lacks "$(cat "$STUBDIR/qemu-args")" "media=cdrom" "and no CD-ROM"
check_eq "$(grep -A1 -x -- -vga "$STUBDIR/qemu-args" | grep -v -- '^-' | paste -sd, -)" none "no -vga std: that is the amd64 box's"
check_contains "$(cat "$STUBDIR/qemu-args")" "pcie-root-port,id=flth_rp1,bus=pcie.0" "the root ports for runs' trees"
engine_down >/dev/null 2>&1
check_eq "$(up --persist)" 0 "an aarch64 --persist boot succeeds"
check_contains "$(cat "$STUBDIR/qemu-args")" "if=pflash,format=raw,unit=1,file=$FLTH_MACHINE_DIR/qemu/efivars.fd" "on variables kept beside its disk"
check_eq "$(cat "$FLTH_MACHINE_DIR/qemu/efivars.fd")" vars "copied from the template"
engine_down >/dev/null 2>&1
echo changed > "$FLTH_MACHINE_DIR/qemu/efivars.fd"
up >/dev/null
check_eq "$(grep -c "unit=1,file=$RUN_VARS" "$STUBDIR/qemu-args")" 1 "a later disposable boot gets a copy of its own"
engine_down >/dev/null 2>&1
FLTH_QEMU_ACCEL=tcg up >/dev/null
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "virt,highmem=on|max,pauth-impdef=on" "under TCG: the emulated CPU with QEMU's cheap pointer authentication"
engine_down >/dev/null 2>&1

# --- another architecture, under TCG --------------------------------------------

check_eq "$(FLTH_GUEST_ARCH=x86_64 up)" 1 "an x86_64 guest on an aarch64 host under KVM is refused"
check_contains "$(cat "$SANDBOX/up-err")" "needs FLTH_ACCELERATOR=tcg" "saying it needs TCG"
: > "$STUBDIR/qemu-launches"
check_eq "$(FLTH_QEMU_ACCEL='' FLTH_GUEST_ARCH=x86_64 up)" 0 "with no accelerator asked for, another architecture boots under TCG"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 1 "(one launch)"
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "q35|max" "the x86_64 guest's machine"
check_contains "$(cat "$STUBDIR/qemu-binary")" "qemu-system-x86_64" "from qemu-system-<guest arch>"
engine_down >/dev/null 2>&1

# --- macOS ------------------------------------------------------------------------

echo Darwin > "$STUBDIR/os"
check_eq "$(FLTH_ACCELERATOR=tcg FLTH_QEMU_ACCEL='' FLTH_FIRMWARE_CODE='' FLTH_FIRMWARE_VARS='' FLTH_QEMU_DIR="$SANDBOX/nofw" up)" 1 \
    "on macOS under TCG the Debian guest's firmware is looked for in Homebrew's QEMU, or FLTH_QEMU_DIR"
check_contains "$(cat "$SANDBOX/up-err")" "$SANDBOX/nofw/edk2-aarch64-code.fd is not readable" "under the names it ships"

# The Mac's own published guest disk is the Pi box's disk, booted from the
# kernel, initrd and command line published beside it under HVF, with no UEFI.
RPI_HARNESS="$SANDBOX/rpi-harness"
mkdir -p "$RPI_HARNESS/guest-disks" "$STUBDIR/rpi"
cp -R "$REPO/scripts" "$RPI_HARNESS/scripts"
ln -s "$REPO/guest" "$RPI_HARNESS/guest"
ln -s "$REPO/guest-disks/rpi-insecure-key" "$RPI_HARNESS/guest-disks/rpi-insecure-key"
cat > "$RPI_HARNESS/scripts/published-disk.py" <<'STUB_PD'
import os, sys
if sys.argv[4:6] != ["rpi", "aarch64"]:
    sys.exit(1)
print(os.path.join(os.environ["STUBDIR"], "rpi", "disk.qcow2"))
STUB_PD
: > "$RPI_HARNESS/guest-disks/rpi-arm64.json"
printf 'kernel\n' > "$STUBDIR/rpi/vmlinuz"
printf 'initrd\n' > "$STUBDIR/rpi/initrd.img"
printf 'root=/dev/vda2 console=ttyAMA0\n' > "$STUBDIR/rpi/cmdline"
printf 'base\n' > "$STUBDIR/rpi/disk.qcow2"
rm -f "$FLTH_MACHINE_DIR/published-base"
: > "$STUBDIR/qemu-args"
: > "$STUBDIR/ssh-stdin"
check_eq "$(FLTH_HARNESS="$RPI_HARNESS" FLTH_QEMU_ACCEL='' up)" 0 "a Mac boots the Pi's published guest disk under HVF"
check_eq "$(cat "$FLTH_MACHINE_DIR/published-base")" "$STUBDIR/rpi/disk.qcow2" "selecting the pinned Pi disk"
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "virt,highmem=on,accel=hvf|host" "with HVF's virt machine and host CPU"
check_contains "$(cat "$STUBDIR/qemu-binary")" "qemu-system-aarch64" "from qemu-system-aarch64"
check_contains "$(cat "$STUBDIR/qemu-args")" "memory-backend-file,id=flth_mem,size=$CFG_vm_memory,mem-path=$FLTH_VM_MEM_DIR,share=on" \
    "with the shared memory a file, as macOS has no memfd"
check_lacks "$(cat "$STUBDIR/qemu-args")" "memory-backend-memfd" "and no memfd"
check_lacks "$(cat "$STUBDIR/qemu-args")" "virtio-balloon" "and no free page reporting"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-net-device,netdev=net0" "and a virtio-net-device network"
check_lacks "$(cat "$STUBDIR/qemu-args")" "if=pflash" "with no UEFI firmware: the Pi box boots directly"
check_lacks "$(cat "$STUBDIR/qemu-args")" "virtio-balloon" "and no free page reporting"
check_eq "$(arg_after -kernel)" "$STUBDIR/rpi/vmlinuz" "from the published kernel"
check_eq "$(arg_after -initrd)" "$STUBDIR/rpi/initrd.img" "its initrd"
check_contains "$(arg_after -append)" "root=/dev/vda2 console=ttyAMA0" "and its boot command line"
check_lacks "$(cat "$STUBDIR/qemu-args")" "flth-seed" "with no cloud-init seed disk to push the root disk off /dev/vda"
check_lacks "$(cat "$STUBDIR/ssh-stdin")" "cloud-init status --wait" "with no cloud-init wait, as the Pi box has none"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "User vagrant" "SSH as the Pi box's login user"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "IdentityFile $RPI_HARNESS/guest-disks/rpi-insecure-key" "with the key the box trusts"
check_contains "$(cat "$STUBDIR/ssh-stdin")" "set -- verify" "verifying the Pi's disk scratch"
engine_down >/dev/null 2>&1

# THE PI BOX ON LINUX ARM64 UNDER TCG (#355, option 2): selectable with
# FLTH_GUEST_BOX=rpi, booted from its published kernel/initrd/cmdline and key,
# with no UEFI firmware required.
rm -f "$STUBDIR/os"
printf 'aarch64\n' > "$STUBDIR/arch"
rm -f "$FLTH_MACHINE_DIR/published-base"
: > "$STUBDIR/qemu-args"
: > "$STUBDIR/ssh-stdin"
check_eq "$(FLTH_HARNESS="$RPI_HARNESS" FLTH_ACCELERATOR=tcg FLTH_QEMU_ACCEL=tcg FLTH_GUEST_BOX=rpi up)" 0 \
    "a Linux arm64 host under TCG boots the Pi's published guest disk when FLTH_GUEST_BOX=rpi"
check_eq "$(cat "$FLTH_MACHINE_DIR/published-base")" "$STUBDIR/rpi/disk.qcow2" "selecting the pinned Pi disk on Linux"
check_eq "$(arg_after -machine)|$(arg_after -cpu)" "virt,highmem=on|max,pauth-impdef=on" "with the TCG virt machine and emulated CPU"
check_contains "$(cat "$STUBDIR/qemu-args")" "virtio-net-device,netdev=net0" "and a virtio-net-device network"
check_lacks "$(cat "$STUBDIR/qemu-args")" "if=pflash" "with no UEFI firmware: the Pi box boots directly"
check_eq "$(arg_after -kernel)" "$STUBDIR/rpi/vmlinuz" "from the published kernel"
check_eq "$(arg_after -initrd)" "$STUBDIR/rpi/initrd.img" "its initrd"
check_contains "$(arg_after -append)" "root=/dev/vda2 console=ttyAMA0" "and its boot command line"
check_lacks "$(cat "$STUBDIR/qemu-args")" "flth-seed" "with no cloud-init seed disk to push the root disk off /dev/vda"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "User vagrant" "SSH as the Pi box's login user"
check_contains "$(cat "$FLTH_MACHINE_DIR/ssh-config")" "IdentityFile $RPI_HARNESS/guest-disks/rpi-insecure-key" "with the key the box trusts"
engine_down >/dev/null 2>&1
check_eq "$(FLTH_ACCELERATOR=tcg FLTH_QEMU_ACCEL=tcg FLTH_GUEST_BOX=bogus up)" 1 "an unknown FLTH_GUEST_BOX is refused"
check_contains "$(cat "$SANDBOX/up-err")" "FLTH_GUEST_BOX must be debian or rpi" "by name"
rm -f "$STUBDIR/os" "$STUBDIR/arch"
unset FLTH_FIRMWARE_CODE FLTH_FIRMWARE_VARS
export FLTH_GUEST_ARCH=x86_64

# --- what a boot leaves on the host ---------------------------------------------

check_eq "$(FLTH_QEMU_ACCEL=bogus up)" 1 "an unknown accelerator is refused"
check_contains "$(cat "$SANDBOX/up-err")" "FLTH_QEMU_ACCEL must be kvm, hvf or tcg" "by name"
printf 'stale\n' > "$RUN_DISK"
printf 'stale\n' > "$RUN_VARS"
engine_stop_host_daemons
check_eq "$([ -e "$RUN_DISK" ] || [ -e "$RUN_VARS" ] && echo left || echo clean)" clean \
    "stop_host_daemons clears an overlay and variables no QEMU has"
up >/dev/null
printf 'stale\n' > "$RUN_DISK"
engine_stop_host_daemons
check_eq "$([ -e "$RUN_DISK" ] && echo kept)" kept "and leaves them alone while QEMU runs"
rm -f "$RUN_DISK"
engine_down >/dev/null 2>&1

# --- destroy --------------------------------------------------------------------

up >/dev/null
engine_destroy >/dev/null 2>&1
check_eq "$(state)" absent "destroy leaves the machine absent"
check_eq "$([ -e "$ID" ] || [ -e "$FLTH_MACHINE_DIR/qemu" ] || [ -e "$FLTH_MACHINE_DIR/published-base" ] || [ -e "$FLTH_MACHINE_DIR/nocloud-seed" ] && echo left || echo clean)" clean \
    "with its state, its kept disk and variables, its record of the published disk and its seed gone"
check_eq "$(cat "$BASE")" base "and the published disk itself untouched"

# --- a base disk that was never prepared ------------------------------------------

# A GUEST'S BASE DISK IS THE BOX'S, UNCHANGED (#355): with no disk-tmp-ready the
# engine boots it --persist first, which prepares the disk-backed /tmp on the kept
# disk every later disposable boot chains from, and only then boots the machine.
printf '%s\n' "$BASE" > "$FLTH_MACHINE_DIR/published-base"
rm -f "$FLTH_MACHINE_DIR/disk-tmp-ready"
: > "$STUBDIR/qemu-launches"
check_eq "$(up)" 0 "a base disk that was never prepared boots after a preparation boot"
check_contains "$(cat "$SANDBOX/up-err")" "preparing disk-backed /tmp on the guest base disk" "and says so"
check_eq "$([ -f "$FLTH_MACHINE_DIR/disk-tmp-ready" ] && echo prepared)" prepared "the kept disk is marked prepared"
check_eq "$([ -f "$(engine_qemu_kept_disk)" ] && echo kept)" kept "and the disk this boot chains from"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 2 "the preparation boot, then the boot itself"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $BASE $(engine_qemu_kept_disk)" "the kept disk is made over the published base"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $(engine_qemu_kept_disk) $(engine_qemu_run_disk)" "and the run disk over the kept one"

# --- a run profile prepared in the guest ------------------------------------------

# A PROFILE WITH NO HOST HALF IS PREPARED IN THE GUEST (lib/profile.sh): its
# preparation boot starts from the guest's pinned base disk, and the disk it keeps
# is the profile. The published-disk lookup is a stub here; tests/zfs-disk.sh
# proves the real download and its checks.
PROFILE_HARNESS="$SANDBOX/profile-harness"
mkdir -p "$PROFILE_HARNESS/guest-disks"
cp -R "$REPO/scripts" "$PROFILE_HARNESS/scripts"
cat > "$PROFILE_HARNESS/scripts/published-disk.py" <<'STUB_PD'
import os
print(os.path.join(os.environ["STUBDIR"], "base.qcow2"))
STUB_PD
printf 'base\n' > "$STUBDIR/base.qcow2"
: > "$PROFILE_HARNESS/guest-disks/debian-12-amd64.json"
rm -f "$FLTH_MACHINE_DIR/published-base"
: > "$STUBDIR/qemu-launches"
check_eq "$(FLTH_PROFILE_ID=smoke FLTH_HARNESS="$PROFILE_HARNESS" up --persist)" 0 \
    "a profile prepared in the guest boots from its base disk"
check_contains "$(cat "$SANDBOX/up-err")" "using the verified published debian-12 disk" "and says which base it starts from"
check_eq "$(cat "$FLTH_MACHINE_DIR/published-base")" "$STUBDIR/base.qcow2" "the base disk is what the machine boots"
check_eq "$(FLTH_PROFILE_ID=smoke engine_layer_disk)" "$(engine_qemu_kept_disk)" \
    "a layer's disk is the one the building boot kept"
rm -f "$(engine_qemu_kept_disk)"
check_eq "$(FLTH_PROFILE_ID=smoke engine_layer_disk)" "" "an engine that kept none names none"
mkdir -p "$FLTH_MACHINE_DIR/nocloud-seed"
printf 'ssh-ed25519 AAAA seeded comment\n' > "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key.pub"
check_eq "$(engine_seed_key)" "ssh-ed25519 AAAA" "the key the engine seeds is named without its comment"
rm -f "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key.pub"
check_eq "$(engine_seed_key)" "" "a machine with no seed names no key"

rm -f "$FLTH_MACHINE_DIR/published-base"
: > "$STUBDIR/qemu-launches"
check_eq "$(FLTH_PROFILE_ID=smoke FLTH_HARNESS="$PROFILE_HARNESS" up)" 1 \
    "a profile prepared in the guest does not boot before that preparation"
check_contains "$(cat "$SANDBOX/up-err")" "boots only a published disk" "and says it has no disk yet"
check_eq "$([ -s "$STUBDIR/qemu-launches" ] && echo started || echo none)" none "no QEMU was started"

# --- a prepared guest layer -------------------------------------------------------

# THE LAYER IS THE BASE (lib/engine-qemu.sh): a machine is made over one layer
# for good, so a machine made over another one, or over none, is made again.
(
    engine_state() { cat "$STUBDIR/layer-state"; }
    engine_destroy() { echo destroy >> "$STUBDIR/layer-log"; rm -f "$(engine_qemu_layer_record)"; }
    want=''
    engine_qemu_find_layer() { ENGINE_QEMU_LAYER_ID="$want"; }
    record="$(engine_qemu_layer_record)"
    apply() { echo "$1" > "$STUBDIR/layer-state"; want="$2"; : > "$STUBDIR/layer-log"; engine_qemu_apply_layer 2>/dev/null; }
    seen() { printf '%s|%s' "$(cat "$record" 2>/dev/null)" "$(cat "$STUBDIR/layer-log")"; }
    rm -f "$record"
    apply stopped ''; check_eq "$(seen)" '|' "with no layer nothing happens to a machine"
    apply absent k1; check_eq "$(seen)" 'k1|' "a new machine records its layer's key"
    apply stopped k1; check_eq "$(seen)" 'k1|' "the same key keeps the machine"
    apply stopped k2; check_eq "$(seen)" 'k2|destroy' "another key destroys it and records the new one"
    apply stopped ''; check_eq "$(seen)" '|destroy' "a layer gone destroys the machine made over it"
    apply unknown k4; check_eq "$?|$(seen)" '1||' "an unread state destroys nothing and does not boot"
    rm -f "$record"
    # A check inside this subshell counts only if the subshell says so.
    [ "$fails" = 0 ] || exit 1
) || bad "a layer case failed"

# A boot over a layer is an overlay of it, and needs no preparation boot: the
# layer's own build ran the setup and the disk scratch.
engine_qemu_apply_layer() { :; }
printf 'layer\n' > "$STUBDIR/layer.qcow2"
rm -rf "$FLTH_MACHINE_DIR/qemu" "$FLTH_MACHINE_DIR/published-base" "$FLTH_MACHINE_DIR/disk-tmp-ready"
rm -f "$STUBDIR/pid"
: > "$STUBDIR/qemu-launches"
: > "$STUBDIR/qemu-img-log"
check_eq "$(FLTH_VM_LAYER="$STUBDIR/layer.qcow2" up)" 0 "a boot over a layer comes up"
check_contains "$(cat "$STUBDIR/qemu-img-log")" "-b $STUBDIR/layer.qcow2 $(engine_qemu_run_disk)" \
    "the run disk is an overlay of the layer"
check_eq "$(wc -l < "$STUBDIR/qemu-launches" | tr -d ' ')" 1 "one boot, with no preparation boot"
check_eq "$([ -f "$FLTH_MACHINE_DIR/disk-tmp-ready" ] && echo prepared || echo none)" none \
    "and no disk scratch prepared again"

# Exercise the real Debian 11 pin with an offline stand-in for the disk fetch.
out="$(
    STUBDIR="$SANDBOX/debian-11-stubdir"
    CFG_vm_guest=debian-11 FLTH_HARNESS="$REPO"
    FLTH_MACHINE_DIR="$SANDBOX/debian-11-machine"
    mkdir -p "$STUBDIR" "$FLTH_MACHINE_DIR"
    printf 'Linux\n' > "$STUBDIR/os"
    printf 'x86_64\n' > "$STUBDIR/arch"
    python3() {
        [ "$2" = "$REPO/scripts/published-disk.py" ] && [ "$3" = guest ] &&
            [ "$4" = "$REPO/guest-disks/debian-11-amd64.json" ] || return 1
        command python3 -I - "$4" "$6" "$7" <<'PYTHON'
import json
from pathlib import Path
import re
import sys

path, guest, arch = sys.argv[1:]
pin = json.loads(Path(path).read_text())
assert pin["guest"] == guest == "debian-11"
assert pin["architecture"] == arch == "x86_64"
assert re.fullmatch(r"sha256:[0-9a-f]{64}", pin["manifest_digest"])
assert pin["box_url"].startswith("https://")
assert re.fullmatch(r"[0-9a-f]{64}", pin["box_sha256"])
print("/offline/debian-11/disk.qcow2")
PYTHON
    }
    engine_qemu_guest_base && [ -f "$FLTH_MACHINE_DIR/published-base" ] && cat "$FLTH_MACHINE_DIR/published-base"
)"
check_eq "$out" /offline/debian-11/disk.qcow2 "the QEMU engine selects a published Debian 11 amd64 pin"

finish engine-qemu
