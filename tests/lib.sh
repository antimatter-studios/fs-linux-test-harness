# shellcheck shell=bash
#
# tests/lib.sh — shared by the VM-free tests. Sourced.
#
# Every test works in a sandbox under mktemp and points the harness's
# cache and state there, so nothing touches the real machines.

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fails=0
passes=0

ok() { printf 'ok    %s\n' "$1"; passes=$((passes + 1)); }
bad() { printf 'FAIL  %s\n' "$1"; fails=$((fails + 1)); }

check_eq() {
    # check_eq <got> <want> <what>
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected '$2', got '$1')"; fi
}

check_contains() {
    # check_contains <haystack> <needle> <what>
    case "$1" in
        *"$2"*) ok "$3" ;;
        *) bad "$3 (output lacked '$2'; got: $1)" ;;
    esac
}

check_lacks() {
    case "$1" in
        *"$2"*) bad "$3 (output wrongly contained '$2'; got: $1)" ;;
        *) ok "$3" ;;
    esac
}

# Keep output assertions strict apart from the documented memory summary.
without_memory_report() {
    sed -E '/^flth-memory: guest_ram_mib=([0-9]+|unknown) guest_peak_mib=([0-9]+|unknown) host_peak_mib=([0-9]+|unknown)$/d' "$@"
}

require_guest_bash() {
    export FLTH_TEST_GUEST_BASH="${FLTH_TEST_GUEST_BASH:-bash}"
    if ! "$FLTH_TEST_GUEST_BASH" -c 'printf -v now "%(%s)T" -1' >/dev/null 2>&1; then
        bad "guest scripts need Bash 4.2 or newer: set FLTH_TEST_GUEST_BASH to that interpreter (macOS: brew install bash)"
        return 1
    fi
}

# require_tool <command> <what installs it> — a test that needs a tool and has
# none fails here, naming what installs it. It never skips, and it does not run
# on into "command not found", which names nothing to install (#182).
require_tool() {
    command -v "$1" >/dev/null 2>&1 && return 0
    bad "$1 is required, and there is none on PATH: $2"
    return 1
}

# require_chore — for the tests that drive a real chore. CI's unit job installs
# it; a guest has it only when a consumer's setup installs it.
require_chore() {
    require_tool chore "install a release (rust-fs-core's install-chore action does it for CI's unit job), or have the guest's setup install it"
}

# NOTHING A TEST STARTED IS LEFT WHEN IT EXITS (#302), whether it passes, fails or
# is interrupted. Stand-in suites run in process groups of their own, which no
# signal to the test reaches, and left behind they ran for days.
#
# Prints what `kill` takes: the pid of each leftover, and -<group> for each process
# group a leftover is in that is not the test's own. A leftover is a descendant of
# the test, a process whose command line holds the sandbox's name, a child of
# either, or a member of one of those groups. The test and its ancestors are
# spared, and so are their groups as a whole. `command -p`: a test's stand-in ps
# or awk answers here with nothing true.
flth_test_leftovers() {
    command -p ps -A -ww -o pid=,ppid=,pgid=,args= 2>/dev/null |
        FLTH_REAP_SELF="$$" FLTH_REAP_MARK="${FLTH_SANDBOX_MARK:-}" command -p awk '
        {
            parent[$1] = $2
            group[$1] = $3
            line = $0
            sub(/^ *[0-9]+ +[0-9]+ +[0-9]+ +/, "", line)
            # An empty name is in every line: nothing is marked without one.
            if (ENVIRON["FLTH_REAP_MARK"] != "" && index(line, ENVIRON["FLTH_REAP_MARK"])) marked[$1] = 1
        }
        END {
            self = ENVIRON["FLTH_REAP_SELF"]
            for (p = self; (p in parent) && !(p in spared); p = parent[p]) {
                spared[p] = 1
                own[group[p]] = 1
            }
            do {
                grew = 0
                for (p in parent) {
                    if ((p in left) || (p in spared) || p + 0 <= 1) continue
                    if ((p in marked) || parent[p] == self || (parent[p] in left) || (group[p] in groups)) {
                        left[p] = 1
                        grew = 1
                        if (group[p] + 0 > 1 && !(group[p] in own)) groups[group[p]] = 1
                    }
                }
            } while (grew)
            for (p in left) print p
            for (g in groups) print "-" g
        }'
}

# KILL, since the test is over and some stand-ins ignore TERM. Twice, for what was
# forked while the first list was being made.
flth_reap() {
    local target
    set +m
    for _ in 1 2; do
        for target in $(flth_test_leftovers); do
            kill -KILL -- "$target" 2>/dev/null
        done
    done
}

# at_exit <command> — run it as the test exits, before its processes are stopped
# and its sandbox is removed. A test with something of its own to clean up adds it
# here: an EXIT trap of its own would replace the one that does both.
at_exit() {
    FLTH_AT_EXIT="$FLTH_AT_EXIT$1
"
}

# shellcheck disable=SC2329  # the trap new_sandbox sets calls it
flth_test_exit() {
    # A second signal must not cut the cleanup short.
    trap '' HUP INT TERM
    eval "$FLTH_AT_EXIT"
    flth_reap
    rm -rf "$FLTH_SANDBOX_DIR"
}

new_sandbox() {
    SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/flth.XXXXXX")" || exit 1
    FLTH_SANDBOX_DIR="$SANDBOX"
    FLTH_SANDBOX_MARK="${SANDBOX##*/}"
    FLTH_AT_EXIT=""
    trap flth_test_exit EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # A stand-in outside every process group asks whether this test is still alive,
    # which no way of ending the test can leave answering yes.
    export FLTH_TEST_PID=$$
    export FLTH_CACHE_DIR="$SANDBOX/cache"
    # Spotlight never looks inside a directory named *.noindex. Elsewhere under an
    # indexed TMPDIR it opens a new file for a moment, and the QEMU artifact helper
    # keeps a file another process has open, so it kept a fixture by chance (#129).
    export FLTH_STATE_DIR="$SANDBOX/state.noindex"
    unset FLTH_CONFIG
    # What a guest or a person's shell leaves set, which sends a test somewhere else.
    unset FLTH_GUEST FLTH_SHARED_ROOT FLTH_SHARED_MEMORY FLTH_SHARED_CPUS FLTH_SHARED_DISK FLTH_SHARED_DEADLINE
    unset FLTH_HOST_MEMORY_LIMIT_MIB FLTH_TCG_TB_SIZE_MIB FLTH_ACCELERATOR
    unset FLTH_VM_MEM FLTH_GUEST_MEM FLTH_VM_TB_MIB
    unset FLTH_PROFILE FLTH_PROFILE_DIR FLTH_VM_PROFILE FLTH_VM_PROFILE_DIR
    unset FLTH_RESOURCE_PROFILE FLTH_BUILD_JOBS CARGO_BUILD_JOBS RUST_TEST_THREADS FLTH_SHARED_SLOTS
    # Keep sandbox boots within the CI admission budget on every host.
    export FLTH_RESOURCE_PROFILE=low
    # A test that means to have a watchdog asks for one (tests/guest-watchdog.sh).
    export FLTH_WATCHDOG=off
    # A test that drives the real engine attaches a run's tree through these: a
    # virtiofsd that only holds its socket, and a QMP that tracks devices (#222). A
    # stand-in QEMU starts the server: `"$FLTH_TEST_QMP_START" <its pid>`.
    export FLTH_VIRTIOFSD="$REPO/tests/stubs/virtiofsd"
    export FLTH_TEST_QMP_START="$REPO/tests/stubs/start-qmp"
    export FLTH_TEST_MEMINFO="$SANDBOX/meminfo"
    printf 'MemAvailable:   67108864 kB\n' > "$FLTH_TEST_MEMINFO"
    mkdir -p "$SANDBOX/memory-bin"
    cat > "$SANDBOX/memory-bin/awk" <<'STUB'
#!/bin/sh
if [ "$#" = 2 ] && [ "$2" = /proc/meminfo ]; then
    exec /usr/bin/awk "$1" "$FLTH_TEST_MEMINFO"
fi
exec /usr/bin/awk "$@"
STUB
    cat > "$SANDBOX/memory-bin/vm_stat" <<'STUB'
#!/bin/sh
printf '%s\n' 'Mach Virtual Memory Statistics: (page size of 16384 bytes)' 'Pages free: 4194304.' 'Pages inactive: 0.' 'Pages speculative: 0.'
STUB
    chmod +x "$SANDBOX/memory-bin/awk" "$SANDBOX/memory-bin/vm_stat"
    export PATH="$SANDBOX/memory-bin:$PATH"
}

# make_consumer <dir> <name> [extra toml...] — a consumer repository with
# a config and a setup script.
make_consumer() {
    local dir="$1" name="$2"
    shift 2
    mkdir -p "$dir"
    {
        printf '[project]\nname = "%s"\n\n[setup]\nscript = "setup.sh"\n' "$name"
        local line
        for line in "$@"; do printf '%s\n' "$line"; done
    } > "$dir/fs-linux-test-harness.toml"
    printf '#!/usr/bin/env bash\necho "setup ran for $FLTH_PROJECT" >> "${SETUP_LOG:-/dev/null}"\n' > "$dir/setup.sh"
}

# A copy of the harness whose engine is tests/stubs/engine.sh, so the
# orchestration can be driven through every engine answer — including
# the ones a real VM will not produce on demand. `sleep` is stubbed on
# PATH so retry and wait loops cost nothing.
make_stub_harness() {
    require_guest_bash || exit 1
    STUB_HARNESS="$SANDBOX/harness"
    mkdir -p "$STUB_HARNESS"
    cp -R "$REPO/scripts" "$STUB_HARNESS/"
    cp "$REPO/tests/stubs/engine.sh" "$STUB_HARNESS/scripts/lib/engine.sh"
    # The stub's sleep does not wait. Keep the sampler from spinning on the
    # real host and logging calls into fixtures for guest mount operations.
    printf '#!/bin/sh\nif [ "$1" = stop ]; then echo 128; fi\n' > "$STUB_HARNESS/scripts/lib/guest-memory.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_HARNESS/scripts/host-tools.sh"
    chmod +x "$STUB_HARNESS/scripts/host-tools.sh"
    export FLTH_TEST_STUB="$SANDBOX/stub"
    mkdir -p "$FLTH_TEST_STUB/bin"
    printf '#!/bin/sh\nexit 0\n' > "$FLTH_TEST_STUB/bin/sleep"
    printf '#!/bin/sh\necho "shutdown $*" >> "%s/calls"\nexit 0\n' "$FLTH_TEST_STUB" > "$FLTH_TEST_STUB/bin/shutdown"
    make_stub_guest_tools
    # A provisioning boot's script is `sync`, and here it runs on this machine (#191).
    printf '#!/bin/sh\necho sync >> "%s/calls"\nexit 0\n' "$FLTH_TEST_STUB" > "$FLTH_TEST_STUB/bin/sync"
    chmod +x "$FLTH_TEST_STUB/bin/"*
    echo absent > "$FLTH_TEST_STUB/state"
    : > "$FLTH_TEST_STUB/calls"
    export PATH="$FLTH_TEST_STUB/bin:$PATH"
}

# What scripts/lib/guest-run.sh calls on a shared guest. The stub engine runs it on
# this host, so nothing here may touch this host's mounts. Each one logs its call.
# `nsenter` runs what it is given in this host's namespace, except that it answers
# `readlink` with a namespace named for the run, which tests/shared-guest-run.sh
# gives its stand-in processes under guest-proc.
make_stub_guest_tools() {
    local tool
    for tool in mount umount mountpoint systemctl flock losetup tar; do
        printf '#!/bin/sh\necho "%s $*" >> "%s/guest-tools"\n' "$tool" "$FLTH_TEST_STUB" > "$FLTH_TEST_STUB/bin/$tool"
    done
    printf 'exit 1\n' >> "$FLTH_TEST_STUB/bin/mountpoint"
    printf 'cat "%s/losetup_list" 2>/dev/null\nexit 0\n' "$FLTH_TEST_STUB" >> "$FLTH_TEST_STUB/bin/losetup"
    cat > "$FLTH_TEST_STUB/bin/unshare" <<STUB
#!/bin/sh
echo "unshare \$*" >> "$FLTH_TEST_STUB/guest-tools"
case "\$1" in --mount=*) : > "\${1#--mount=}" ;; esac
shift 3
exec "\$@"
STUB
    cat > "$FLTH_TEST_STUB/bin/nsenter" <<STUB
#!/bin/sh
echo "nsenter \$*" >> "$FLTH_TEST_STUB/guest-tools"
ns="\${1#--mount=}"
while [ "\$1" != -- ]; do shift; done
shift
if [ "\$1" = readlink ]; then
    echo "mnt:[\${ns##*/}]"
    exit 0
fi
exec "\$@"
STUB
}

stub_calls() { cat "$FLTH_TEST_STUB/calls"; }
stub_reset_calls() { : > "$FLTH_TEST_STUB/calls"; }
stub_state() { printf '%s\n' "$1" > "$FLTH_TEST_STUB/state"; }

# A bound on a session that would otherwise hold the suite: after <seconds> it
# writes <file> and KILLs process group <group>. It sets WATCHDOG.
#
# ONLY A WAIT THAT RAN OUT DOES ANYTHING. A KILL to this group can reach the sleep
# first, and the shell then wakes before its own KILL arrives and runs what comes
# next (#158). Real sleep: a stub on PATH would fire this at once.
start_watchdog() {
    set -m
    (
        command -p sleep "$1" && {
            echo timeout > "$2"
            kill -KILL -- "-$3" 2>/dev/null
        }
    ) > /dev/null 2>&1 &
    WATCHDOG=$!
    set +m
}

stop_watchdog() {
    kill -KILL -- "-$WATCHDOG" 2>/dev/null
    wait "$WATCHDOG" 2>/dev/null
}

# Starts a command with INT and QUIT at their defaults. A test run as a background
# job with job control off inherits both ignored, Bash cannot trap or reset a signal
# ignored on entry, and a run of what it starts then never sees the INT it is sent.
# It execs, so the job's pid is the command's.
# shellcheck disable=SC2034  # read by the tests that source this
DEFAULT_INT=(perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or exit 127')

# Bounded, so a suite the watchdog fails to stop fails this and does not hang it.
# Leaves SUITE_STATUS, and SUITE_TOOK in seconds, and SUITE_TIMES for
# check_suite_within. MACHINE is the suite's machine directory.
#
# Each look writes a file, so a disk that stands still shows as a pause between two
# looks, as a runner that stands still does. A step of the harness's that waits does
# not: the looks go on through it.
# shellcheck disable=SC2034  # SUITE_STATUS is read by the tests that source this
wait_for_suite() {
    local pid="$1" n=0 began=$SECONDS look=$SECONDS pause=0 paused_at=0
    : > "$SANDBOX/suite-began"
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 300 ]; do
        /bin/sleep 0.1
        n=$((n + 1))
        echo "$n" > "$SANDBOX/suite-look"
        if [ $((SECONDS - look)) -gt "$pause" ]; then
            pause=$((SECONDS - look))
            paused_at=$((look - began))
        fi
        look=$SECONDS
    done
    SUITE_TOOK=$((SECONDS - began))
    : > "$SANDBOX/suite-ended"
    SUITE_TIMES="$(suite_steps)
longest pause between two looks: ${pause}s, ${paused_at}s into the wait, of $n looks 0.1s apart"
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL -- "-$pid" 2>/dev/null
        { wait "$pid"; } 2>/dev/null
        SUITE_STATUS=stuck
        return 0
    fi
    { wait "$pid"; } 2>/dev/null
    SUITE_STATUS=$?
}

# The time of each step from the wait's start to the suite's end, from when the
# harness last wrote what marks the step's end: the watchdog's record, the stub's
# state, the reasons told to sessions (the session takes its own as its command has
# ended), and the list of sessions. A step whose mark is older than the wait did not
# happen, and its time is in the next one's.
suite_steps() {
    # shellcheck disable=SC2016  # the $ are Perl's
    perl -MTime::HiRes=stat -e '
        my $last = (stat shift)[9];
        while (my ($step, $mark) = splice @ARGV, 0, 2) {
            my $at = (stat $mark)[9];
            if (!defined $at || $at < $last) { print "$step: not seen\n"; next }
            printf "%s: %.1fs\n", $step, $at - $last;
            $last = $at;
        }' "$SANDBOX/suite-began" \
        "until the watchdog decided" "$MACHINE/watchdog-ended" \
        "ending the guest" "$FLTH_TEST_STUB/state" \
        "stopping the suite's command" "$MACHINE/watchdog-told" \
        "ending the session" "$MACHINE/sessions" \
        "cleaning up its run" "$SANDBOX/suite-ended"
}

# check_suite_within <seconds> <what> <the suite's output>: the suite wait_for_suite
# last waited for ended within its bound. One that did not says where the time went:
# a total cannot tell a stalled runner from a stop that used up its waits (#444).
check_suite_within() {
    local before="$fails"
    check_eq "$([ "$SUITE_TOOK" -le "$1" ] && echo bounded)" bounded "$2"
    [ "$fails" != "$before" ] || return 0
    {
        echo "where the ${SUITE_TOOK}s went:"
        printf '%s\n' "$SUITE_TIMES"
        echo "the watchdog's log:"
        cat "$MACHINE/watchdog.log"
        echo "the suite's output:"
        cat "$3"
    } 2>&1 | sed 's/^/      /'
}

finish() {
    local name="$1"
    if [ "$fails" -eq 0 ]; then
        echo "PASS  $name ($passes checks)"
        exit 0
    fi
    echo "FAIL  $name: $fails of $((passes + fails)) checks failed" >&2
    exit 1
}

# run_suites <jobs> <file...> — run each file with bash, <jobs> at a time, and print
# each one's output whole, under `== <file>`, in the order given, as soon as it and
# every file before it have finished. Status 1 when any failed (#215). Bash 3.2: no
# `wait -n`, so finished files are found with kill -0, five times a second.
run_suites() {
    local jobs="$1" dir n next=0 shown=0 running=0 failed=0 i
    shift
    local -a files=("$@") pids=() done_=()
    n=${#files[@]}
    [ "$n" -gt 0 ] || return 0
    case "$jobs" in '' | *[!0-9]* | 0) jobs=1 ;; esac
    dir="$(mktemp -d "${TMPDIR:-/tmp}/flth-suites.XXXXXX")" || return 1
    while [ "$shown" -lt "$n" ]; do
        while [ "$next" -lt "$n" ] && [ "$running" -lt "$jobs" ]; do
            ( bash "${files[$next]}" > "$dir/$next.log" 2>&1; echo "$?" > "$dir/$next.rc" ) &
            pids[next]=$!
            done_[next]=0
            next=$((next + 1))
            running=$((running + 1))
        done
        for ((i = shown; i < next; i++)); do
            if [ "${done_[i]}" = 0 ] && ! kill -0 "${pids[i]}" 2>/dev/null; then
                wait "${pids[i]}" 2>/dev/null
                done_[i]=1
                running=$((running - 1))
            fi
        done
        while [ "$shown" -lt "$next" ] && [ "${done_[shown]}" = 1 ]; do
            printf '\n== %s\n' "${files[shown]}"
            cat "$dir/$shown.log"
            rc="$(cat "$dir/$shown.rc" 2>/dev/null)"
            if [ "$rc" != 0 ]; then
                # A FAILING SUITE IS NAMED. Its own log ends in whatever it
                # printed, and a suite that prints nothing -- or one killed
                # before its verdict -- left no trace of which file took the
                # run down: macOS's unit job failed with `check: FAILED` and
                # not one word about which of the 107 suites it was.
                printf '\nFAILED %s (exit %s)\n' "${files[shown]}" "${rc:-no status}"
                failed=1
            fi
            shown=$((shown + 1))
        done
        [ "$shown" -ge "$n" ] || command -p sleep 0.2
    done
    rm -rf "$dir"
    return "$failed"
}
