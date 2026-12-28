# shellcheck shell=bash
#
# lib/common.sh — where things live, for every script in the harness.
#
# Sourced, never executed. Loading a consumer is separate from sourcing
# this file so that a command which needs no consumer (the usage text)
# never fails for want of one.

FLTH_HARNESS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"

# shellcheck source=scripts/lib/config.sh
. "$FLTH_HARNESS/scripts/lib/config.sh"
# shellcheck source=scripts/lib/engine.sh
. "$FLTH_HARNESS/scripts/lib/engine.sh"
# shellcheck source=scripts/lib/profile.sh
. "$FLTH_HARNESS/scripts/lib/profile.sh"
# shellcheck source=scripts/lib/qemu-memory.sh
. "$FLTH_HARNESS/scripts/lib/qemu-memory.sh"

# Machines, their disks and the firmware links are CACHE: regenerable,
# large, and nothing a repository should carry. Sockets and temporary state
# are STATE: small, and on a path short enough for a socket, outside every
# repository.
FLTH_CACHE_DIR="${FLTH_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/fs-linux-test-harness}"
FLTH_STATE_DIR="${FLTH_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/fs-linux-test-harness}"

# A run's virtiofsd as a person is told of it (#289): its pid when the engine knows it,
# and the host tree it serves. Asked before its device goes, which forgets both.
flth_tree_daemon() {
    local pid tree
    pid="$(engine_tree_record "$1" pid || true)"
    tree="$(engine_tree_record "$1" tree || true)"
    printf 'the virtiofsd%s serving %s to run %s\n' "${pid:+ (pid $pid)}" "${tree:-its tree}" "$1"
}

flth_die() {
    echo "fs-linux-test-harness: $*" >&2
    exit 1
}

# Find and load the consumer, then derive every path from it.
#
#   FLTH_CONFIG       absolute path of the consumer's config
#   FLTH_ROOT         the consumer repository
#   FLTH_SHARE_HOST   the shared directory, host side
#   FLTH_MACHINE_DIR  the shared guest's machine: engine state, hold
#                     marker, setup stamps
#   FLTH_HOLD         the hold marker
#
# The machine directory is keyed by the resolved run profile, or by the
# guest release for consumers using its default kernel (flth_shared_load).
# shellcheck disable=SC2034  # read by the scripts that source this
flth_load() {
    FLTH_CONFIG="$(flth_find_config)" || return 1
    export FLTH_CONFIG
    flth_resource_profile_load || return 1
    flth_config_load "$FLTH_CONFIG" || return 1
    flth_profile_load || return 1
    FLTH_SHARE_HOST="$FLTH_ROOT/$CFG_share_dir"
    flth_shared_load || return 1
    FLTH_MACHINE_DIR="$FLTH_CACHE_DIR/machines/$FLTH_MACHINE_NAME"
    FLTH_HOLD="$FLTH_MACHINE_DIR/keep-running"
}

# Resource profiles are host-wide defaults for the shared guest's memory and
# CPUs and for guest build jobs. Explicit FLTH_SHARED_* and FLTH_BUILD_JOBS
# values override them; unset selects from the host running the harness, not
# the guest being booted. A profile never sets FLTH_SHARED_SLOTS: a worktree's
# standing run holds a slot for the life of the guest, so `up` and a session
# already need two, and a root port costs little (#264).
# flth_detect_resource_profile <uname -s> <GITHUB_ACTIONS> [<device-tree model>]
flth_detect_resource_profile() {
    local host="$1" github_actions="$2" model="${3:-}"
    [ "$github_actions" != true ] || { printf '%s\n' low; return; }
    case "$host" in
        Darwin) printf '%s\n' high ;;
        Linux)
            if [ -z "$model" ] && [ -r /proc/device-tree/model ]; then
                model="$(tr -d '\000' < /proc/device-tree/model 2>/dev/null || true)"
            fi
            case "$model" in
                *Raspberry*Pi*) printf '%s\n' medium ;;
                *) printf '%s\n' low ;;
            esac
            ;;
        *) printf '%s\n' low ;;
    esac
}

flth_resource_profile_load() {
    if [ "${FLTH_PROFILE+x}" = x ]; then
        flth_config_error "FLTH_PROFILE was removed; use FLTH_VM_PROFILE"
        return 1
    fi
    if [ "${FLTH_PROFILE_DIR+x}" = x ]; then
        flth_config_error "FLTH_PROFILE_DIR was removed; use FLTH_VM_PROFILE_DIR"
        return 1
    fi
    FLTH_RESOURCE_PROFILE_NAME="${FLTH_RESOURCE_PROFILE:-}"
    [ -n "$FLTH_RESOURCE_PROFILE_NAME" ] || FLTH_RESOURCE_PROFILE_NAME="$(flth_detect_resource_profile "$(uname -s)" "${GITHUB_ACTIONS:-}")"
    case "$FLTH_RESOURCE_PROFILE_NAME" in
        high)
            FLTH_BUILD_JOBS_DEFAULT=8
            FLTH_TEST_JOBS_DEFAULT=8
            FLTH_SHARED_MEMORY_DEFAULT=8G
            FLTH_SHARED_CPUS_DEFAULT=8
            ;;
        medium)
            FLTH_BUILD_JOBS_DEFAULT=2
            FLTH_TEST_JOBS_DEFAULT=2
            FLTH_SHARED_MEMORY_DEFAULT=4G
            FLTH_SHARED_CPUS_DEFAULT=2
            ;;
        low)
            FLTH_BUILD_JOBS_DEFAULT=1
            FLTH_TEST_JOBS_DEFAULT=1
            FLTH_SHARED_MEMORY_DEFAULT=2G
            FLTH_SHARED_CPUS_DEFAULT=2
            ;;
        *)
            flth_config_error "FLTH_RESOURCE_PROFILE must be high, medium or low, got '$FLTH_RESOURCE_PROFILE_NAME'"
            return 1
            ;;
    esac
    FLTH_SHARED_DISK_DEFAULT=64G
}

flth_test_jobs_resolve() {
    flth_resource_profile_load || return 1
    local jobs="${FLTH_TEST_JOBS:-$FLTH_TEST_JOBS_DEFAULT}"
    [[ "$jobs" =~ ^[1-9][0-9]{0,5}$ ]] || {
        flth_config_error "FLTH_TEST_JOBS must be a positive integer of at most six digits, got '$jobs'"
        return 1
    }
    printf '%s\n' "$jobs"
}

# THE SHARED GUEST (#153, #220, #222). Suites with the same run environment use
# one guest. The machine is therefore nobody's: it is named for its profile (or
# its default guest release), and what a
# consumer's [vm] section says about memory, CPUs, disk, the SSH port and the
# deadline is not read. A host with other needs says so here.
FLTH_SHARED_SSH_PORT=50200
FLTH_SHARED_DEADLINE_MINUTES=480

# THE GUEST SEES NO HOST DIRECTORY OF ITS OWN (#222). Each run attaches its own
# tree to the running guest (lib/engine.sh, engine_attach_tree), so a tree anywhere
# on the host can be tested, and there is no root to set or derive.

# THE GUEST'S ARCHITECTURE: the host's, unless FLTH_GUEST_ARCH names another.
# Under TCG (FLTH_ACCELERATOR=tcg) any supported host emulates either one, which
# is how a runner without KVM tests a build for the other architecture. With a
# hardware accelerator the guest is always the host's.
flth_guest_arch() {
    local host
    host="$(uname -m)"
    case "$host" in arm64) host=aarch64 ;; esac
    case "${FLTH_GUEST_ARCH:-$host}" in
        "$host") printf '%s\n' "$host" ;;
        x86_64 | aarch64)
            if [ "${FLTH_ACCELERATOR:-}" = tcg ]; then
                printf '%s\n' "$FLTH_GUEST_ARCH"
            else
                echo "vm: FLTH_GUEST_ARCH=$FLTH_GUEST_ARCH on this $(uname -s) $host host needs FLTH_ACCELERATOR=tcg." >&2
                return 1
            fi ;;
        *) echo "vm: FLTH_GUEST_ARCH must be x86_64 or aarch64, got ${FLTH_GUEST_ARCH}." >&2; return 1 ;;
    esac
}

# THE GUEST'S BOX: rpi for the Mac's own box, which only an Apple Silicon host
# boots under HVF, and debian for the Debian cloud box every other guest boots,
# TCG on a Mac included. FLTH_GUEST_BOX selects either box explicitly, which
# is how a Linux arm64 CI runner boots the Pi box under TCG (#355). What differs
# between them is the box's, not the host's: the guest user's id, how a slot is
# powered off.
flth_guest_box() {
    case "${FLTH_GUEST_BOX:-}" in
        debian | rpi) printf '%s\n' "$FLTH_GUEST_BOX"; return 0 ;;
        '') ;;
        *)
            echo "vm: FLTH_GUEST_BOX must be debian or rpi, got '$FLTH_GUEST_BOX'." >&2
            return 1
            ;;
    esac
    if [ "$(uname -s)" = Darwin ] && [ "${FLTH_ACCELERATOR:-}" != tcg ]; then
        printf 'rpi\n'
    else
        printf 'debian\n'
    fi
}

# shellcheck disable=SC2034  # read by the scripts that source this
flth_shared_load() {
    # Where the /cache a consumer asks for is: a directory of the guest's in a run,
    # not a disk of the machine's.
    FLTH_SHARED_CACHE="$CFG_cache_size"
    CFG_cache_size=""
    if [ -n "$FLTH_PROFILE_ID" ]; then
        FLTH_MACHINE_NAME="shared-$CFG_vm_guest-p${FLTH_PROFILE_ID:0:20}"
    else
        # Older harnesses discard the SSH key in shared-<guest> before
        # every boot. A disk-backed /tmp is prepared persistently, so
        # its disk and the matching host key need a separate identity.
        FLTH_MACHINE_NAME="shared-$CFG_vm_guest-disk-tmp"
    fi
    # An explicit TCG run must never join an already running KVM guest.
    if [ "${FLTH_ACCELERATOR:-}" = tcg ]; then
        FLTH_MACHINE_NAME="$FLTH_MACHINE_NAME-tcg"
    fi
    # A guest of another architecture is another machine. One of the host's own
    # is the same machine, whether FLTH_GUEST_ARCH names it or is unset: it is
    # exported below, so every script this one starts sees it set, and a name
    # that changed with it would be another machine's halfway through a boot.
    local guest_arch host_arch
    guest_arch="$(flth_guest_arch)" || return
    host_arch="$(uname -m)"
    case "$host_arch" in arm64) host_arch=aarch64 ;; esac
    # The name is the guest's hostname too, which takes no underscore: x86-64.
    [ "$guest_arch" = "$host_arch" ] || FLTH_MACHINE_NAME="$FLTH_MACHINE_NAME-${guest_arch//_/-}"
    export FLTH_GUEST_ARCH="$guest_arch"
    CFG_vm_memory="${FLTH_SHARED_MEMORY:-$FLTH_SHARED_MEMORY_DEFAULT}"
    flth_resolve_vm_memory || return
    CFG_vm_cpus="${FLTH_SHARED_CPUS:-$FLTH_SHARED_CPUS_DEFAULT}"
    CFG_vm_disk="${FLTH_SHARED_DISK:-$FLTH_SHARED_DISK_DEFAULT}"
    CFG_vm_ssh_port="$FLTH_SHARED_SSH_PORT"
    CFG_vm_deadline_minutes="${FLTH_SHARED_DEADLINE:-$FLTH_SHARED_DEADLINE_MINUTES}"
    case "$CFG_vm_deadline_minutes" in
        '' | *[!0-9]*)
            flth_config_error "FLTH_SHARED_DEADLINE must be a whole number of minutes, got $CFG_vm_deadline_minutes"
            return 1 ;;
    esac
    case "${FLTH_SHARED_SLOTS:-32}" in
        [1-9] | [1-5][0-9] | 6[0-4]) ;;
        *)
            flth_config_error "FLTH_SHARED_SLOTS must be a whole number from 1 to 64, got $FLTH_SHARED_SLOTS"
            return 1 ;;
    esac
    flth_config_validate "$FLTH_CONFIG"
}

# The guest path of the shared directory. Fixed, not configurable: every
# consumer script and every `put` answer is written against it.
FLTH_SHARE_GUEST="/share"

# The guest path of the CONSUMER REPOSITORY itself, mounted read-write on
# every boot. Fixed for the same reason as the share: a consumer's guest
# command (`vm.sh guest-test`) names paths inside it, and a path that
# moved with configuration would be a path every consumer has to compute.
#
# It is what makes a suite runnable IN the guest: the sources are there,
# so a host that is not Linux — or has none of the tooling — still runs
# the same tests against the same tree.
# shellcheck disable=SC2034  # read by vm.sh
FLTH_REPO_GUEST="/repo"

# The guest path of a consumer's DECLARED CACHE ([cache] size), mounted on
# every boot of a consumer that declares one and absent otherwise. Fixed
# for the same reason as the share: a consumer's suite points its build
# state there by name.
#
# It is the one place a run's writes outlive the boot that made them.
# Everything else a disposable boot writes is thrown away when it stops
# (lib/engine.sh, engine_up); this is a disk of its own, outside that
# overlay, so a build directory or package cache kept here is
# incremental from one run to the next. The harness provides the place
# and knows nothing about what is kept in it.
# shellcheck disable=SC2034  # read by vm.sh
FLTH_CACHE_GUEST="/cache"

# Eight hex characters of a string, for names that must be short.
flth_hash8() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$1" | sha256sum | cut -c1-8
    else
        printf '%s' "$1" | shasum -a 256 | cut -c1-8
    fi
}

# shellcheck disable=SC2034  # read by vm.sh
# Marks the guest as deliberately kept up. On tmpfs, so it lasts exactly
# as long as the boot it was granted on.
FLTH_GUEST_HOLD_MARKER="/run/fs-linux-test-harness-held"

# shellcheck disable=SC2034  # read by vm.sh
# When a call last re-armed the guest's poweroff deadline, in epoch
# seconds. On tmpfs with the hold marker, for the same reason.
FLTH_GUEST_REARM_STAMP="/run/fs-linux-test-harness-rearmed"

# shellcheck disable=SC2034  # read by vm.sh
# Where lib/guest-run.sh goes on a shared guest, for the length of a boot.
FLTH_GUEST_RUNS="/run/fs-linux-test-harness-runs"

# flth_run_holding_stdin <text> <command...>
#
# Run a command whose stdin is <text> and then stays open for as long as this
# process lives, with no end-of-file while it does. The write end is held by this
# process alone, not by the command or by a helper, so the kernel closes it however
# this process ends, KILL included, and the command then reads end-of-file. A
# signal needs no trap here and leaves nothing behind on the host.
#
# A FIFO because Bash 3.2 has no other way to hold one end of a pipe while the
# command's status stays readable. It is unlinked as soon as both ends are open.
# The text is written in the background: it can be longer than a pipe holds.
flth_run_holding_stdin() {
    local text="$1" fifo rc=0 writer
    shift
    fifo="$FLTH_MACHINE_DIR/held-stdin.$$.$RANDOM"
    mkfifo "$fifo" || return 1
    exec 8<> "$fifo"
    exec 7< "$fifo"
    rm -f "$fifo"
    ( printf '%s\n' "$text" >&8 ) 7<&- &
    writer=$!
    "$@" <&7 7<&- 8>&- || rc=$?
    exec 7<&- 8>&-
    wait "$writer" 2>/dev/null || true
    return "$rc"
}
