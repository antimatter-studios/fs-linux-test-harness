#!/usr/bin/env bash
#
# A signalled session or `up` whose command left a member of its process group dead
# and not reaped (#444). The dead member is a zombie until its parent reaps it, and
# where that parent is a container's init that reaps nothing, it stays one. It runs
# nothing and holds nothing, yet `kill -0` finds its group, so the escalation counted
# it as a survivor and used up its five seconds before the KILL that ends nothing.
#
# The zombie here is made without such an init: its parent stands outside the group
# and does not wait for it, which leaves the same process table on Linux and macOS.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
C="$SANDBOX/consumer"
make_consumer "$C" unreaped

# leave_member <ready file>: puts a process in the caller's group whose parent is
# outside the group and never reaps it. Both end by themselves after 60 seconds (#302).
cat > "$SANDBOX/leave-member.pl" <<'MEMBER'
use strict;
my ($ready) = @ARGV;
my $group = getpgrp;
if (!fork) {
    setpgrp(0, 0);
    open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null";
    my $member = fork;
    if (!$member) {
        $SIG{TERM} = "DEFAULT";
        setpgrp(0, $group) or exit 1;
        open my $file, ">", $ready or exit 1;
        print {$file} "$$\n";
        close $file;
        sleep 60;
        exit 0;
    }
    sleep 60;
    exit 0;
}
MEMBER

state_of() { ps -o stat= -p "$1" 2>/dev/null | tr -d ' '; }

# The escalation is 50 ticks of 0.1 seconds, so a limit in seconds would fail a slow
# machine that is on schedule. This counts the same ticks beside it, as
# tests/session-signals.sh does: there, at load 420, an escalation that ran to its
# KILL ended at tick 48 to 50, and one with nothing to wait for by tick 3.
PROMPT_TICKS=25
check_prompt() {
    # check_prompt <label> <pid> <member's ready file>
    local label="$1" pid="$2" ready="$3" ticks=0 member=""
    while [ ! -s "$ready" ] && [ "$ticks" -lt 600 ]; do
        /bin/sleep 0.1
        ticks=$((ticks + 1))
    done
    member="$(cat "$ready" 2>/dev/null)"
    [ -n "$member" ] || bad "$label: the group's member never started"
    kill -TERM "$pid"
    ticks=0
    while kill -0 "$pid" 2>/dev/null && [ "$ticks" -lt 300 ]; do
        /bin/sleep 0.1
        ticks=$((ticks + 1))
    done
    # Read before the wait: this is what the case is about, not a member that lived.
    case "$(state_of "${member:-0}")" in
        Z*) ok "$label: the member is dead and not reaped" ;;
        *) bad "$label: the member is not a zombie, so this proves nothing (state '$(state_of "${member:-0}")')" ;;
    esac
    kill -KILL "$pid" 2>/dev/null
    { wait "$pid"; } 2>/dev/null
    check_eq "$?" 143 "$label: it ends with the signal's status"
    if [ "$ticks" -le "$PROMPT_TICKS" ]; then
        ok "$label: it does not wait for the dead member (tick $ticks)"
    else
        bad "$label: it waited for the dead member until tick $ticks, and $PROMPT_TICKS is prompt"
    fi
}

# --- a session's command --------------------------------------------------------------

(cd "$C" && exec "$VM" session bash -c 'perl "$1" "$2"; for _ in {1..600}; do /bin/sleep 0.1; done' \
    flth-test "$SANDBOX/leave-member.pl" "$SANDBOX/session.ready") > "$SANDBOX/session.out" 2>&1 &
check_prompt "a session" "$!" "$SANDBOX/session.ready"

# --- a boot -----------------------------------------------------------------------------

# The boot stands still with the member in its group.
cat >> "$STUB_HARNESS/scripts/lib/engine.sh" <<'ENGINE'
stub_gate() {
    [ "$1" = gate_up ] || return 0
    perl "$FLTH_TEST_MEMBER" "$FLTH_TEST_READY"
    for _ in {1..600}; do /bin/sleep 0.1; done
}
ENGINE
export FLTH_TEST_MEMBER="$SANDBOX/leave-member.pl" FLTH_TEST_READY="$SANDBOX/up.ready"
(cd "$C" && exec "$VM" up) > "$SANDBOX/up.out" 2>&1 &
check_prompt "an up" "$!" "$SANDBOX/up.ready"

finish unreaped-member
