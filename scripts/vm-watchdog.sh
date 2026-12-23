#!/usr/bin/env bash
#
# vm-watchdog.sh — one watchdog on the host for a running guest (#190). vm.sh starts
# it with the guest, in a session of its own, and it ends when the guest does.
#
# The guest's own deadline powers off a guest with nothing asking anything of it, and
# it covers neither a guest that is busy and stuck nor one that has stopped answering.
# SIGKILL cannot clear a process in uninterruptible sleep, and only a reboot can.
#
# Every FLTH_WATCHDOG_INTERVAL seconds it asks the guest for vagrant/guest/watchdog-probe.sh.
# It writes what it sees to watchdog.log in the machine directory, and the last of it
# to watchdog.last, which `vm.sh status` shows.
#
# - A warning names the process, and its suite, and stops nothing. So does what the
#   kernel says on the console: an oops, a soft lockup, a hung task, an RCU stall, a
#   panic, and a change in its taint.
# - A guest that has not answered for FLTH_WATCHDOG_SILENT_SECS, or a process stuck for
#   FLTH_WATCHDOG_STUCK_SECS, ends the guest, whoever is using it: a stuck kernel
#   affects them all. A held guest belongs to the person holding it, so there it only
#   says what it would have done.
# - So does a run's virtiofsd that has gone, or has not answered a request for
#   FLTH_WATCHDOG_TREE_SECS, while a process in that run waits on it (#289). The guest
#   answers and the process may not be in uninterruptible sleep, so neither limit
#   above sees it, and the call waited for as long as whatever ran it allowed.
#
# STUCK IS NOT THE SAME AS SLEEPING. A process doing heavy I/O is in uninterruptible
# sleep at nearly every look, for hours. So a process counts as stuck only while
# neither its time on the CPU nor its bytes read and written have moved between looks.
#
# SEVERAL MISSED ANSWERS ARE NEEDED. A loaded host can take longer than one check's
# bound, and a host that was asleep has a long silence and no missed checks.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$SELF_DIR/lib/common.sh"
flth_load || exit 1
engine_prepare

INTERVAL="${FLTH_WATCHDOG_INTERVAL:-60}"
WARN_SECS="${FLTH_WATCHDOG_WARN_SECS:-300}"
STUCK_SECS="${FLTH_WATCHDOG_STUCK_SECS:-1800}"
SILENT_SECS="${FLTH_WATCHDOG_SILENT_SECS:-600}"
TREE_SECS="${FLTH_WATCHDOG_TREE_SECS:-300}"
LOW_PERCENT="${FLTH_WATCHDOG_LOW_PERCENT:-5}"
MISSED_NEEDED=3

LOG="$FLTH_MACHINE_DIR/watchdog.log"
LAST="$FLTH_MACHINE_DIR/watchdog.last"
SEEN="$FLTH_MACHINE_DIR/watchdog.seen"
WAITS="$FLTH_MACHINE_DIR/watchdog.waits"

say() {
    local line
    line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
    # Replaced whole: `vm.sh status` reads it at any moment, and a file truncated
    # before it is written reads as empty in between (#230). Before the log: whoever
    # has seen a line there finds it, or a later one, in the status.
    printf '%s\n' "$line" > "$LAST.new" && mv -f "$LAST.new" "$LAST"
    printf '%s\n' "$line" >> "$LOG"
}

# Which suite a run belongs to, from the session markers.
suite_of() {
    local run="$1" marker
    if [ "$run" = - ]; then
        echo "no suite: it is outside every run"
        return 0
    fi
    for marker in "$FLTH_MACHINE_DIR"/sessions/*; do
        [ -f "$marker" ] || continue
        if [ "$(cut -f4 "$marker" 2>/dev/null)" = "$run" ]; then
            cut -f3 "$marker"
            return 0
        fi
    done
    echo "run $run"
}

end_guest() {
    if [ -f "$FLTH_HOLD" ]; then
        say "held: would have ended the guest: $1"
        return 0
    fi
    say "ending the guest: $1"
    "$SELF_DIR/vm.sh" watchdog-end "$1" >> "$LOG" 2>&1
    exit 0
}

# What the report says of uninterruptible sleep, against the last look: a task keeps
# when it was first seen for as long as what it has done has not moved.
look_at_stuck() {
    local report="$1" now="$2" next pid start token run name since age key
    next="$SEEN.next"
    : > "$next"
    while read -r kind pid start token run name; do
        [ "$kind" = d ] || continue
        key="$pid:$start"
        since="$(awk -v key="$key" -v token="$token" '$1 == key && $2 == token { print $3; exit }' "$SEEN" 2>/dev/null)"
        [ -n "$since" ] || since="$now"
        printf '%s %s %s\n' "$key" "$token" "$since" >> "$next"
        age=$((now - since))
        if [ "$age" -ge "$STUCK_SECS" ]; then
            end_guest "process $pid ($name), held by $(suite_of "$run"), stuck for ${age}s"
        elif [ "$age" -ge "$WARN_SECS" ]; then
            say "warning: process $pid ($name), held by $(suite_of "$run"), has made no progress for ${age}s"
        fi
    done <<< "$report"
    mv "$next" "$SEEN"
}

# WHAT THE KERNEL SAYS ON ITS CONSOLE (#196). A kernel that has oopsed can keep
# answering, so its suites go on and report what follows as their own result. The
# console log is on the host, so this needs nothing of the guest. Each event is warned
# of once: what has been read is remembered by its length, and a log shorter than that
# is a new boot's. Only whole lines are read, so a line still being written waits.
console_seen=0
look_at_console() {
    local file size chunk
    file="$(engine_console_log)"
    [ -f "$file" ] || return 0
    size="$(wc -c < "$file" | tr -d ' ')"
    [ "$size" -ge "$console_seen" ] || console_seen=0
    [ "$size" -gt "$console_seen" ] || return 0
    # The x keeps the last newline, which a substitution would strip.
    chunk="$(tail -c +"$((console_seen + 1))" "$file" | head -c "$((size - console_seen))"; echo x)"
    chunk="${chunk%x}"
    case "$chunk" in *$'\n'*) ;; *) return 0 ;; esac
    chunk="${chunk%$'\n'*}"$'\n'
    console_seen=$((console_seen + $(printf '%s' "$chunk" | wc -c)))
    printf '%s\n' "$chunk" | LC_ALL=C awk '
        function tail_of(s, from) { return substr(s, index(s, from)) }
        oops != "" && /Comm: / {
            proc = $0; sub(/.*PID: */, "", proc); pid = proc; sub(/ .*/, "", pid)
            name = proc; sub(/.*Comm: */, "", name); sub(/ .*/, "", name)
            print "warning: the kernel oopsed: " oops ", in process " pid " (" name ")"; oops = ""; next
        }
        /Oops: .*\[#[0-9]+\]/ { if (oops != "") print "warning: the kernel oopsed: " oops; oops = tail_of($0, "Oops: "); next }
        /BUG: soft lockup/ { print "warning: a soft lockup: " tail_of($0, "BUG: soft lockup - ") }
        /Kernel panic - not syncing/ { print "warning: the kernel panicked: " tail_of($0, "Kernel panic") }
        /INFO: task .* blocked for more than/ { print "warning: a hung task: " tail_of($0, "task ") }
        /rcu: INFO: .*detected stall/ { print "warning: an RCU stall: " tail_of($0, "rcu: ") }
        END { if (oops != "") print "warning: the kernel oopsed: " oops }' |
        while IFS= read -r line; do say "$line"; done
}

# The kernel's own record of what has gone wrong, warned of when it changes. Only the
# letters that mean something failed: an out-of-tree or unsigned module is no fault.
taint_seen=0
look_at_taint() {
    local value="$1" letters=""
    case "$value" in '' | *[!0-9]*) return 0 ;; esac
    [ "$value" != "$taint_seen" ] || return 0
    taint_seen="$value"
    [ $((value & 16)) = 0 ] || letters="$letters, M: a machine check"
    [ $((value & 32)) = 0 ] || letters="$letters, B: a bad page"
    [ $((value & 128)) = 0 ] || letters="$letters, D: it oopsed or hit a BUG"
    [ $((value & 512)) = 0 ] || letters="$letters, W: it warned"
    [ $((value & 16384)) = 0 ] || letters="$letters, L: a soft lockup"
    [ -z "$letters" ] || say "warning: the kernel is tainted, $value: ${letters#, }"
}

# EVERY RUN'S virtiofsd, each look (#222, #289).
#
# A REQUEST A virtiofsd NEVER ANSWERS IS NEVER COMPLETED. The guest's kernel waits on
# it for ever: a signal to the process cannot take it back once the daemon has it,
# and removing the device then waits on it too, which wedges hot-plug for the whole
# guest. So a run with a process waiting on a reply its daemon will not send can only
# be ended with the guest. The daemon will not send it when it has gone, or when the
# same wait has made no progress for TREE_SECS: a request takes milliseconds, and a
# process making call after call is counted as running between them.
#
# WHAT IS OUTSTANDING ON THE RUN'S OWN CONNECTION, when the guest can say (a `t`), is
# what decides: a thread waiting on a FUSE reply may be waiting on a FUSE filesystem
# the suite runs itself. When the guest cannot say, a waiting thread in the run counts.
#
# A DAEMON IS TAKEN FOR GONE ONLY IF IT HAD GONE BEFORE THE REPORT WAS TAKEN, so what
# the report says is outstanding includes everything sent to it after it went. One
# that went since is looked at again next time.
#
# A daemon that has gone with nothing outstanding leaves a mount the guest must not
# touch. Its device is removed at once, before anything else runs in that run, and the
# suites on it are told and stopped. The guest stays up for every other run.
trees_gone() {
    local run attached
    while IFS= read -r run; do
        [ -n "$run" ] || continue
        attached=0
        engine_tree_attached "$run" || attached=$?
        [ "$attached" != 3 ] || printf '%s\n' "$run"
    done < <(engine_attached_runs)
}

look_at_trees() {
    local report="$1" now="$2" gone_before="$3" next waiting kind pid start token run name key since age attached
    local outstanding pending
    next="$WAITS.next"
    waiting="$WAITS.runs"
    : > "$next"
    : > "$waiting"
    while read -r kind pid start token run name; do
        [ "$kind" = f ] || continue
        [ "$run" != - ] || continue
        key="$pid:$start"
        since="$(awk -v key="$key" -v token="$token" '$1 == key && $2 == token { print $3; exit }' "$WAITS" 2>/dev/null)"
        [ -n "$since" ] || since="$now"
        printf '%s %s %s\n' "$key" "$token" "$since" >> "$next"
        printf '%s %s %s %s\n' "$run" "$((now - since))" "$pid" "$name" >> "$waiting"
    done <<< "$report"
    mv "$next" "$WAITS"
    while IFS= read -r run; do
        [ -n "$run" ] || continue
        attached=0
        engine_tree_attached "$run" || attached=$?
        # The run's longest wait: <age> <pid> <name>.
        read -r age pid name < <(awk -v run="$run" '$1 == run { sub(/^[^ ]+ /, ""); print }' "$waiting" |
            sort -rn | head -n 1)
        outstanding="$(printf '%s\n' "$report" | awk -v run="$run" '$1 == "t" && $2 == run { print $3; exit }')"
        case "$outstanding" in
            '' | *[!0-9]*) pending="${age:+yes}" ;;
            0) pending="" ;;
            *) pending=yes ;;
        esac
        case "$attached" in
            3)
                printf '%s\n' "$gone_before" | grep -Fx -- "$run" >/dev/null || continue
                if [ -n "$pending" ]; then
                    if [ -n "${age:-}" ]; then
                        end_guest "$(flth_tree_daemon "$run") has gone while process $pid ($name), held by $(suite_of "$run"), waited on it: only a reboot clears a request it will never answer"
                    else
                        end_guest "$(flth_tree_daemon "$run"), held by $(suite_of "$run"), has gone with $outstanding requests outstanding: only a reboot clears a request it will never answer"
                    fi
                    continue
                fi
                say "warning: $(flth_tree_daemon "$run"), held by $(suite_of "$run"), has gone: removing its device"
                "$SELF_DIR/vm.sh" tree-lost "$run" >> "$LOG" 2>&1 || true
                ;;
            0)
                [ -n "${age:-}" ] || continue
                [ -n "$pending" ] || continue
                if [ "$age" -ge "$TREE_SECS" ]; then
                    end_guest "$(flth_tree_daemon "$run") has not answered process $pid ($name), held by $(suite_of "$run"), for ${age}s: only a reboot clears a request it never answered"
                elif [ "$age" -ge "$WARN_SECS" ]; then
                    say "warning: $(flth_tree_daemon "$run") has not answered process $pid ($name), held by $(suite_of "$run"), for ${age}s"
                fi
                ;;
        esac
    done < <(engine_attached_runs)
    rm -f "$waiting"
}

low() {
    # low <what> <available> <total>
    [ "${3:-0}" -gt 0 ] || return 0
    if [ "$(($2 * 100 / $3))" -lt "$LOW_PERCENT" ]; then
        say "warning: $1 is low: $(($2 / 1024)) MiB of $(($3 / 1024)) MiB left"
    fi
}

rm -f "$SEEN" "$WAITS"
: > "$LOG"
: > "$LAST"
last_answer="$(date +%s)"
missed=0
while :; do
    # Real time: a test's stub on PATH must not make this spin.
    command -p sleep "$INTERVAL"
    alive=0
    engine_alive "$(engine_identity)" || alive=$?
    [ "$alive" -ne 1 ] || break
    [ "$alive" -eq 0 ] || continue
    now="$(date +%s)"
    warned_before="$(wc -l < "$LOG")"
    look_at_console
    gone_before="$(trees_gone)"
    if ! report="$(engine_guest_report)"; then
        missed=$((missed + 1))
        silent=$((now - last_answer))
        say "warning: the guest did not answer: ${silent}s since it last did"
        if [ "$missed" -ge "$MISSED_NEEDED" ] && [ "$silent" -ge "$SILENT_SECS" ]; then
            end_guest "the guest did not answer for ${silent}s"
        fi
        continue
    fi
    last_answer="$now"
    missed=0
    look_at_stuck "$report" "$now"
    look_at_trees "$report" "$now" "$gone_before"
    while read -r kind available total _; do
        case "$kind" in
            mem) low memory "$available" "$total" ;;
            disk) low disk "$available" "$total" ;;
            tainted) look_at_taint "$available" ;;
        esac
    done <<< "$report"
    if [ "$(wc -l < "$LOG")" = "$warned_before" ]; then
        say "ok: the guest answers"
    fi
done
exit 0
