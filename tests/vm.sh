#!/usr/bin/env bash
#
# vm.sh — the orchestration in scripts/vm.sh, against a stub engine.
#
# The stub (tests/stubs/engine.sh) answers the engine interface from
# files, so every decision can be driven through answers a real VM will
# not give on demand: a halt that leaves it running, a state nobody can
# read, a boot that fails twice. The machine is the shared guest's, in a
# sandbox: there is no other (#220).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"

C="$SANDBOX/consumer"
make_consumer "$C" vm-test '[test]' 'command = "./work.sh"' 'guest_command = "./in-guest.sh"'
export SETUP_LOG="$SANDBOX/setup.log"
MACHINE="$FLTH_CACHE_DIR/machines/shared-debian-12-disk-tmp"
IDENTITY="$MACHINE/stub"
GUEST_STAMP="$FLTH_TEST_STUB/guest-lib/setup-vm-test.sha256"

vm() { (cd "$C" && "$VM" "$@"); }
calls_of() { grep -c "^$1\$" "$FLTH_TEST_STUB/calls" | tr -d ' '; }
setup_runs() { grep -c . "$SETUP_LOG" 2>/dev/null | tr -d ' ' || echo 0; }

# --- usage ---------------------------------------------------------------

out="$("$VM" 2>&1)"; check_eq "$?" 2 "no command prints usage and exits 2"
check_contains "$out" "vm.sh run <cmd...>" "and the usage lists the commands"
check_lacks "$out" "session-" "but not vm-session.sh's internal plumbing, which has no chore task on purpose"
out="$("$VM" frobnicate 2>&1)"; check_eq "$?" 2 "an unknown command exits 2"
out="$(cd "$SANDBOX" && "$VM" status 2>&1)"; check_eq "$?" 1 "a command with no consumer config fails"
check_contains "$out" "no fs-linux-test-harness.toml" "saying which file it wanted"

# --- up ---------------------------------------------------------------

stub_state absent; stub_reset_calls
vm up 2>/dev/null
check_eq "$?" 0 "up boots an absent VM"
check_eq "$(setup_runs)" 1 "and runs the setup script"
check_eq "$(cat "$GUEST_STAMP")" "$(sha256sum "$C/setup.sh" | awk '{print $1}')" "and the guest records what was applied"

stub_reset_calls
vm up 2>/dev/null
check_eq "$(calls_of up)" 0 "up on a running VM does not boot again"
check_eq "$(setup_runs)" 1 "and the guest's stamp keeps setup from running twice"

echo 'echo "setup v2 ran" >> "$SETUP_LOG"' >> "$C/setup.sh"
vm up 2>/dev/null
check_eq "$(setup_runs)" 3 "a changed setup script is applied to a running VM"

vm provision 2>/dev/null
check_eq "$(setup_runs)" 5 "provision re-runs setup even when unchanged"

# Every boot is disposable, so the next one starts from a disk with nobody's setup.
vm down 2>/dev/null
vm up 2>/dev/null
check_eq "$(setup_runs)" 7 "a new boot runs the setup again: the guest's disk carries nobody's"

stub_state unknown; stub_reset_calls
out="$(vm up 2>&1)"
check_eq "$?" 1 "up refuses to boot on a state that could not be read"
check_eq "$(calls_of up)" "0" "and does not boot"

# --- boot retries ---------------------------------------------------------

stub_state absent; echo 2 > "$FLTH_TEST_STUB/up_failures"; stub_reset_calls
vm up 2>/dev/null
check_eq "$?" 0 "a boot that fails twice and then succeeds is an up"
check_eq "$(calls_of up)" 3 "after three attempts"
check_eq "$(calls_of 'down --force')" 2 "forcing the half-started VM down between attempts"

vm down 2>/dev/null; stub_reset_calls
echo 2 > "$FLTH_TEST_STUB/up_failures"
vm up 2>/dev/null
check_eq "$?" 0 "a boot of a stopped machine is retried the same way"
check_eq "$(calls_of up)" 3 "three attempts"

vm down 2>/dev/null
stub_state absent; echo 3 > "$FLTH_TEST_STUB/up_failures"; stub_reset_calls
out="$(vm up 2>&1)"
check_eq "$?" 1 "three failed boots fail up"
check_eq "$(calls_of up)" 3 "and it stops trying at three"

stub_state absent; echo 3 > "$FLTH_TEST_STUB/up_failures"; echo unknown > "$FLTH_TEST_STUB/after_failed_up"
out="$(vm up 2>&1)"
check_contains "$out" "not taken to be stopped" "a failed boot whose state cannot be read is not taken for stopped"
rm -f "$FLTH_TEST_STUB/after_failed_up"

# A boot that never answers SSH times out saying only that, so the
# guest's console is the one account of why: a kernel panic, a root that
# never mounted, a network that never came up (#61). The last attempt
# shows its tail, labelled, on stderr.
seq -f 'console line %g' 1 100 > "$FLTH_TEST_STUB/console"
stub_state absent; echo 3 > "$FLTH_TEST_STUB/up_failures"; stub_reset_calls
out="$(vm up 2>&1)"
check_eq "$?" 1 "exhausting retries with a console still exits 1"
check_contains "$out" "[console] console line 100" "a failed boot prints the guest's console, each line labelled"
check_contains "$out" "[console] console line 41" "  its last 60 lines"
check_lacks "$out" "console line 40" "  and no more"
check_contains "$out" "$FLTH_TEST_STUB/console.log" "  naming the file it came from"
check_eq "$(grep -c '^\[console\]' <<<"$out")" 60 "  once, for the last attempt"

rm -f "$FLTH_TEST_STUB/console"
stub_state absent; echo 1 > "$FLTH_TEST_STUB/up_failures"
out="$(vm up 2>&1)"
check_contains "$out" "no console output" "a failed boot that left no console says so"
vm down 2>/dev/null

seq -f 'console line %g' 1 5 > "$FLTH_TEST_STUB/console"
out="$(vm up 2>&1)"
check_lacks "$out" "[console]" "a boot that succeeds prints no console"
vm down 2>/dev/null
rm -f "$FLTH_TEST_STUB/console"

# --- down ---------------------------------------------------------------

stub_state absent; vm up 2>/dev/null; vm hold 2>/dev/null
vm down 2>/dev/null
check_eq "$?" 0 "down stops the VM"
check_eq "$(cat "$FLTH_TEST_STUB/state")" stopped "and it is confirmed stopped"
check_eq "$([ -f "$MACHINE/keep-running" ] && echo present || echo cleared)" cleared "and clears the hold"

# A guest whose graceful halt does not finish (a long run's guest, slow or
# wedged at shutdown) is forced down before down gives up, and a forced
# halt that stops it is a clean down (#51).
vm up 2>/dev/null; stub_reset_calls
echo running > "$FLTH_TEST_STUB/after_down"; echo stopped > "$FLTH_TEST_STUB/after_force_down"
out="$(vm down 2>&1)"
check_eq "$?" 0 "a halt that leaves the VM running is forced, and a forced stop is a clean down"
check_eq "$(calls_of 'down --force')" 1 "  forcing it once"
rm -f "$FLTH_TEST_STUB/after_force_down"

check_eq "$(calls_of destroy)" 0 "  and an ordinary boot's disk is thrown away by the stop, never destroyed"

vm up 2>/dev/null; echo running > "$FLTH_TEST_STUB/after_down"; echo running > "$FLTH_TEST_STUB/after_force_down"
out="$(vm down 2>&1)"
check_eq "$?" 1 "a VM that even a forced halt leaves running fails down"
rm -f "$FLTH_TEST_STUB/after_force_down"

echo unknown > "$FLTH_TEST_STUB/after_down"
out="$(vm down 2>&1)"
check_eq "$?" 1 "a halt after which the state cannot be read fails down"
check_contains "$out" "not taken to be stopped" "saying why: an unread state is never a stop"
rm -f "$FLTH_TEST_STUB/after_down"
stub_state stopped

# --- destroy ------------------------------------------------------------

stub_state absent; vm up 2>/dev/null
vm destroy 2>/dev/null
check_eq "$?" 0 "destroy deletes the VM"
check_eq "$(cat "$FLTH_TEST_STUB/state")" absent "and it is confirmed gone"
vm up 2>/dev/null; echo unknown > "$FLTH_TEST_STUB/after_destroy"
out="$(vm destroy 2>&1)"
check_eq "$?" 1 "a destroy that cannot be confirmed fails"
rm -f "$FLTH_TEST_STUB/after_destroy"; stub_state stopped; vm down 2>/dev/null

# --- status -------------------------------------------------------------

stub_state running; out="$(vm status)"; check_eq "$?" 0 "status exits 0 for a running VM"
stub_state stopped; out="$(vm status)"; check_eq "$?" 1 "and 1 for a stopped one"
check_contains "$out" "not running (stopped)" "naming the state"
stub_state unknown; out="$(vm status)"; check_eq "$?" 1 "and 1 for an unreadable one"

# --- hold and reap ------------------------------------------------------

stub_state absent; vm up 2>/dev/null; stub_reset_calls
out="$(vm hold 2>&1)"
check_contains "$out" "guest deadline is cancelled" "hold reaches the guest"
check_contains "$(stub_calls)" "shutdown -c" "and cancels its poweroff timer"
check_eq "$([ -f "$FLTH_TEST_STUB/guest-held" ] && echo yes)" yes "and marks the guest held"
out="$(vm reap 2>&1)"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "reap leaves a held VM running"
check_contains "$out" "left running" "and says why"

rm -f "$MACHINE/keep-running"
out="$(vm reap 2>&1)"
check_eq "$?" 0 "reap of an idle shared guest succeeds"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "and leaves it up for the next run: it is not a leak"
check_contains "$out" "stays up for the next run" "and says so"
vm down 2>/dev/null

stub_reset_calls
vm reap 2>/dev/null
check_eq "$(stub_calls | grep -vc '^prepare$' | tr -d ' ')" 0 "reap with nothing running makes no engine call beyond the process check"

# --- run, put, share, config -------------------------------------------

stub_state absent
out="$(vm run 'echo from-guest; exit 3' 2>"$SANDBOX/run.err")"
check_eq "$?" 3 "run passes the guest command's exit status through"
check_eq "$out" "from-guest" "and its stdout, without setup or boot chatter"
check_eq "$(grep -c '^flth-memory:' "$SANDBOX/run.err")" 1 "a standalone run reports memory once after booting"
check_eq "$(find "$MACHINE/sessions" -type f | wc -l | tr -d ' ')" 0 "a standalone run removes its marker on exit"
# Use the profile default even when tests/run.sh exports its worker count.
out="$(FLTH_TEST_JOBS='' FLTH_RESOURCE_PROFILE=low vm exec 'kill -KILL $$' 2>&1)"
check_eq "$?" 137 "a killed guest command retains its SIGKILL status"
check_contains "$out" 'guest command status 137 is consistent with SIGKILL' "the run identifies the signal"
check_contains "$out" 'build_jobs=1 test_jobs=1' "the SIGKILL diagnostic shows the active low-profile concurrency limits"

out="$(vm run 'echo a && echo b | tr b c' 2>/dev/null)"
check_eq "$out" "a
c" "operators in the command belong to the guest's shell"

echo payload > "$SANDBOX/file.img"
out="$(vm put "$SANDBOX/file.img")"
check_eq "$out" "/share/file.img" "put prints the guest path"
check_eq "$(cat "$C/.vm-share/file.img")" payload "and the file is in the consumer's share"
check_eq "$(vm share)" "$(cd "$C" && pwd -P)/.vm-share" "share prints the host path"
out="$(vm config)"
check_contains "$out" "identity=$IDENTITY" "config prints the shared machine's identity"
check_contains "$out" "machine=$MACHINE" "and the shared machine"
check_contains "$out" "run.standing=" "and the run a call outside any session uses, whose tree is attached to the guest"
check_lacks "$out" "shared.root" "and no host directory the guest sees at boot: there is none (#222)"
check_lacks "$out" "slot.lock" "and no slot lock: there is none"
check_contains "$out" "repo.guest=/repo" "and where the consumer repository is mounted in the guest"
check_contains "$out" "cache.guest=none" "and that no cache is kept, none being declared"

# --- exec: the per-call path, which never boots -------------------------

stub_state running; stub_reset_calls
out="$(vm exec 'echo from-guest; exit 3' 2>/dev/null)"
check_eq "$?" 3 "exec passes the guest command's exit status through"
check_eq "$out" from-guest "and its stdout"
check_eq "$(calls_of state)" 0 "without asking the engine for the VM's state"
check_eq "$(calls_of up)" 0 "and without booting"

stub_state stopped
out="$(vm exec true 2>&1)"
check_eq "$?" 1 "exec on a VM that is not running fails"
check_contains "$out" "never boots one" "saying it will not boot one"
check_contains "$out" "chore vm:up" "and naming the task that does"
stub_state running
vm down 2>/dev/null

# --- the guest deadline measures idleness, not lifetime -------------------

# Every call into a running guest re-arms its poweroff, so the deadline is
# "this long with nothing asking anything of the guest" rather than a cap
# on the whole boot. Re-arming is rate-limited by a stamp in the guest's
# /run, so a suite of a few hundred calls does not make a few hundred
# logind calls; an aged stamp stands in for a minute passing.
rearms() { grep -c '^shutdown --no-wall -h +480$' "$FLTH_TEST_STUB/calls" | tr -d ' '; }
age_stamp() { echo 1 > "$FLTH_TEST_STUB/guest-rearmed"; }

stub_state running; rm -f "$FLTH_TEST_STUB/guest-rearmed" "$FLTH_TEST_STUB/guest-held"; stub_reset_calls
out="$(vm exec 'echo from-guest; exit 3' 2>/dev/null)"
check_eq "$?" 3 "a re-arming exec still passes the command's exit status through"
check_eq "$out" from-guest "and only the command's stdout"
check_eq "$(rearms)" 1 "an exec re-arms the guest's poweroff for the configured minutes"

stub_reset_calls
vm exec true 2>/dev/null
check_eq "$(rearms)" 0 "a second call inside the same minute does not call logind again"

age_stamp; stub_reset_calls
vm exec true 2>/dev/null
check_eq "$(rearms)" 1 "a call after the window re-arms once, replacing the timer rather than stacking one"

age_stamp; stub_reset_calls
vm exec 'echo 1 > "'"$FLTH_TEST_STUB"'/guest-rearmed"' 2>/dev/null
check_eq "$(rearms)" 2 "a call re-arms when it ends as well as when it starts, so a long call is not idleness"

age_stamp; stub_reset_calls
vm run true 2>/dev/null
check_eq "$(rearms)" 1 "run re-arms too"

age_stamp; : > "$FLTH_TEST_STUB/guest-held"; stub_reset_calls
vm exec true 2>/dev/null
check_eq "$(rearms)" 0 "a held guest is never re-armed: the hold still wins"
rm -f "$FLTH_TEST_STUB/guest-held"
vm down 2>/dev/null

# --- test: the session rules --------------------------------------------

work() { printf '#!/usr/bin/env bash\n%s\n' "$1" > "$C/work.sh"; chmod +x "$C/work.sh"; }

stub_state absent
work 'echo "args:[$*] vm:$(basename "$FLTH_VM") share:$FLTH_SHARE_HOST" > result.txt; "$FLTH_VM" run "true"'
vm test one "two words" 2>/dev/null
check_eq "$?" 0 "test succeeds when the work does"
check_eq "$(cat "$C/result.txt")" "args:[one two words] vm:vm.sh share:$(cd "$C" && pwd -P)/.vm-share" \
    "the command runs from the repository root with arguments appended and FLTH_VM set"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "and the guest stays up for the next run"
check_eq "$(find "$MACHINE/sessions" -type f 2>/dev/null | wc -l | tr -d ' ')" 0 "with the run off the list"

work 'exit 4'
vm test 2>/dev/null
check_eq "$?" 4 "a failing test command fails test with its own status"
vm down 2>/dev/null

make_consumer "$SANDBOX/notest" no-test
out="$(cd "$SANDBOX/notest" && "$VM" test 2>&1)"
check_eq "$?" 1 "test without a [test] command fails"
check_contains "$out" "has no [test] command" "and says so"

# --- reap and the list of suites -------------------------------------------

# A session (vm-session.sh: `vm:test`, `vm:guest-test`, a consumer's
# fixture build) is on the list of suites using the guest. The reaper, run
# by ANY other chore invocation, leaves the guest up, and a shutdown
# request leaves it up while the list names anyone.
stub_state absent
work '"$FLTH_VM" run true; "$FLTH_VM" reap 2> reap.txt; "$FLTH_VM" down 2> down.txt; cat "$FLTH_TEST_STUB/state" > during.txt'
vm test 2>/dev/null
check_eq "$?" 0 "a session whose guest another invocation tried to reap and stop still succeeds"
check_eq "$(cat "$C/during.txt")" running "reap and down, run while a session is using the guest, leave it running"
check_contains "$(cat "$C/down.txt")" "in use by vm-test (pid " "and down names the suite it left it for"
check_eq "$(find "$MACHINE/sessions" -type f 2>/dev/null | wc -l | tr -d ' ')" 0 "and the session leaves no marker behind"

# A marker whose owner is dead is a suite that has gone.
stub_state running; mkdir -p "$MACHINE/sessions"
bash -c 'exit 0' & dead=$!; wait "$dead"
printf '%s\t%s\t%s\t%s\n' "$dead" "gone" vm-test run > "$MACHINE/sessions/$dead"
vm reap 2>/dev/null
check_eq "$([ -e "$MACHINE/sessions/$dead" ] && echo kept || echo removed)" removed "reap drops a session marker whose process is dead"
printf '%s\t%s\t%s\t%s\n' "$dead" "gone" vm-test run > "$MACHINE/sessions/$dead"
vm down 2>/dev/null
check_eq "$(cat "$FLTH_TEST_STUB/state")" stopped "and such a marker does not keep the guest from a shutdown request"

# A live pid that has since been reused by another process is not the session.
stub_state running; mkdir -p "$MACHINE/sessions"
printf '%s\t%s\t%s\t%s\n' "$$" "not-the-start-time-of-this-process" vm-test run > "$MACHINE/sessions/$$"
vm down 2>/dev/null
check_eq "$(cat "$FLTH_TEST_STUB/state")" stopped "a marker whose pid now belongs to another process does not keep it up"
rm -rf "$MACHINE/sessions"

# A session's end leaves a HELD VM running (#36). `chore vm:up` holds the
# VM so it outlives the invocation that booted it; a session that ends
# beside it — a fixture build, a test run — did not ask for it and must
# not take it down, any more than the reaper does.
stub_state absent
vm up 2>/dev/null; vm hold 2>/dev/null
out="$(cd "$C" && bash -c 'set -e; . "$1"; true' flth-test "$STUB_HARNESS/scripts/vm-session.sh" 2>&1)"
check_eq "$?" 0 "a session that ends beside a held VM succeeds"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "and leaves the held VM running"
check_eq "$([ -f "$MACHINE/keep-running" ] && echo present || echo cleared)" present "and its hold in place"
vm down 2>/dev/null
check_eq "$(cat "$FLTH_TEST_STUB/state")" stopped "vm:down still stops the held VM"

# --- guest-test: the suite, run inside the guest -------------------------

# The stub engine runs the guest script on the host and records it, so
# what the guest is asked to run is checked exactly. The command is the quoted
# argument of the line that starts it, read back as the guest's shell reads it.
# Every call goes in its run, so the command is the last argument of the line that
# enters it, quoted once more.
guest_script() {
    sed -n "s/^\"\$BASH\" -c '\(.*\)' < \/dev\/null &\$/\1/p" "$FLTH_TEST_STUB/scripts" |
        tail -1 | sed "s/'\\\\''/'/g" |
        sed "s/^bash .* vm-test '\(.*\)'\$/\1/" | sed "s/'\\\\''/'/g"
}

stub_state absent
mkdir -p "$FLTH_TEST_STUB/guest-repo"
printf '#!/usr/bin/env bash\necho "in-guest args:[$*]"\n' > "$FLTH_TEST_STUB/guest-repo/in-guest.sh"
chmod +x "$FLTH_TEST_STUB/guest-repo/in-guest.sh"
out="$(vm guest-test one "two words" 2>/dev/null)"
check_eq "$?" 0 "guest-test succeeds when the guest command does"
check_contains "$out" "in-guest args:[one two words]" "and its output reaches the caller"
check_eq "$(guest_script)" "cd '/repo' && ./in-guest.sh 'one' 'two words'" \
    "the guest runs the [test] guest_command from the repository mount, arguments appended"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "and the guest stays up for the next run"

vm guest-test 'a; rm -rf /' >/dev/null 2>&1
check_eq "$(guest_script)" "cd '/repo' && ./in-guest.sh 'a; rm -rf /'" \
    "an argument's shell characters are quoted for the guest, not run"
vm down 2>/dev/null

out="$(cd "$SANDBOX/notest" && "$VM" guest-test 2>&1)"
check_eq "$?" 1 "guest-test without a [test] guest_command fails"
check_contains "$out" "has no [test] guest_command" "and says so"

# --- setup failure --------------------------------------------------------

stub_state absent
printf 'exit 9\n' > "$C/setup.sh"
out="$(vm up 2>&1)"
check_eq "$?" 1 "a failing setup script fails up"
check_contains "$out" "failed inside the VM" "saying where"
check_eq "$([ -f "$GUEST_STAMP" ] && echo recorded || echo none)" none "and nothing is recorded as applied"
check_eq "$(cat "$FLTH_TEST_STUB/state")" running "the VM is left up to be inspected"
vm down 2>/dev/null

# --- two ups at once -----------------------------------------------------

# A test process that runs its oracle tests in parallel calls `up` from
# several threads at once. While the first boot is under way the VM is not
# yet running, so every later caller decided to boot it too, and QEMU
# refused the second forward of the same port on every attempt
# (antimatter-studios/rust-fs-ext4#487). One up boots; the others wait for it and
# find the VM running.
printf 'true\n' > "$C/setup.sh"
stub_state absent
stub_reset_calls
echo 2 > "$FLTH_TEST_STUB/up_delay"
( vm up > "$SANDBOX/up-1.log" 2>&1; echo $? > "$SANDBOX/up-1" ) &
( vm up > "$SANDBOX/up-2.log" 2>&1; echo $? > "$SANDBOX/up-2" ) &
wait
check_eq "$(cat "$SANDBOX/up-1")|$(cat "$SANDBOX/up-2")" "0|0" "two ups at once both succeed"
if [ "$(cat "$SANDBOX/up-1")|$(cat "$SANDBOX/up-2")" != '0|0' ]; then
    tail -n 20 "$SANDBOX/up-1.log" "$SANDBOX/up-2.log"
fi
check_eq "$(calls_of up)" 1 "  and boot the machine once"
rm -f "$FLTH_TEST_STUB/up_delay"
vm down 2>/dev/null

finish vm
