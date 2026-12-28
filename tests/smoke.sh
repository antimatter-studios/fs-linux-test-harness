#!/usr/bin/env bash
#
# smoke.sh — the harness end to end, through a REAL VM.
#
# Boots the shared guest for tests/smoke-consumer on this host (KVM on Linux, HVF
# on macOS), as every consumer's is booted (#220), and checks every promise the
# harness makes against the machine itself:
#
#   up / setup    the shared guest boots, the consumer's setup installs its
#                 tooling inside it, the guest deadline is armed
#   attach        each run's tree is a virtiofs device attached to the running
#                 guest, and a session's is detached when it ends, its daemon
#                 after its device (#222)
#   disposable    a run that leaves a file, a loop device and a mount
#                 behind changes not one byte of the machine's disk, and
#                 the next boot sees none of it
#   cache         the declared cache is a directory of the guest's at /cache,
#                 and it goes with the boot like everything else (#186)
#   overlay       what the guest deletes goes back to the host: the overlay,
#                 as QEMU's monitor measures it, does not keep it (#105)
#   apt-ready     a held dpkg lock is found and named, as dpkg sees it
#   run / share   exit status and output come back; files cross both ways
#                 and nothing in the guest writes to what the host staged
#   direct I/O    a file on either share opens with O_DIRECT, as an image
#                 tool opens it (#26)
#   file size     the root disk's 2 TiB file limit is what its features say,
#                 and a disk-backed filesystem takes a larger sparse file (#219)
#   hard link     a file hard-linked on either share opens under its new
#                 name at once after its first name is removed (#162)
#   xattr name    an extended attribute whose name is not UTF-8 sets and reads
#                 back on /repo on Linux, and is refused with EINVAL at once on
#                 macOS: never a hang (#274)
#   exec          the per-call path: never boots, and costs milliseconds
#                 rather than a handshake (a test process makes hundreds)
#   guest-test    the consumer's suite runs INSIDE the guest, from the
#                 repository the harness mounts there
#   lost guest    a guest paused or powered off under a running call ends that
#                 call with what stopped it, not a bare 255 (#105)
#   boot signal   a session signalled during a boot leaves no guest, and the
#                 next call has its shares (#134)
#   reload        the guest really reboots in place (#122)
#   hold / reap   the reaper leaves the shared guest up, held or not
#   signal        the guest stays up after a session is signalled and keeps
#                 /share and /repo, and the command's descendants still end
#                 (#130). A signal also stops the guest command that session
#                 started, what it moved to another process group, and nothing
#                 of another session's (#139)
#   poweroff      a guest that powers itself off leaves no forwarder when its
#                 session ends (#135)
#   short deadline a guest whose deadline is already in logind's last five minutes
#                 takes setup and new logins, then powers off on time (#150); a
#                 call re-arms it inside a window of a sixth of it (#152)
#   watchdog      a process stuck in uninterruptible sleep ends the guest within
#                 the watchdog's limit, and the call it held says why; a guest
#                 that stops answering ends within the silent limit, and each of
#                 two sessions on it says why (#190); a call on /repo whose
#                 virtiofsd stops answering fails, naming the tree and the
#                 daemon (#289)
#   kernel        a consumer whose setup installs a kernel is refused, naming
#                 both kernels: the shared guest does not restart for it (#157).
#                 This and the run profiles boot Debian 12, so only its run has them
#   test          a passing suite passes and the guest stays up; a CORRUPTED
#                 one FAILS with a non-zero exit
#   down/destroy  confirmed; no forwarder watcher is started for the guest,
#                 so none is left after a destroy (#164)
#   shared guest  two consumers join one guest at once (tests/smoke-shared)
#
# The VM is destroyed on every exit path. The machine is in a cache directory of
# its own, so the shared guest the consumers on this host use is not touched.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CONSUMER="$REPO/tests/smoke-consumer"
VM="$REPO/scripts/vm.sh"
# Which pinned guest boots: FLTH_SMOKE_GUEST, debian-12 by default, as every
# consumer's is. Each guest has its own copy of the consumer's config, the
# same but for `[vm] guest`, so CI boots every guest a consumer can pin (#70).
SMOKE_GUEST="${FLTH_SMOKE_GUEST:-debian-12}"
case "$SMOKE_GUEST" in
    debian-12)
        export FLTH_CONFIG="$CONSUMER/fs-linux-test-harness.toml"
        DEADLINE_CONFIG="$REPO/tests/smoke-deadline-consumer/fs-linux-test-harness.toml"
        ;;
    debian-13)
        export FLTH_CONFIG="$CONSUMER/fs-linux-test-harness.debian-13.toml"
        DEADLINE_CONFIG="$REPO/tests/smoke-deadline-consumer/fs-linux-test-harness.debian-13.toml"
        ;;
    *) echo "smoke: FLTH_SMOKE_GUEST must be debian-12 or debian-13, got '$SMOKE_GUEST'" >&2; exit 2 ;;
esac
# Which steps run: all of them, or one half (`core`: the shared guest's own steps and
# the watchdog's stuck-process step; `guests`: the steps that boot a guest of their
# own and need nothing the first half leaves). CI runs the halves as two jobs, so
# neither is near its time limit; a run by hand runs both. Every step is in one.
SMOKE_PART="${FLTH_SMOKE_PART:-all}"
case "$SMOKE_PART" in
    all | core | guests) ;;
    *) echo "smoke: FLTH_SMOKE_PART must be all, core or guests, got '$SMOKE_PART'" >&2; exit 2 ;;
esac
part() { [ "$SMOKE_PART" = all ] || [ "$SMOKE_PART" = "$1" ]; }
unset FLTH_SHARED_DEADLINE
# A machine of the smoke run's own, beside the one this host's consumers share.
# chores.yml's net for a smoke run that never ends names the same directory.
export FLTH_CACHE_DIR="${FLTH_SMOKE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/fs-linux-test-harness-smoke}"
# The shared machine's size, as a CI runner can give it.
# The low profile, with the default 32 slots: a standing run and two sessions,
# and later two standing runs and two suites, all fit (#264).
export FLTH_RESOURCE_PROFILE=low FLTH_BUILD_JOBS=1
unset FLTH_SHARED_SLOTS FLTH_SHARED_MEMORY
export FLTH_SHARED_CPUS=2 FLTH_SHARED_DISK=16G
# Looks often enough to be seen here, with the limits as a consumer gets them.
export FLTH_WATCHDOG_INTERVAL=5
# The box the engine will boot: FLTH_GUEST_BOX when named, otherwise the host's
# default. The smoke checks follow it: only the Debian box is the cloud box with
# cloud-init's hostname and /boot/config-$(uname -r); the Pi box keeps its image's
# hostname and has no kernel config file.
# shellcheck source=scripts/lib/common.sh
. "$REPO/scripts/lib/common.sh"
SMOKE_BOX="$(flth_guest_box)" || { echo "smoke: the guest box could not be resolved" >&2; exit 2; }

fails=0
passes=0
started=$(date +%s)
ok() { printf '  ok    %s\n' "$1"; passes=$((passes + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fails=$((fails + 1)); }
check_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected '$2', got '$1')"; fi; }
check_true() { if eval "$1"; then ok "$2"; else bad "$3"; fi; }
check_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (lacked '$2' in: $1)" ;; esac; }
step() { printf '\n== [%4ss] %s\n' "$(( $(date +%s) - started ))" "$1"; }
verdict() { printf '\n== [%4ss] smoke: %s passed, %s failed\n' "$(( $(date +%s) - started ))" "$passes" "$fails"; }
# A boot that failed leaves nothing for any later step to ask, and booting
# again pays the whole retry budget a second time: two failed boots outlast
# the CI job's timeout, which then cancels it with no verdict (#45). Stop
# here, with the verdict; the EXIT trap still destroys the VM.
boot_or_stop() {
    if [ "$1" -ne 0 ]; then
        echo "  smoke: the VM did not boot, so no later step can run; stopping" >&2
        verdict
        exit 1
    fi
}
state() { "$VM" status >/dev/null 2>&1 && echo running || echo not-running; }
# bounded <seconds> <command...>: the command, ended by SIGALRM (status 142) once
# its limit passes. A call that a dead share holds would otherwise wait for ever.
bounded() { local limit="$1"; shift; perl -e 'alarm shift; exec @ARGV or exit 127' "$limit" "$@"; }

# What the signal steps ask of the guest, and a step of each half does (the stuck
# watchdog step in `guests` too), so they are set before either.
guest_runs() { bounded 120 "$VM" run "pgrep -c -x -f '$1'" 2>/dev/null | tr -d ' \n'; }
wait_guest_runs() {
    # wait_guest_runs <full command line> <count>: bounded, in seconds
    local attempt=0
    while [ "$attempt" -lt 60 ] && [ "$(guest_runs "$1")" != "$2" ]; do
        sleep 1
        attempt=$((attempt + 1))
    done
    [ "$attempt" -lt 60 ]
}

qemu_process() {
    local identity
    identity="$("$VM" config | sed -n 's/^identity=//p')"
    [ -n "$identity" ] || return 1
    ps -eo pid=,args= | awk -v want="$identity/" '$2 ~ /qemu-system-/ && index($0, want) > 0'
}
# A memory file the provider named; the harness's own backend is a directory, in
# which QEMU unlinks the file it makes, so there is nothing to reclaim (#222).
qemu_memory() {
    local path
    path="$(qemu_process | sed -n 's/.*mem-path=\([^, ]*\).*/\1/p')"
    [ -f "$path" ] && printf '%s\n' "$path"
    return 0
}
memory_stamp() { ruby -e 's = File.stat(ARGV[0]); puts "#{s.dev}:#{s.ino}"' "$1"; }
check_artifacts_gone() {
    local memory="$1" action="$2" artifact identity remaining=""
    check_true '[ -z "$memory" ] || [ ! -e "$memory" ]' "$action removes unused QEMU memory" "$action left $memory behind"
    [ -n "$memory" ] || return 0
    identity="${memory##*/qemu-vq_}"
    identity="${identity%-mem}"
    for artifact in "${memory%/*}/vqemu-$identity-"virtiofs*.sock.pid; do
        [ ! -e "$artifact" ] || remaining="$remaining $artifact"
    done
    check_eq "$remaining" '' "$action removes unused virtiofs socket pidfiles"
}

# A process naming the shared directory and the forwarder: on a Mac the watcher and,
# from plugin 0.7.7, the process supervising it. The stock provider on Linux starts
# neither. A stop takes a few seconds, so this waits for the count to reach 0. A
# shared guest of this host's consumers watches the same directory, so on a Mac it
# has to be down for this to answer for the smoke guest alone.
forwarders_left() {
    ps -axww -o command= |
        awk -v want="$CONSUMER" 'index($0, want) > 0 && /[n]otify-forwarder/ { n++ } END { print n + 0 }'
}
check_no_forwarders() {
    local left attempt=0
    left="$(forwarders_left)"
    while [ "$left" != 0 ] && [ "$attempt" -lt 10 ]; do
        sleep 1
        attempt=$((attempt + 1))
        left="$(forwarders_left)"
    done
    check_eq "$left" 0 "$1 leaves no forwarder naming the consumer running"
}

repo_guest="$(sed -n 's/^FLTH_REPO_GUEST="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"

# QEMU'S MONITOR, ASKED DIRECTLY (#105). The overlay is unlinked as soon as it is
# open, so nothing on the host can stat it and the host's free space moves with
# whatever else runs there. The monitor reports the open file's size, on a socket
# the provider names on QEMU's command line.
monitor() {
    local identity socket
    identity="$("$VM" config | sed -n 's/^identity=//p')"
    socket="$(ps -eo args= | awk -v want="$identity/" '$1 ~ /qemu-system-/ && index($0, want) > 0' |
        sed -n 's/.*id=mon0,path=\([^, ]*\).*/\1/p' | sed -n 1p)"
    [ -n "$socket" ] && perl "$REPO/tests/qemu-monitor.pl" "$socket" "$@"
}
# The overlay's size in MiB: the first image `info block -v` lists under the
# machine's disk is the top of its chain.
overlay_mib() {
    monitor 'info block -v' | tr -d '\r' | awk '/^disk0 / { disk = 1 } disk && /^disk size: / { unit = $4 == "GiB" ? 1024 : $4 == "MiB" ? 1 : $4 == "KiB" ? 1 / 1024 : 0; if (unit) printf "%d\n", $3 * unit; exit }'
}

CONTENDER="$(mktemp -d)"
profile_active=0
profile_pids=""
profile_vm() {
    local consumer="$1"; shift
    FLTH_CONFIG="$CONTENDER/profile-$consumer/fs-linux-test-harness.toml" \
        FLTH_VM_PROFILE_DIR="$CONTENDER/run-profiles" "$VM" "$@"
}
cleanup() {
    step "cleanup: destroy the smoke VM"
    "$VM" destroy >/dev/null 2>&1 || "$VM" destroy
    for profile_pid in $profile_pids; do
        kill -TERM "$profile_pid" 2>/dev/null || true
        wait "$profile_pid" 2>/dev/null || true
    done
    if [ "$profile_active" != 0 ]; then
        for profile_consumer in one two; do profile_vm "$profile_consumer" destroy >/dev/null 2>&1 || true; done
    fi
    rm -rf "$CONTENDER"
}
# The second consumer, whose setup installs a kernel (#157).
kernel_vm() { FLTH_CONFIG="$REPO/tests/smoke-kernel-consumer/fs-linux-test-harness.toml" "$VM" "$@"; }
# The third, on a guest whose deadline is five minutes (#150): the host's to set.
deadline_vm() { FLTH_SHARED_DEADLINE=5 FLTH_CONFIG="$DEADLINE_CONFIG" "$VM" "$@"; }
trap cleanup EXIT

step "host tools"
"$REPO/scripts/host-tools.sh" || { echo "smoke: this host cannot run the VM" >&2; exit 1; }

step "clean start"
"$VM" destroy >/dev/null 2>&1 || true
check_eq "$(state)" not-running "no smoke VM is running"

if part core; then
step "up: boot, setup, deadline"
# Boot: the first, from a clean machine: the boot, the setup and the deadline.
t0=$(date +%s)
"$VM" up
rc=$?
check_eq "$rc" 0 "vm.sh up succeeds"
boot_or_stop "$rc"
echo "  (boot + setup took $(( $(date +%s) - t0 ))s)"
check_eq "$(state)" running "the VM is running"
guest_ram_kib="$("$VM" run "awk '/^MemTotal:/ {print \$2}' /proc/meminfo" 2>/dev/null)"
check_true '[[ "$guest_ram_kib" =~ ^[0-9]+$ ]] && ((guest_ram_kib >= 1835008 && guest_ram_kib <= 2097152))' \
    "the kernel sees the low profile's 2 GiB less its reserved pages" "MemTotal reported '${guest_ram_kib:-nothing}' KiB"
boot_tmp_type="$("$VM" run 'findmnt -N 1 -n -o FSTYPE -T /tmp' 2>/dev/null)"
check_true '[ -n "$boot_tmp_type" ] && [ "$boot_tmp_type" != tmpfs ] && [ "$boot_tmp_type" != ramfs ]' \
    "the guest's boot namespace has disk-backed /tmp" "findmnt reported '${boot_tmp_type:-nothing}'"
memory="$(qemu_memory)"
smoke_config="$("$VM" config)"
smoke_machine="shared-$SMOKE_GUEST-disk-tmp"
check_contains "$smoke_config" "machine=$FLTH_CACHE_DIR/machines/$smoke_machine" "the machine is the shared guest's, named for its release"
check_contains "$(qemu_process)" "share=on" "guest memory is a shared backend, which a virtiofsd can reach"
# The forwarder plugin starts a host watcher for each synced folder that is not
# disabled, and the shared guest has none: a run's tree is attached by the harness
# (#222). A watcher never started is none a destroy can leave behind (#164).
check_eq "$(forwarders_left)" 0 "no forwarder watcher is started for the guest (#164)"

step "attach: each run's tree is a device of its own (#222)"
# The oracles are QEMU's own QMP, the guest's findmnt, and the process
# table: what the harness says is attached has to be what QEMU and the guest have.
qmp="$(printf '%s\n' "$smoke_config" | sed -n 's/^qmp=//p')"
standing="$(printf '%s\n' "$smoke_config" | sed -n 's/^run.standing=//p')"
devices() { perl "$REPO/scripts/lib/qmp.pl" "$qmp" '{"execute":"qom-list","arguments":{"path":"/machine/peripheral"}}' 2>/dev/null; }
check_contains "$(devices)" "\"fs-$standing\"" "QEMU has the standing run's device"
check_eq "$("$VM" run "findmnt -n -o FSTYPE $repo_guest" 2>/dev/null)" virtiofs "and the run sees its tree at $repo_guest over virtiofs"
check_eq "$("$VM" run "findmnt -n -o SOURCE $repo_guest" 2>/dev/null)" "$standing" "tagged with its run id"
attach_dir="$CONTENDER/attach"
mkdir -p "$attach_dir"
attach_machine="$(printf '%s\n' "$smoke_config" | sed -n 's/^machine=//p')"
"$VM" session bash -c '
    "$1" run true || exit
    printf "%s\n" "$FLTH_RUN_ID" > "$2/run"
    sed -n "s/^pid //p" "$3/attached/$FLTH_RUN_ID" > "$2/pid"
    "$1" run "findmnt -n -o SOURCE '"$repo_guest"'" > "$2/source"
' flth-attach "$VM" "$attach_dir" "$attach_machine" 2>"$attach_dir/err"
check_eq "$?" 0 "a session runs on its own tree ($(tail -n 1 "$attach_dir/err"))"
session_run="$(cat "$attach_dir/run" 2>/dev/null)"
check_eq "$(cat "$attach_dir/source" 2>/dev/null)" "$session_run" "a device tagged with the session's run"
check_true '! devices | grep "\"fs-$session_run\"" >/dev/null' "and when it ended its device was removed from QEMU" "its device is still in QEMU"
attach_pid="$(cat "$attach_dir/pid" 2>/dev/null)"
check_true '[ -n "$attach_pid" ] && ! kill -0 "$attach_pid" 2>/dev/null' "and its virtiofsd ($attach_pid) is gone" "its virtiofsd is still running"
check_contains "$(devices)" "\"fs-$standing\"" "while the standing run keeps its own"
if [ "$SMOKE_BOX" = rpi ]; then
    check_eq "$("$VM" run hostname 2>/dev/null)" rpi-dev "the guest's hostname is the Pi image's own"
    check_contains "$("$VM" run 'uname -a' 2>/dev/null)" "Linux rpi-dev " "uname -a runs in the guest"
else
    check_eq "$("$VM" run hostname 2>/dev/null)" "$smoke_machine" "the guest's hostname is the shared machine's name"
    check_contains "$("$VM" run 'uname -a' 2>/dev/null)" "Linux $smoke_machine" "uname -a runs in the guest"
fi
check_contains "$("$VM" run 'mkfs.ext4 -V 2>&1 | head -1' 2>/dev/null)" "mke2fs" "the consumer's setup installed its tooling inside the VM"
# The guest's serial console is logged in the machine directory, for a
# failed boot to show (#61). The oracle is the guest's own kernel: the
# release it reports is the one its boot banner wrote there.
console_log="$("$VM" config | sed -n 's/^machine=//p')/console.log"
release="$("$VM" run 'uname -r' 2>/dev/null)"
check_contains "$(cat "$console_log" 2>/dev/null)" "Linux version $release" \
    "the console log in the machine directory holds the guest kernel's boot banner"
check_eq "$("$VM" run 'test -r /run/systemd/shutdown/scheduled && echo armed' 2>/dev/null)" armed "the guest's own poweroff deadline is armed"
"$VM" run 'shutdown -c; rm -f /run/fs-linux-test-harness-rearmed' 2>/dev/null
check_eq "$("$VM" run 'test -r /run/systemd/shutdown/scheduled && echo armed' 2>/dev/null)" armed \
    "a call re-arms the deadline as it ends, on the guest's real logind (cancelled, then re-armed by the same call)"
"$VM" run 'uname -a; cat /etc/debian_version; nproc; free -m | sed -n 2p; df -h / | tail -1' 2>/dev/null | sed 's/^/  guest: /'

if [ "$(uname -s)" = Linux ]; then
step "memory: Linux returns freed pages with virtiofs attached"
balloon_pid="$(qemu_process | awk 'NR == 1 {print $1}')"
balloon_share="$(printf '%s\n' "$smoke_config" | sed -n 's/^share.host=//p')"
if python3 "$REPO/tests/smoke-memory/return.py" "$VM" "$balloon_pid" "$balloon_share" "$repo_guest"; then
    ok "QEMU returned resident memory and punched holes in the shared memfd"
else
    bad "the Linux guest did not demonstrate return of its shared memory"
fi
fi

step "watchdog: the guest's own tools answer it (#190)"
probe_out="$("$VM" run "$(cat "$REPO/guest/watchdog-probe.sh")" 2>/dev/null)"
check_contains "$probe_out" "mem " "the probe reads the guest's memory"
check_contains "$probe_out" "disk " "and its disk"
attempt=0
until "$VM" status 2>/dev/null | grep 'vm: watchdog: .* ok: ' >/dev/null || [ "$attempt" -ge 24 ]; do
    sleep 5
    attempt=$((attempt + 1))
done
check_contains "$("$VM" status 2>&1)" "vm: watchdog:" "a watchdog started with the guest, and status shows what it sees"
check_contains "$("$VM" status 2>&1)" " ok: the guest answers" "and a guest doing nothing reads as ok"

step "disposable: what a run leaves behind goes with its boot"
# The oracles are the guest's own losetup and findmnt, and the disk's
# bytes: QEMU opens it read-only on a disposable boot, so a checksum taken
# while the VM runs must still hold once the run has written and stopped.
machine="$("$VM" config | sed -n 's/^machine=//p')"
# THE BASE IS THE ENGINE'S: the engine records its disk beside the machine;
# the QEMU engine boots the published disk it records in published-base, and
# opens it read-only. Either is the disk this run must not change.
disk="$(find "$machine" -name 'linked-box.img' 2>/dev/null | head -1)"
[ -n "$disk" ] || disk="$(cat "$machine/published-base" 2>/dev/null)"
check_true '[ -f "$disk" ]' "the machine's disk is at $disk" \
    "no linked-box.img beside the machine and no published-base naming one"
sum() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | awk '{print $1}'; }
before="$(sum "$disk")"
cache_guest="$(sed -n 's/^FLTH_CACHE_GUEST="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
check_eq "$("$VM" run "findmnt -n -o FSTYPE $cache_guest" 2>/dev/null)" "$("$VM" run 'findmnt -n -o FSTYPE /' 2>/dev/null)" \
    "the declared cache is mounted at $cache_guest, a directory of the guest's own disk"
check_true '[ ! -e "$machine/cache.img" ]' "and no disk of its own" "a cache disk was made under $machine"
"$VM" run "echo kept > $cache_guest/flth-smoke-kept-this" 2>/dev/null
check_eq "$?" 0 "a run writes into the cache"
"$VM" run 'set -e
    echo left > /var/lib/flth-smoke-left-this
    truncate -s 16M /var/tmp/flth-smoke.img
    mkfs.ext4 -q -F /var/tmp/flth-smoke.img
    dev="$(losetup -f --show /var/tmp/flth-smoke.img)"
    mkdir -p /mnt/flth-smoke
    mount "$dev" /mnt/flth-smoke
    echo inside > /mnt/flth-smoke/file
    sync' 2>/dev/null
check_eq "$?" 0 "a run leaves a file, a loop device and a mount behind"
check_contains "$("$VM" run 'losetup -a' 2>/dev/null)" "/var/tmp/flth-smoke.img" "the guest's losetup lists the loop device"
check_contains "$("$VM" run 'findmnt -n -o SOURCE /mnt/flth-smoke' 2>/dev/null)" "/dev/loop" "and findmnt the mount"
"$VM" down
check_eq "$?" 0 "the VM stops"
check_artifacts_gone "$memory" down
check_eq "$(sum "$disk")" "$before" "the machine's disk is byte for byte what it was before the run"
# Boot: the next one sees nothing the last left behind.
t0=$(date +%s)
"$VM" up
rc=$?
check_eq "$rc" 0 "the next boot comes up"
boot_or_stop "$rc"
echo "  (a cold boot and the setup took $(( $(date +%s) - t0 ))s)"
check_eq "$("$VM" run 'test -e /var/lib/flth-smoke-left-this && echo left || echo gone' 2>/dev/null)" gone "the file the run left is gone"
check_eq "$("$VM" run 'losetup -a | grep -c flth-smoke' 2>/dev/null)" 0 "and so is its loop device"
check_eq "$("$VM" run 'findmnt -n /mnt/flth-smoke >/dev/null && echo mounted || echo unmounted' 2>/dev/null)" unmounted "and its mount"
check_eq "$("$VM" run 'test -e /var/tmp/flth-smoke.img && echo kept || echo gone' 2>/dev/null)" gone "and the image behind them"
check_contains "$("$VM" run 'mkfs.ext4 -V 2>&1 | sed -n 1p' 2>/dev/null)" "mke2fs" "while the setup ran again on the new boot"
check_eq "$("$VM" run "cat $cache_guest/flth-smoke-kept-this 2>/dev/null || echo gone" 2>/dev/null)" gone \
    "and what the run left in the declared cache went with the boot too (#186)"

step "run and share"
"$VM" run 'echo out; echo err >&2; exit 7' > "$CONTENDER/out" 2> "$CONTENDER/err"
check_eq "$?" 7 "run returns the guest's exit status"
check_eq "$(cat "$CONTENDER/out")" out "and its stdout"
check_contains "$(cat "$CONTENDER/err")" err "and its stderr"
printf 'from host %s\n' "$$" > "$CONTENDER/host-file.txt"
guest_path="$("$VM" put "$CONTENDER/host-file.txt")"
check_eq "$guest_path" /share/host-file.txt "put answers the guest path"
check_eq "$("$VM" run "cat $guest_path" 2>/dev/null)" "from host $$" "the guest reads the host's file"
"$VM" run "echo from guest > /share/guest-file.txt" 2>/dev/null
check_eq "$(cat "$("$VM" share)/guest-file.txt")" "from guest" "the host reads the guest's file"

step "share: a file the host writes stays as the host wrote it (#84)"
# The forwarder plugin's guest receiver opens every file an event names, writes
# its first byte back and sets its times, and truncates one it reads as empty.
# On a Mac that emptied a payload the host had just written. The oracle is the
# file itself, on the host: an event for it has long been delivered after three
# seconds, and a receiver would have moved a modification time set in the past.
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
check_eq "$("$VM" run 'pgrep -fc "notify-forwarder receive"' 2>/dev/null)" 0 "no forwarder receiver runs in the guest"
left_alone="$("$VM" share)/.smoke-left-alone"
head -c 65536 /dev/urandom > "$left_alone"
touch -t 200001010000 "$left_alone"
want="$(mtime "$left_alone") $(sum "$left_alone")"
sleep 3
check_eq "$(mtime "$left_alone") $(sum "$left_alone")" "$want" "nothing in the guest has written to a file the host wrote"
rm -f "$left_alone"

step "overlay: what the guest deletes goes back to the host (#105)"
# The oracle is QEMU's monitor. A write takes more of the host's disk until the
# overlay is deleted with the boot, and a suite that wrote and removed a lot could
# fill a small runner: more, in total, than the guest has free is written here, a
# chunk at a time. Stops at the first chunk the overlay kept, because on a host
# short of disk carrying on is the very failure this checks for.
#
# Nearly all of the guest's free space is reserved first: fallocate marks the
# blocks used and writes none of them, so "more than the guest has free" is about
# 1.5 GiB and not the 14 GiB of the whole disk, which every run wrote to the host.
# /var/cache is the consumer's and on the guest's own disk, so the reservation
# outlives the call that makes it.
overlay_reserve=/var/cache/flth-smoke-reserve
overlay_leave=1024
# What the steps above left unwritten reaches the overlay before it is first measured, so
# that it is not counted as the reservation's.
"$VM" run sync 2>/dev/null || bad "sync in the guest failed before the overlay was measured"
overlay_unreserved="$(overlay_mib)"
guest_free="$("$VM" run 'df -m --output=avail / | tail -n 1' 2>/dev/null | tr -d ' ')"
if [ "${guest_free:-0}" -gt "$overlay_leave" ]; then
    "$VM" run "fallocate -l $((guest_free - overlay_leave))M $overlay_reserve && sync" 2>/dev/null ||
        bad "reserving $((guest_free - overlay_leave)) MiB of the guest's disk failed"
fi
overlay_before="$(overlay_mib)"
check_true '[ $((${overlay_before:-9999} - ${overlay_unreserved:-0})) -lt 64 ]' \
    "reserving the guest's free space wrote none of it: $overlay_unreserved to $overlay_before MiB" \
    "reserving the guest's free space grew the overlay from $overlay_unreserved to $overlay_before MiB"
check_true '[ -n "$overlay_before" ]' "QEMU's monitor measures the overlay: $overlay_before MiB" "QEMU's monitor did not give the overlay's size"
# Bound each write's guest page cache while still writing more than free space.
overlay_chunk=512
# How much the overlay may grow and still count as given back. Real runs that wrote and
# deleted 14 GiB left it 5 MiB larger on Debian 12 and 32 to 61 MiB on Debian 13; one that
# kept this check's 1.5 GiB would be about 1 GiB larger at the least.
overlay_limit=128
guest_free="$("$VM" run 'df -m --output=avail / | tail -n 1' 2>/dev/null | tr -d ' ')"
overlay_written=0
overlay_after="${overlay_before:-0}"
while [ "$overlay_written" -le "${guest_free:-0}" ] && [ $((overlay_after - ${overlay_before:-0})) -lt "$overlay_limit" ]; do
    "$VM" run "dd if=/dev/zero of=/var/tmp/flth-smoke-chunk bs=1M count=$overlay_chunk oflag=direct conv=fsync status=none; rm -f /var/tmp/flth-smoke-chunk; sync" 2>/dev/null ||
        { bad "writing and deleting a chunk failed in the guest"; break; }
    overlay_written=$((overlay_written + overlay_chunk))
    # The guest sends its discards when the commit that freed the blocks ends,
    # which `sync` can return ahead of, so the overlay gets a moment to shrink.
    overlay_waited=0
    while :; do
        overlay_after="$(overlay_mib)"
        overlay_after="${overlay_after:-0}"
        echo "  (after $overlay_written MiB and ${overlay_waited}s: $overlay_after MiB)"
        if [ $((overlay_after - ${overlay_before:-0})) -lt "$overlay_limit" ] || [ "$overlay_waited" -ge 30 ]; then
            break
        fi
        sleep 3
        overlay_waited=$((overlay_waited + 3))
    done
done
echo "  (wrote and deleted $overlay_written MiB, of $guest_free MiB free; the overlay went from $overlay_before to $overlay_after MiB)"
check_true '[ $((overlay_after - ${overlay_before:-0})) -lt "$overlay_limit" ]' \
    "the overlay gave back what the guest deleted" \
    "the overlay kept what the guest deleted: $overlay_before MiB grew to $overlay_after MiB after $overlay_written MiB written and deleted"
check_true '[ "${guest_free:-0}" -gt 0 ] && [ "$overlay_written" -gt "$guest_free" ]' \
    "and more was written than the guest has free" \
    "only $overlay_written MiB of the guest's ${guest_free:-unknown} MiB free was written"
check_true '[ "${guest_free:-9999}" -le $((overlay_leave + 64)) ]' \
    "with no more than the $overlay_leave MiB left free" \
    "${guest_free:-unknown} MiB was free, not $overlay_leave: this run wrote all of that to the host's disk"
"$VM" run "rm -f $overlay_reserve" 2>/dev/null || bad "the reservation could not be removed"

step "direct I/O: a file on either share opens with O_DIRECT (#26)"
# Some image tools open their image with O_DIRECT (xfs_repair among them,
# and a loop device with direct I/O), and on the macOS engine that open
# failed with ENOTDIR on both shares: virtiofsd before 1.14.0 decoded an
# arm64 guest's open flags with x86_64 values, where arm64's O_DIRECT is
# O_DIRECTORY (christhomas/virtiofsd#3). scripts/host-tools.sh refuses
# those builds. This is the end-to-end check that 1.14.0 fixed it on a
# Mac, and it must stay green on 9p. A consumer meanwhile works on a guest-local copy (README,
# "Where a tool works on an image"); tests/guest-scratch.sh holds the
# smoke consumer to that.
for dir in /share "$repo_guest"; do
    out="$("$VM" run "f=$dir/.smoke-direct-io; rm -f \$f; dd if=/dev/zero of=\$f bs=4096 count=16 oflag=direct status=none && dd if=\$f of=/dev/null bs=4096 count=16 iflag=direct status=none && echo direct; rm -f \$f" 2>"$CONTENDER/direct-io.err")"
    if [ "$out" = direct ]; then
        ok "a file on $dir opens with O_DIRECT, to write and to read"
    else
        bad "a file on $dir does not open with O_DIRECT: $(tail -n 3 "$CONTENDER/direct-io.err" | tr '\n' ' ')"
    fi
done

step "file size: the guest's own disk and the documented way past it (#219)"
# A root ext4 without huge_file counts i_blocks in 512-byte units, so one file
# stops at 2 TiB (seen on the macOS arm64 Debian 12 guest; CI's x86_64 guests have
# huge_file): a sparse format-maximum image fails with
# EFBIG on /var/tmp, which a run binds from the root disk. The README names the
# limit ("Where a tool works on an image") and its disk-backed workaround.
# The root's own feature list is the oracle: the check holds the guest
# to whichever answer that list gives, so a box that gains huge_file shows here.
out="$("$VM" run 'f=/var/tmp/.smoke-big; rm -f $f
if truncate -s 3T $f 2>/dev/null; then echo root=fits; else echo root=efbig; fi; rm -f $f
dev="$(df --output=source / | tail -n 1)"
if ! features="$(tune2fs -l "$dev" 2>/dev/null | sed -n "s/^Filesystem features://p")"; then echo features=unknown
elif printf "%s\n" "$features" | grep -w huge_file >/dev/null; then echo features=huge; else echo features=nohuge; fi
d="$(mktemp -d /var/tmp/.smoke-disk.XXXXXX)"
truncate -s 64M "$d/fs.img" && mkfs.ext4 -q -F -b 4096 -O huge_file "$d/fs.img" && mkdir "$d/mnt" && mount -o loop "$d/fs.img" "$d/mnt" && truncate -s 3T "$d/mnt/big" && [ "$(stat -c %s "$d/mnt/big")" = 3298534883328 ] && echo disk=fits
umount "$d/mnt" 2>/dev/null; rm -rf "$d"' 2>"$CONTENDER/big-file.err")"
case "$out" in
    *features=nohuge*) check_contains "$out" root=efbig "without huge_file, a 3 TiB sparse file on /var/tmp is refused, as the README says" ;;
    *features=huge*) check_contains "$out" root=fits "with huge_file, a 3 TiB sparse file on /var/tmp fits (this guest's root has no 2 TiB limit)" ;;
    *) bad "the guest root's ext4 features could not be read: $out $(tail -n 3 "$CONTENDER/big-file.err" | tr '\n' ' ')" ;;
esac
check_contains "$out" disk=fits "a 3 TiB sparse file fits on a disk-backed huge_file filesystem"
step "share: a hard-linked file opens at once after its first name goes (#162)"
# An export that publishes with a hard link and then removes its staging name
# reads the file straight after. On a Mac (virtiofsd 1.14.0) the new name was
# not found for about two seconds on either share, while the guest's own disk
# found it at once. The oracle is the guest's own shell, opening the file at
# once with no retry; /var/tmp, on the guest's disk, is the control.
for dir in /share "$repo_guest" /var/tmp; do
    out="$("$VM" run "d=$dir/.smoke-hardlink; rm -rf \$d; mkdir \$d && cd \$d && head -c 6 /dev/zero > a && ln a b && rm a && wc -c < b; cd /; rm -rf \$d" 2>"$CONTENDER/hardlink.err")"
    if [ "$out" = 6 ]; then
        ok "on $dir a hard-linked file opens at once after its first name is removed"
    else
        bad "on $dir a hard-linked file is not found after its first name is removed: $(tail -n 3 "$CONTENDER/hardlink.err" | tr '\n' ' ')"
    fi
done

step "share: an extended attribute whose name is not UTF-8 (#274)"
# A consumer that tests byte-exact attribute names sets one such as
# user.caf\xe9\xff on /repo. Upstream virtiofsd before 1.14.0 panicked in
# setxattr on a name that is not UTF-8, so the guest's request was never
# answered and the call hung until its job's limit; scripts/host-tools.sh
# refuses those builds on Linux. The oracle is the guest's own kernel, through
# tests/smoke-xattr.py's os.setxattr, getxattr and listxattr on the raw bytes. On Linux the
# host's filesystem takes any bytes, so the name sets and reads back. On macOS
# APFS refuses a name that is not UTF-8, so the answer there is EINVAL, at once:
# a refusal is that host's correct answer, a hang is not. Either way the call
# has a limit, and a call still held when it passes stops the run, since the
# guest then holds a request that will never complete.
xattr_script="$("$VM" put "$REPO/tests/smoke-xattr.py" 2>/dev/null)"
bounded 60 "$VM" run "python3 $xattr_script $repo_guest/.smoke-xattr" > "$CONTENDER/xattr.out" 2> "$CONTENDER/xattr.err"
rc=$?
out="$(tr '\n' ' ' < "$CONTENDER/xattr.out")"
if [ "$rc" -eq 142 ]; then
    bad "setting an extended attribute whose name is not UTF-8 on $repo_guest did not return within 60s: the host's virtiofsd never answered (#274)"
    echo "  smoke: the guest holds a request on $repo_guest that will never complete, so no later step can trust it; stopping" >&2
    verdict
    exit 1
fi
case "$(uname -s)" in
    Darwin)
        check_eq "$out" "set=EINVAL " "on macOS a name that is not UTF-8 is refused with EINVAL at once (APFS), and the call returns" ;;
    *)
        check_eq "$out" "value=0102 listed=True " "on $repo_guest an extended attribute whose name is not UTF-8 sets, reads back and is listed by its bytes" ;;
esac
[ "$rc" -eq 0 ] || bad "the extended attribute call exited $rc: $(tail -n 3 "$CONTENDER/xattr.err" | tr '\n' ' ')"

step "guest resource limits: automatic updates stay off and builds default to one job"
for unit in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
    out="$("$VM" run "state=\$(systemctl is-enabled '$unit' 2>/dev/null || true); case \$state in ''|not-found) echo absent ;; masked) systemctl is-active --quiet '$unit' || echo masked-inactive ;; *) echo \$state ;; esac" 2>/dev/null)"
    case "$out" in
        absent | masked-inactive) ok "$unit cannot run automatically" ;;
        *) bad "$unit is not masked and inactive: $out" ;;
    esac
done
check_eq "$("$VM" run 'printf "%s" "${CARGO_BUILD_JOBS-unset}"' 2>/dev/null)" 1 'a real guest run exports one build job'
check_eq "$("$VM" exec 'printf "%s" "${CARGO_BUILD_JOBS-unset}"' 2>/dev/null)" 1 'a real guest exec exports one build job'
check_eq "$("$VM" run 'cat /share/setup-build-jobs' 2>/dev/null)" 1 'the real consumer setup receives one build job'
check_eq "$(FLTH_BUILD_JOBS=2 "$VM" run 'printf "%s" "${CARGO_BUILD_JOBS-unset}"' 2>/dev/null)" 2 'a real guest receives an explicit build override'

step "apt-ready: the package manager's lock, as the guest's own dpkg sees it"
# The boot ran guest/apt-ready.sh; the consumer's setup then
# installed packages, which is the proof it left the lock free. Here the
# same script meets a REAL dpkg-style (POSIX fcntl) lock in a real guest
# kernel, and dpkg itself is the oracle for whether the lock is held.
"$VM" put "$REPO/guest/apt-ready.sh" >/dev/null
"$VM" run 'setsid python3 -c "import fcntl, time; f = open(\"/var/lib/dpkg/lock-frontend\", \"w\"); fcntl.lockf(f, fcntl.LOCK_EX); time.sleep(120)" </dev/null >/dev/null 2>&1 & echo $! > /run/flth-smoke-locker; sleep 2' 2>/dev/null
locker="$("$VM" run 'cat /run/flth-smoke-locker' 2>/dev/null)"
out="$("$VM" run 'dpkg --configure -a' 2>&1)"
check_contains "$out" "lock" "the oracle: the guest's dpkg refuses to run while the lock is held"
out="$("$VM" run 'bash /share/apt-ready.sh 2' 2>&1)"
rc=$?
check_true '[ "$rc" -ne 0 ]' "apt-ready fails on a lock held past its wait" "apt-ready passed with the dpkg lock held (exit $rc)"
check_contains "$out" "held by pid $locker" "and names the process holding it"
"$VM" run "kill $locker" 2>/dev/null
check_eq "$("$VM" run 'bash /share/apt-ready.sh 10 >/dev/null && dpkg --configure -a && echo free' 2>/dev/null)" free \
    "once released, apt-ready passes and the guest's dpkg agrees"

step "apt-ready: a dpkg transaction an earlier boot left half done"
# dpkg journals a transaction in /var/lib/dpkg/updates/ and empties it when
# the transaction completes; a numbered entry left there is what an
# install stopped part way through leaves behind, and it is exactly what
# apt reads as "dpkg was interrupted". The guest's own apt is the oracle,
# before and after.
"$VM" run 'touch /var/lib/dpkg/updates/0000' 2>/dev/null
out="$("$VM" run 'apt-get check' 2>&1)"
check_contains "$out" "dpkg was interrupted" "the oracle: the guest's apt refuses an interrupted dpkg"
out="$("$VM" run 'bash /share/apt-ready.sh 10' 2>&1)"
rc=$?
check_eq "$rc" 0 "apt-ready finishes the transaction"
check_eq "$("$VM" run 'ls -A /var/lib/dpkg/updates/' 2>/dev/null)" "" "and dpkg's journal is empty after it"
out="$("$VM" run 'apt-get check' 2>&1)"
rc=$?
check_eq "$rc" 0 "and the guest's apt agrees the package manager is usable"
check_true 'case "$out" in *interrupted*) false ;; esac' "with no interruption reported" "apt still reports an interruption: $out"

step "exec: the per-call path"
"$VM" exec 'echo out; echo err >&2; exit 7' > "$CONTENDER/out" 2> "$CONTENDER/err"
check_eq "$?" 7 "exec returns the guest's exit status"
check_eq "$(cat "$CONTENDER/out")" out "and its stdout"
check_contains "$(cat "$CONTENDER/err")" err "and its stderr"
out="$("$VM" exec 'kill -KILL "$$"' 2>&1)"
check_eq "$?" 137 "exec preserves the status of a SIGKILLed guest command"
check_contains "$out" 'status 137 is consistent with SIGKILL' "and reports the possible signal cause"
check_eq "$("$VM" exec "test -d $repo_guest && echo mounted" 2>/dev/null)" mounted "the consumer repository is mounted in the guest"
check_eq "$("$VM" exec "cat $repo_guest/$(basename "$FLTH_CONFIG") | sed -n 's/^name = //p'" 2>/dev/null)" '"flth-smoke"' \
    "and it is this consumer's own tree"
"$VM" exec "touch $repo_guest/.smoke-wrote-this" 2>/dev/null
check_true '[ -f "$CONSUMER/.smoke-wrote-this" ]' "the guest can write to it, so a build in there reaches the host" "the repository mount is read-only in the guest"
rm -f "$CONSUMER/.smoke-wrote-this"
ruby "$REPO/tests/exec-cost.rb" "$VM" "$CONTENDER"
check_eq "$?" 0 "exec meets its per-call budget and beats measured calls without SSH reuse"

step "a lost guest: the call says what stopped it (#105)"
# Paused through QEMU's own monitor, under a call that is running. ssh's keepalive
# gives up, as it did on the runner whose disk filled. That takes about two minutes
# by default, so this call has a keepalive of about six seconds, on an ssh master
# of its own (#252): what follows a lost connection is the same however long ssh
# waited for it, and the shared master keeps the default.
FLTH_TEST_SSH_ALIVE_INTERVAL=2 FLTH_TEST_SSH_ALIVE_COUNT=3 \
    "$VM" exec 'sleep 600' > "$CONTENDER/lost.out" 2> "$CONTENDER/lost.err" &
lost_call=$!
sleep 5
monitor stop >/dev/null
check_eq "$?" 0 "QEMU's monitor pauses the guest under a running exec"
wait "$lost_call"
check_eq "$?" 255 "the call ends with ssh's own status"
lost="$(cat "$CONTENDER/lost.err")"
check_contains "$lost" "what stopped it: QEMU paused the guest" "and says QEMU paused the guest"
check_contains "$lost" "VM status: paused" "in the status QEMU's monitor gives"
check_contains "$lost" "free on the host's disk holding the overlay" "and what is free on the disk under it"
check_eq "$(cat "$CONTENDER/lost.out")" "" "and none of that is on stdout"
monitor cont >/dev/null
check_eq "$("$VM" run 'echo back' 2>/dev/null)" back "the guest carries on when QEMU lets it"

step "reload: the VM restarts in place"
boot_before="$("$VM" run 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
# Boot: a reload really reboots the guest in place (#122). Every step from here to
# "hold and reap" runs on this boot, and none of them ends it.
"$VM" reload
check_eq "$?" 0 "reload stops the VM and boots it again"
check_eq "$(state)" running "the VM is back"
boot_after="$("$VM" run 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
check_true '[ -n "$boot_after" ] && [ "$boot_after" != "$boot_before" ]' "the guest really rebooted" \
    "the guest's boot id did not change across the reload ($boot_before, $boot_after)"

step "guest-test: the suite runs inside the guest"
"$VM" guest-test > "$CONTENDER/guest-test.log" 2>&1
rc=$?
sed 's/^/  guest-test: /' "$CONTENDER/guest-test.log" | tail -5
check_eq "$rc" 0 "vm.sh guest-test exits 0 for a passing in-guest suite"
check_contains "$(cat "$CONTENDER/guest-test.log")" "in-guest suite: $repo_guest as root" \
    "the command ran in the guest, from the repository mount"
check_contains "$(cat "$CONTENDER/guest-test.log")" 'in-guest build jobs: 1' 'the real guest-test inherits one build job'
check_contains "$(cat "$CONTENDER/guest-test.log")" 'in-guest scratch: /var/tmp/flth-tmp' 'the real guest-test uses disk-backed scratch'
check_eq "$("$VM" exec 'test -e "$(cat /share/scratch-root)" && echo left || echo gone' 2>/dev/null)" gone 'the completed run removes its temporary directory'
check_eq "$(cat "$("$VM" share)/results/verdict" 2>/dev/null)" pass "and its results are on the share"
check_eq "$(state)" running "the guest stays up for the next run"

"$VM" guest-test corrupt > "$CONTENDER/guest-test-corrupt.log" 2>&1
rc=$?
check_true '[ "$rc" -ne 0 ]' "a corrupted image fails guest-test too (exit $rc)" "a corrupted in-guest run passed"

step "test: a passing suite"
"$VM" test
check_eq "$?" 0 "vm.sh test exits 0 for a passing suite"
results="$("$VM" share)/results"
check_eq "$(cat "$results/verdict" 2>/dev/null)" pass "the verdict collected on the host is pass"
check_contains "$(cat "$results/e2fsck.log" 2>/dev/null)" "Pass 5: Checking group summary information" "e2fsck ran to completion, and its log came back"
check_eq "$(state)" running "the guest stays up for the next run"

step "test: a corrupted image MUST fail"
"$VM" test corrupt
rc=$?
check_true '[ "$rc" -ne 0 ]' "vm.sh test exits non-zero ($rc) when the suite finds corruption" "a corrupted image passed"
check_eq "$(cat "$results/verdict" 2>/dev/null)" fail "the verdict collected on the host is fail"
check_contains "$(cat "$results/cmp.log" 2>/dev/null)" differ "because the content check found the flipped byte"

step "signal: a VM that stays up keeps its shares (#130)"
# Each call has a limit of its own: a dead share holds whatever reads it, in the
# guest and in the ssh waiting on it, for as long as anyone lets it. Answers go to
# a file: an ssh outliving its limit would hold a capture's pipe open.
signal_dir="$CONTENDER/signal"
mkdir -p "$signal_dir"
# Not through `bounded`: a function run in the background is a subshell, and $! has
# to be the session itself for the signal below to reach it.
perl -e 'alarm shift; exec @ARGV or exit 127' 1800 "$VM" session bash -c '
    "$1" up || exit
    sleep 600 &
    echo "$!" > "$2/descendant"
    : > "$2/ready"
    wait
' flth-signal "$VM" "$signal_dir" > "$signal_dir/session.log" 2>&1 &
signal_session=$!
while [ ! -e "$signal_dir/ready" ] && kill -0 "$signal_session" 2>/dev/null; do
    sleep 1
done
check_true '[ -e "$signal_dir/ready" ]' "the session's command boots the VM" "the session ended before its command had booted the VM"
kill -TERM "$signal_session" 2>/dev/null
wait "$signal_session"
check_eq "$?" 143 "a signalled session exits 143"
signal_descendant="$(cat "$signal_dir/descendant" 2>/dev/null)"
# By state, not `kill -0`: an ended process nothing has reaped yet still answers it.
case "$(ps -o stat= -p "${signal_descendant:-0}" 2>/dev/null)" in
    '' | *Z*) signal_survived=0 ;;
    *) signal_survived=1 ;;
esac
if [ -n "$signal_descendant" ] && [ "$signal_survived" = 0 ]; then
    ok "the command's descendant has ended"
else
    bad "the command's descendant survived the session"
fi
check_eq "$(state)" running "the guest stays up for the next run"
signal_share="$("$VM" share)"
printf 'from the host\n' > "$signal_share/signal-marker"
bounded 120 "$VM" run 'timeout -s KILL 30 cat /share/signal-marker' > "$signal_dir/share" 2>/dev/null
check_eq "$(cat "$signal_dir/share")" "from the host" "/share still answers in the guest"
bounded 120 "$VM" run "timeout -s KILL 30 test -f $repo_guest/fs-linux-test-harness.toml && echo present" > "$signal_dir/repo" 2>/dev/null
check_eq "$(cat "$signal_dir/repo")" present "$repo_guest still answers in the guest"
bounded 120 "$VM" run "timeout -s KILL 30 sh -c 'echo from the guest > /share/signal-back'" > /dev/null 2>&1
check_eq "$(cat "$signal_share/signal-back" 2>/dev/null)" "from the guest" "and a write to /share still reaches the host"
rm -f "${signal_share:?}/signal-marker" "${signal_share:?}/signal-back"

step "signal: it stops the guest command it started, and only that (#139)"
# The oracle is the guest's own process table. Full command lines, so that no
# shell naming one of these in its arguments can answer. `timeout` moves itself and
# its child to a process group of their own, and is not the shell's last command,
# so the shell does not exec it.
guest_call_session() {
    perl -e 'alarm shift; exec @ARGV or exit 127' 600 "$VM" session bash -c '"$1" run "$2"' \
        flth-guest-call "$VM" "$1" >> "$signal_dir/guest-call.log" 2>&1 &
    guest_call=$!
}
guest_call_session 'timeout 900 sleep 1001; echo after'
signalled_call=$guest_call
guest_call_session 'sleep 1002'
other_call=$guest_call
check_true 'wait_guest_runs "sleep 1001" 1' "the first session's command is running in the guest" "the first session's command never showed in the guest"
check_true 'wait_guest_runs "sleep 1002" 1' "the second session's too" "the second session's command never showed in the guest"
kill -TERM "$signalled_call" 2>/dev/null
wait "$signalled_call"
check_eq "$?" 143 "a signalled session exits 143"
check_true 'wait_guest_runs "sleep 1001" 0' "its guest command has ended in the guest" "its guest command is still running in the guest"
check_eq "$(guest_runs "timeout 900 sleep 1001")" 0 "and so has the timeout that moved it to another group"
check_eq "$(guest_runs "sleep 1002")" 1 "the second session's command is still running"
check_eq "$(state)" running "the VM stays up"
kill -TERM "$other_call" 2>/dev/null
wait "$other_call"
check_true 'wait_guest_runs "sleep 1002" 0' "a signal to the second session stops its command" "the second session's command outlived its signal"

step "hold and reap"
"$VM" hold
check_eq "$("$VM" run 'test -e /run/fs-linux-test-harness-held && ! test -e /run/systemd/shutdown/scheduled && echo held' 2>/dev/null)" held \
    "hold marks the guest and cancels its deadline"
"$VM" reap
check_eq "$(state)" running "reap leaves a held VM running"
machine="$("$VM" config | sed -n 's/^machine=//p')"
rm -f "$machine/keep-running"
"$VM" reap
check_eq "$(state)" running "reap leaves an unheld shared guest running too: it is there for the next run"
# One down for both: the guest the signalled sessions left, held and reaped, stops
# when nobody is using it. A boot between them would prove nothing (#252).
bounded 600 "$VM" down
check_eq "$?" 0 "the VM the signalled sessions left stops"
check_eq "$(state)" not-running "and is down"
check_eq "$(state)" not-running "and down, with nobody using it, stops it"

step "poweroff: a guest that powers itself off leaves no forwarder (#135)"
poweroff_session='
    "$1" up || exit
    "$1" exec "systemctl poweroff" > /dev/null 2>&1
    attempt=0
    while [ "$attempt" -lt 120 ] && "$1" status > /dev/null 2>&1; do
        sleep 1
        attempt=$((attempt + 1))
    done
    "$1" status > /dev/null 2>&1 && exit 9
    exit 0
'
# Boot: a session that boots a guest which then powers itself off ends cleanly.
bounded 1800 "$VM" session bash -c "$poweroff_session" flth-poweroff "$VM"
check_eq "$?" 0 "a session whose guest powered itself off ends cleanly"
check_eq "$(state)" not-running "and the VM is down"
check_no_forwarders "a session ended on a powered-off guest"

step "test: the guest a run booted stays up"
# Boot: a run that has to boot the guest leaves it up for the next run.
"$VM" test
check_eq "$?" 0 "the suite passes"
check_eq "$(state)" running "and the guest it booted is left running for the next run"

step "a lost guest: one that powers itself off (#105)"
"$VM" exec 'systemctl poweroff; sleep 300' > "$CONTENDER/poweroff.out" 2> "$CONTENDER/poweroff.err"
check_eq "$?" 255 "a call under a guest that powers itself off ends with ssh's own status"
lost="$(cat "$CONTENDER/poweroff.err")"
check_contains "$lost" "what stopped it: the guest powered itself off" "and says so, from the console"
check_contains "$lost" "[console]" "with the tail of the console"

step "boot signal: a boot that a signal stopped is not a VM to keep (#134)"
boot_signal_dir="$CONTENDER/boot-signal"
mkdir -p "$boot_signal_dir"
# Boot, twice: one a signal stops part way, then the run after it, with its shares.
perl -e 'alarm shift; exec @ARGV or exit 127' 1800 "$VM" session bash -c '
    "$1" up || exit
    : > "$2/booted"
    sleep 600
' flth-boot-signal "$VM" "$boot_signal_dir" > "$boot_signal_dir/session.log" 2>&1 &
boot_signal_session=$!
# The process table, not `status`: the signal has to land between QEMU starting
# and the shares being mounted, and `status` asks the engine until the guest is
# up. Whichever engine booted it, the machine's own QEMU names the machine.
until [ -n "$(qemu_process 2>/dev/null)" ] || ! kill -0 "$boot_signal_session" 2>/dev/null; do
    sleep 0.2
done
check_true '[ ! -e "$boot_signal_dir/booted" ]' "the signal lands during the boot" "the boot finished before the signal, so this says nothing"
kill -TERM "$boot_signal_session" 2>/dev/null
wait "$boot_signal_session"
check_eq "$?" 143 "a session signalled during a boot exits 143"
check_eq "$(state)" not-running "and leaves no guest without its shares"
bounded 1800 "$VM" run "timeout -s KILL 30 findmnt -n /share > /dev/null && timeout -s KILL 30 findmnt -n $repo_guest > /dev/null && echo mounted" > "$boot_signal_dir/run" 2>/dev/null
check_eq "$(cat "$boot_signal_dir/run")" mounted "the next run boots a guest with /share and $repo_guest mounted"

step "an abrupt QEMU stop: the next boot reclaims abandoned memory"
# On the guest the last run booted, which `up` joins: what this proves is the boot
# after the kill, and a boot before it would prove nothing (#252).
"$VM" up
rc=$?
check_eq "$rc" 0 "the abrupt-stop guest is up"
boot_or_stop "$rc"
abrupt_memory="$(qemu_memory)"
generation=""
if [ -n "$abrupt_memory" ]; then generation="$(memory_stamp "$abrupt_memory")"; fi
pid="$(qemu_process | awk '{print $1}')"
case "$pid" in
    '' | *[!0-9]*) bad "the smoke QEMU's pid could not be identified"; verdict; exit 1 ;;
esac
kill -KILL "$pid"
check_eq "$?" 0 "only the smoke QEMU is stopped abruptly"
attempt=0
while [ "$attempt" -lt 10 ]; do
    [ -z "$(qemu_process)" ] && break
    sleep 1
    attempt=$((attempt + 1))
done
check_eq "$(qemu_process)" '' "the abruptly stopped QEMU is gone"
# Boot: the one after an abrupt stop, which must not reuse what QEMU abandoned.
"$VM" up
rc=$?
check_eq "$rc" 0 "a new boot follows the abrupt stop"
boot_or_stop "$rc"
if [ -n "$abrupt_memory" ]; then
    replacement="$(memory_stamp "$(qemu_memory)")"
    if [ "$generation" != "$replacement" ]; then
        ok "the abandoned memory file was replaced, not reused"
    else
        bad "the next boot reused abandoned memory"
    fi
fi

step "down"
"$VM" down
check_eq "$?" 0 "vm.sh down succeeds"
check_eq "$(state)" not-running "the VM is confirmed stopped"
check_no_forwarders "vm.sh down"

step "destroy"
# The guest booted after the abrupt stop: one destroy answers for it and for the
# first boot's artifacts.
"$VM" destroy
rc=$?
check_eq "$rc" 0 "vm.sh destroy succeeds"
check_eq "$rc" 0 "the abrupt-stop guest is destroyed"
check_contains "$("$VM" status 2>&1)" "(absent)" "the VM no longer exists"
check_no_forwarders "vm.sh destroy"
check_artifacts_gone "$memory" destroy
check_artifacts_gone "$abrupt_memory" 'destroy after abrupt stop'
check_no_forwarders "vm.sh destroy after an abrupt stop"

step "short deadline: the guest takes logins until it powers off on time (#150)"
# The oracles are the guest's own: logind writes /run/nologin for a poweroff less
# than five minutes away, sshd decides a login with it there, and logind's record
# says when the poweroff is. The status of `up` is the setup's first login. A new
# connection bypasses the harness's shared
# one, which sshd has already let in. The guest clock bounds when logind can
# have armed the timer, and the console confirms the guest actually powers off.
# Boot: the deadline is set at boot, so a five-minute one needs a guest of its own.
deadline_vm destroy >/dev/null 2>&1 || true
deadline_vm up
rc=$?
check_eq "$rc" 0 "a five-minute deadline lets the setup finish"
boot_or_stop "$rc"
check_eq "$(deadline_vm run 'test -e /run/nologin && echo present' 2>/dev/null)" present \
    "the first command runs with logind's /run/nologin in place"
deadline_ssh() {
    ssh -F "$(deadline_vm config | sed -n 's/^machine=//p')/ssh-config" -o ControlPath=none -T default "$@"
}
check_eq "$(deadline_ssh 'sudo -n echo logged-in' 2>/dev/null </dev/null)" logged-in \
    "a new connection is let in and reaches root"
poweroff_due() { deadline_vm run 'sed -n "s/^USEC=//p" /run/systemd/shutdown/scheduled' 2>/dev/null; }
# The re-arm window on the guest's real logind (#152): a sixth of the deadline, 50s
# of these five minutes. A call that finds the last re-arm 55s old re-arms as it ends;
# under the old window of a whole minute it did not, and a one-minute deadline could
# power the guest off during a call. A call that finds it 30s old leaves it alone.
rearm_stamp="$(sed -n 's/^FLTH_GUEST_REARM_STAMP="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
due_window="$(poweroff_due)"
sleep 2
deadline_vm run "echo \$(( \$(date +%s) - 55 )) > $rearm_stamp" >/dev/null 2>&1
due_moved="$(poweroff_due)"
check_true '[ -n "$due_window" ] && [ -n "$due_moved" ] && [ "$due_moved" -gt "$due_window" ]' \
    "a call 55s after the last re-arm moves the poweroff, inside a five-minute deadline's 50s window ($due_window to $due_moved)" \
    "a call 55s after the last re-arm did not move the poweroff ($due_window to $due_moved)"
deadline_vm run "echo \$(( \$(date +%s) - 30 )) > $rearm_stamp" >/dev/null 2>&1
check_eq "$(poweroff_due)" "$due_moved" "and a call 30s after one leaves the poweroff where it was"
due_before="$(poweroff_due)"
sleep 65
read -r due_after due_rearmed due_observed <<< "$(deadline_vm run "
    due=\$(sed -n 's/^USEC=//p' /run/systemd/shutdown/scheduled)
    printf '%s %s %s\n' \"\$due\" \"\$(cat $rearm_stamp)\" \"\$(date +%s)\"
" 2>/dev/null)"
check_true '[ -n "$due_before" ] && [ -n "$due_after" ] && [ "$due_after" -gt "$due_before" ]' \
    "a call after the rate limit moves the poweroff in logind's record ($due_before to $due_after)" \
    "a call after the rate limit did not move the poweroff in logind's record ($due_before to $due_after)"
# The stamp is written before requesting the shutdown and the clock is read
# after logind records it. Account for the whole seconds in both readings.
if [[ "$due_after $due_rearmed $due_observed" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] &&
    (( due_after >= (due_rearmed + 300) * 1000000 )) &&
    (( due_after < (due_observed + 301) * 1000000 )); then
    ok "logind schedules poweroff five minutes after the last re-arm"
    deadline_console="$(deadline_vm config | sed -n 's/^machine=//p')/console.log"
    # Poll for confirmed stop. Host scheduling can delay when it is observed.
    # The smoke task's overall timeout handles a guest that never stops.
    while :; do
        case "$(deadline_vm status 2>&1)" in
            *"not running (stopped)"* | *"not running (absent)"*) break ;;
        esac
        sleep 5
    done
    check_contains "$(tail -n 40 "$deadline_console" 2>/dev/null)" "Power down" \
        "the guest stops on its own and records a power-off on its console"
else
    bad "logind did not schedule poweroff five minutes after the last re-arm (USEC=$due_after, guest clock=$due_rearmed to $due_observed)"
fi
deadline_vm down
check_eq "$?" 0 "down clears up after a guest that powered itself off"
deadline_vm destroy
check_eq "$?" 0 "the five-minute guest is destroyed"

step "watchdog: a process stuck in the guest's kernel ends the guest, and the call says why (#190)"
# The oracle is the guest's own kernel: a write into a filesystem that fsfreeze has
# frozen waits in uninterruptible sleep, with no progress, until it is thawed, and
# nothing thaws it. SIGKILL cannot clear it. The limits are short so that this takes
# a minute or two; the watchdog takes them from the environment of the `up` that
# starts it.
stuck_vm() { FLTH_WATCHDOG_INTERVAL=5 FLTH_WATCHDOG_WARN_SECS=10 FLTH_WATCHDOG_STUCK_SECS=45 "$VM" "$@"; }
# Boot: the watchdog takes its limits from the `up` that starts it.
stuck_vm destroy >/dev/null 2>&1 || true
stuck_vm up
rc=$?
check_eq "$rc" 0 "a guest boots with a watchdog whose stuck limit is 45s"
boot_or_stop "$rc"
t0=$(date +%s)
# Bounded on the host: a watchdog that never ends the guest fails this step in five
# minutes, and the guest is then forced down the way the watchdog would have done it,
# so nothing after this waits on the frozen filesystem.
stuck_out="$(bounded 300 "$VM" run 'set -e
    truncate -s 16M /var/tmp/flth-stuck.img
    mkfs.ext4 -q -F /var/tmp/flth-stuck.img
    dev="$(losetup -f --show /var/tmp/flth-stuck.img)"
    mkdir -p /mnt/flth-stuck
    mount "$dev" /mnt/flth-stuck && fsfreeze -f /mnt/flth-stuck
    echo stuck > /mnt/flth-stuck/file' 2>&1)"
rc=$?
if [ "$rc" = 142 ]; then
    bounded 120 "$VM" watchdog-end "smoke: the watchdog did not end the stuck guest in 300s" >/dev/null 2>&1
fi
took=$(( $(date +%s) - t0 ))
check_eq "$rc" 75 "the call that holds the stuck process fails with the watchdog's own status"
check_contains "$stuck_out" "the watchdog ended this guest: process " "naming the stuck process"
check_contains "$stuck_out" "This is not a failure of the suite" "and saying it is not the suite's failure"
check_true '[ "$took" -le 240 ]' "and the guest ends within its limit: ${took}s for a 45s limit" \
    "the guest took ${took}s to end, for a 45s limit"
stuck_machine="$(stuck_vm config | sed -n 's/^machine=//p')"
check_contains "$(cat "$stuck_machine/watchdog.log" 2>/dev/null)" "has made no progress for" \
    "the watchdog warned of the process before it ended the guest"
check_contains "$(stuck_vm status 2>&1)" "the watchdog ended it: process " "status says the watchdog ended it, and why"
stuck_vm down
check_eq "$?" 0 "down clears up after a guest the watchdog ended"
stuck_vm destroy
check_eq "$?" 0 "the guest the watchdog ended is destroyed"

fi # end of part core

if part guests; then
# Two profile guests run together below. Give each 1 GiB to leave room for the host.
export FLTH_SHARED_MEMORY=1G
step "watchdog: a guest that stops answering ends, and each session on it says why (#190)"
# The oracle is QEMU's own monitor: `stop` pauses every vCPU, so the guest answers
# nothing while its process lives on. Two sessions, each a run of its own, hold a
# call into it. The watchdog must end the guest within its silent limit and tell both
# suites why; neither may read it as its own failure. Each session's ssh keeps alive
# for ten minutes, so it is the watchdog that ends the call and not ssh giving up.
silent_vm() { FLTH_WATCHDOG_INTERVAL=5 FLTH_WATCHDOG_SILENT_SECS=30 "$VM" "$@"; }
silent_dir="$CONTENDER/silent"
mkdir -p "$silent_dir"
# Boot: the watchdog takes its silent limit from the `up` that starts it.
silent_vm destroy >/dev/null 2>&1 || true
silent_vm up
rc=$?
check_eq "$rc" 0 "a guest boots with a watchdog whose silent limit is 30s"
boot_or_stop "$rc"
silent_session() {
    # silent_session <name> <guest command>: a session holding one call, in the background
    FLTH_TEST_SSH_ALIVE_INTERVAL=30 FLTH_TEST_SSH_ALIVE_COUNT=20 \
        perl -e 'alarm shift; exec @ARGV or exit 127' 900 "$VM" session bash -c '"$1" run "$2"' \
        "flth-silent-$1" "$VM" "$2" > "$silent_dir/$1.out" 2> "$silent_dir/$1.err" &
    silent_pid=$!
}
silent_session one 'sleep 1011'
silent_one=$silent_pid
silent_session two 'sleep 1012'
silent_two=$silent_pid
check_true 'wait_guest_runs "sleep 1011" 1' "the first session's command is running in the guest" "the first session's command never showed in the guest"
check_true 'wait_guest_runs "sleep 1012" 1' "the second session's too" "the second session's command never showed in the guest"
silent_machine="$(silent_vm config | sed -n 's/^machine=//p')"
silent_runs() { cat "$silent_machine"/sessions/* 2>/dev/null | awk -F '\t' '$4 != ""' | wc -l | tr -d ' '; }
check_eq "$(silent_runs)" 2 "the guest lists both sessions, each with a run of its own"
t0=$(date +%s)
monitor stop >/dev/null
check_eq "$?" 0 "QEMU's monitor pauses the guest under both sessions"
# Bounded on the host: a watchdog that never ends the guest fails this step in five
# minutes, and the guest is then forced down the way the watchdog would have done it.
silent_waited=0
while [ "$silent_waited" -lt 300 ] &&
    { kill -0 "$silent_one" 2>/dev/null || kill -0 "$silent_two" 2>/dev/null; }; do
    sleep 1
    silent_waited=$((silent_waited + 1))
done
if [ "$silent_waited" -ge 300 ]; then
    bounded 120 "$VM" watchdog-end "smoke: the watchdog did not end the silent guest in 300s" >/dev/null 2>&1
fi
took=$(( $(date +%s) - t0 ))
wait "$silent_one"
check_eq "$?" 75 "the first session fails with the watchdog's own status"
wait "$silent_two"
check_eq "$?" 75 "and so does the second"
check_contains "$(cat "$silent_dir/one.err")" "the watchdog ended this guest: the guest did not answer for " \
    "the first session says the guest stopped answering"
check_contains "$(cat "$silent_dir/one.err")" "This is not a failure of the suite" "and that it is not its suite's failure"
check_contains "$(cat "$silent_dir/two.err")" "the watchdog ended this guest: the guest did not answer for " \
    "the second session says so too"
check_contains "$(cat "$silent_dir/two.err")" "This is not a failure of the suite" "and that it is not its suite's failure either"
check_true '[ "$took" -le 240 ]' "and the guest ends within its limit: ${took}s for a 30s limit" \
    "the guest took ${took}s to end, for a 30s limit"
check_contains "$(cat "$silent_machine/watchdog.log" 2>/dev/null)" "warning: the guest did not answer: " \
    "the watchdog warned of each missed answer before it ended the guest"
check_contains "$(silent_vm status 2>&1)" "the watchdog ended it: the guest did not answer for " \
    "status says the watchdog ended it, and why"
check_eq "$(state)" not-running "the guest is gone, so the next run boots another"
silent_vm down
check_eq "$?" 0 "down clears up after a guest the watchdog ended"
silent_vm destroy
check_eq "$?" 0 "the guest that stopped answering is destroyed"

step "watchdog: a call on /repo whose virtiofsd stops answering fails, naming the tree and the daemon (#289)"
# The oracles are the guest's own kernel and a real virtiofsd. SIGSTOP leaves the
# daemon alive and answering nothing, as a request thread that panicked or hung does
# (#274, #281). A session's call that makes file after file in /repo then waits on a
# reply that never comes, and the guest answers ssh throughout, so neither the silent
# nor the stuck limit sees it. The watchdog must end the guest within its tree limit,
# and the call must say which tree and which daemon. Each session's ssh keeps alive for
# ten minutes, so it is the watchdog that ends the call.
tree_vm() { FLTH_WATCHDOG_INTERVAL=5 FLTH_WATCHDOG_WARN_SECS=10 FLTH_WATCHDOG_TREE_SECS=30 "$VM" "$@"; }
tree_dir="$CONTENDER/tree"
mkdir -p "$tree_dir"
# Boot: the watchdog takes its tree limit from the `up` that starts it.
tree_vm destroy >/dev/null 2>&1 || true
tree_vm up
rc=$?
check_eq "$rc" 0 "a guest boots with a watchdog whose tree limit is 30s"
boot_or_stop "$rc"
tree_machine="$(tree_vm config | sed -n 's/^machine=//p')"
tree_root="$(tree_vm config | sed -n 's/^root=//p')"
rm -rf "$tree_root/tmp/flth-tree"
FLTH_TEST_SSH_ALIVE_INTERVAL=30 FLTH_TEST_SSH_ALIVE_COUNT=20 \
    perl -e 'alarm shift; exec @ARGV or exit 127' 900 "$VM" session bash -c '"$1" run "$2"' flth-tree "$VM" \
    "mkdir -p $repo_guest/tmp/flth-tree; i=0; while [ \$i -lt 4500 ]; do touch $repo_guest/tmp/flth-tree/\$i; i=\$((i + 1)); sleep 0.2; done" \
    > "$tree_dir/out" 2> "$tree_dir/err" &
tree_session=$!
# The session's run: its tree attached, its daemon on record, and files arriving.
tree_run=""
tree_vfs=""
tree_waited=0
while [ "$tree_waited" -lt 120 ]; do
    for tree_record in "$tree_machine"/attached/*; do
        case "$tree_record" in *-worktree | *.log | *.pid) continue ;; esac
        [ -f "$tree_record" ] || continue
        tree_run="${tree_record##*/}"
        tree_vfs="$(sed -n 's/^pid //p' "$tree_record" 2>/dev/null)"
    done
    [ -n "$tree_vfs" ] && [ "$(find "$tree_root/tmp/flth-tree" -type f 2>/dev/null | wc -l | tr -d ' ')" -ge 3 ] && break
    sleep 1
    tree_waited=$((tree_waited + 1))
done
check_true '[ -n "$tree_vfs" ] && kill -0 "$tree_vfs" 2>/dev/null' "the session's call makes files on /repo through its run's virtiofsd ($tree_vfs)" \
    "the session's call never made files on /repo ($(tail -n 3 "$tree_dir/err" 2>/dev/null))"
t0=$(date +%s)
[ -z "$tree_vfs" ] || kill -STOP "$tree_vfs"
# Bounded on the host: a watchdog that never ends the guest fails this step in five
# minutes, and the guest is then forced down the way the watchdog would have done it.
tree_waited=0
while [ "$tree_waited" -lt 300 ] && kill -0 "$tree_session" 2>/dev/null; do
    sleep 1
    tree_waited=$((tree_waited + 1))
done
if [ "$tree_waited" -ge 300 ]; then
    bounded 120 "$VM" watchdog-end "smoke: the watchdog did not end the guest whose virtiofsd stopped answering in 300s" >/dev/null 2>&1
    kill -TERM "$tree_session" 2>/dev/null
fi
took=$(( $(date +%s) - t0 ))
wait "$tree_session"
check_eq "$?" 75 "the call fails with the watchdog's own status"
check_contains "$(cat "$tree_dir/err")" "the watchdog ended this guest: the virtiofsd (pid $tree_vfs) serving $tree_root to run $tree_run has not answered process " \
    "naming the run's tree and its virtiofsd, and that it stopped answering"
check_contains "$(cat "$tree_dir/err")" "This is not a failure of the suite" "and saying it is not the suite's failure"
check_true '[ "$took" -le 240 ]' "and the guest ends within its limit: ${took}s for a 30s limit" \
    "the guest took ${took}s to end, for a 30s limit"
check_contains "$(cat "$tree_machine/watchdog.log" 2>/dev/null)" "warning: the virtiofsd (pid $tree_vfs)" \
    "the watchdog warned of the wait before it ended the guest"
check_contains "$(tree_vm status 2>&1)" "the watchdog ended it: the virtiofsd " "status says the watchdog ended it, and why"
check_eq "$(state)" not-running "the guest is gone, so the next run boots another"
# The daemon was told to stop with the guest; it takes the signal once it runs again.
if [ -n "$tree_vfs" ]; then
    kill -CONT "$tree_vfs" 2>/dev/null
    tree_waited=0
    while kill -0 "$tree_vfs" 2>/dev/null && [ "$tree_waited" -lt 10 ]; do sleep 1; tree_waited=$((tree_waited + 1)); done
    check_true '! kill -0 "$tree_vfs" 2>/dev/null' "and the run's virtiofsd went with the guest" "the run's virtiofsd ($tree_vfs) outlived the guest"
    kill -KILL "$tree_vfs" 2>/dev/null
fi
tree_vm down
check_eq "$?" 0 "down clears up after a guest the watchdog ended"
tree_vm destroy
check_eq "$?" 0 "the guest whose virtiofsd stopped answering is destroyed"
rm -rf "$tree_root/tmp/flth-tree"

# The kernel and run-profile steps boot Debian 12 whichever guest this run is for: the
# kernel consumer pins no guest and the profiles pin debian-12. So only the Debian 12
# run on the Debian box has them; the Pi box replaces the root disk and boot, and a
# run for another guest would only repeat them.
if [ "$SMOKE_GUEST" = debian-12 ] && [ "$SMOKE_BOX" = debian ]; then
step "kernel: a setup that installs a kernel is refused on the shared guest (#157)"
# The shared guest does not restart for one consumer's setup, so its tests would run
# on the guest's kernel while the join reported success. The oracle is the guest's
# own /boot and `uname -r`, as the refusal names them.
# Boot: the refusal is made at the setup of a boot.
kernel_vm destroy >/dev/null 2>&1 || true
t0=$(date +%s)
kernel_out="$(kernel_vm up 2>&1)"
rc=$?
echo "  (the boot and the setup took $(( $(date +%s) - t0 ))s)"
check_true '[ "$rc" -ne 0 ]' "the join of a consumer whose setup installs a kernel fails (exit $rc)" "it joined as if its kernel ran"
# Asked of that guest over its own SSH config, which the refusal does not stand in
# front of.
running_kernel="$(ssh -F "$(kernel_vm config | sed -n 's/^machine=//p')/ssh-config" \
    -o ControlPath=none -T default 'uname -r' 2>/dev/null </dev/null)"
check_true '[ -n "$running_kernel" ]' "the guest answers uname -r" "the guest did not answer uname -r"
check_contains "$kernel_out" "this shared guest runs $running_kernel" "naming the kernel the guest runs"
check_contains "$kernel_out" "setup installed kernel " "and the one the setup installed"
profile_release="$(printf '%s\n' "$kernel_out" | sed -n 's/.*setup installed kernel \([^, ]*\),.*/\1/p' | head -n 1)"
kernel_out="$(kernel_vm exec true 2>&1)"
rc=$?
check_true '[ "$rc" -ne 0 ]' "and a later call of that consumer's is refused too" "a later call ran on the wrong kernel"
check_contains "$kernel_out" "setup installed kernel " "saying why"
kernel_vm destroy
check_eq "$?" 0 "that guest is destroyed"

# shellcheck source=tests/smoke-profiles/guest.sh
. "$REPO/tests/smoke-profiles/guest.sh"

# shellcheck source=tests/smoke-profiles/concurrent.sh
. "$REPO/tests/smoke-profiles/concurrent.sh"
fi # end of debian-12 only

# shellcheck source=tests/smoke-shared/guest.sh
. "$REPO/tests/smoke-shared/guest.sh"
fi # end of part guests

trap - EXIT
rm -rf "$CONTENDER"
verdict
[ "$fails" -eq 0 ]
