#!/usr/bin/env bash
#
# box-catalog.sh — a box that could not be fetched is not a guest that would
# not boot (#145).
#
# A first boot fetches its box. When the catalog answered 503, the harness
# spent its three boot attempts inside ten seconds and then blamed the guest,
# which never started: one short outage threw away a merge queue run that had
# taken hours. Here `vm.sh up` drives the real Vagrant engine with `vagrant`
# stood in for, answering with Vagrant's own words. The texts come from Vagrant
# 2.4.9's templates/locales/en.yml and from the run the issue names.
#
# `sleep` is stubbed and records what it was asked for, so the waits are read
# rather than waited out. One second is passed through a little: that is the
# boot output's follower polling, and it must not spin.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# Short on purpose: the QMP and virtiofsd sockets are under FLTH_STATE_DIR, and a
# Unix socket path is limited to about 104 bytes.
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox
require_guest_bash || exit 1

BIN="$SANDBOX/bin"
export STUBDIR="$SANDBOX/stubdir"
mkdir -p "$BIN" "$STUBDIR"

HARNESS="$SANDBOX/harness"
mkdir -p "$HARNESS"
cp -R "$REPO/scripts" "$REPO/vagrant" "$HARNESS/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$HARNESS/scripts/host-tools.sh"
chmod +x "$HARNESS/scripts/host-tools.sh"
VM="$HARNESS/scripts/vm.sh"

cat > "$BIN/sleep" <<'STUB'
#!/bin/sh
if [ "$1" = 1 ]; then
    exec /bin/sleep 0.02
fi
echo "$1" >> "$STUBDIR/waits"
STUB
printf '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac\n' > "$BIN/uname"
# Nothing reaches a shell: a guest script names the guest's own fixed paths.
cat > "$BIN/ssh" <<'STUB'
#!/bin/sh
# To the end of the script, not of stdin: a call into the guest holds stdin open
# for as long as it lives, and ends its script with this line.
[ ! -t 0 ] || exit 0
while IFS= read -r line; do
    [ "$line" != 'exit "$flth_status"' ] || break
    case "$line" in
        'systemd-run '*poweroff)
            echo 'reboot: Power down' > "$FLTH_VM_CONSOLE_LOG"
            echo stopped > "$STUBDIR/status"
            ;;
    esac
done
exit 0
STUB

# `up` runs the answers in $STUBDIR/answers in turn, one line each, then boots.
# `slow` takes a few real seconds to give the next answer.
cat > "$BIN/vagrant" <<'STUB'
#!/usr/bin/env bash
echo "vagrant $*" >> "$STUBDIR/log"
catalog() {
    cat >&2 <<TEXT
The box 'cloud-image/debian-12' could not be found or could not be accessed in the remote catalog.
If this is a private box on the HashiCorp Vagrant Public Registry, please verify
you're logged in via \`vagrant cloud auth login\`. Also, please double-check the name.
The expanded URL and error message are shown below:

URL: ["https://vagrantcloud.com/cloud-image/debian-12"]
Error: $1
TEXT
}
case "$1" in
    status)
        echo "1700000000,default,metadata,provider,qemu"
        echo "1700000000,default,state,$(cat "$STUBDIR/status")"
        ;;
    ssh-config) printf 'Host default\n' ;;
    halt) echo stopped > "$STUBDIR/status" ;;
    up)
        answer="$(head -n 1 "$STUBDIR/answers")"
        tail -n +2 "$STUBDIR/answers" > "$STUBDIR/answers.next"
        mv "$STUBDIR/answers.next" "$STUBDIR/answers"
        if [ "$answer" = slow ]; then
            /bin/sleep 3
            answer=503
        fi
        case "$answer" in
            '') echo running > "$STUBDIR/status"; "$FLTH_TEST_QMP_START" ""; exit 0 ;;
            503 | 404) catalog "The requested URL returned error: $answer" ;;
            resolve) catalog "Could not resolve host: vagrantcloud.com" ;;
            download)
                cat >&2 <<'TEXT'
An error occurred while downloading the remote file. The error
message, if any, is reproduced below. Please fix this error and try
again.

The requested URL returned error: 502
TEXT
                ;;
            metadata)
                cat >&2 <<'TEXT'
There was an error while downloading the metadata for this box.
The error message is shown below:

The requested URL returned error: 504
TEXT
                ;;
            checksum)
                cat >&2 <<'TEXT'
The checksum of the downloaded box did not match the expected
value. Please verify that you have the proper URL setup and that
you're downloading the proper file.

Expected: e1efd70f85742ea3d7f94844ce512a6a9662fabda2df0047a966fa97384de02e
Received: 26096765daa33894755762ad45206fcc4f6e8aa748f2f97cbf8229b123db7034
TEXT
                ;;
            auth)
                printf '%s\n' '    default: Warning: Authentication failure. Retrying...' \
                    'Timed out while waiting for the machine to boot.' >&2
                echo running > "$STUBDIR/status"
                ;;
            port) echo "Could not set up host forwarding rule 'tcp::50122-:22'" >&2 ;;
        esac
        exit 1
        ;;
esac
exit 0
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

CONSUMER="$SANDBOX/consumer"
make_consumer "$CONSUMER" box-test

# A machine that has never existed.
SCENARIO=0
fresh() {
    SCENARIO=$((SCENARIO + 1))
    export FLTH_CACHE_DIR="$SANDBOX/$SCENARIO/cache" FLTH_STATE_DIR="$SANDBOX/$SCENARIO/state"
    echo not_created > "$STUBDIR/status"
    rm -f "$STUBDIR/waits" "$STUBDIR/log"
    : > "$STUBDIR/waits"
    : > "$STUBDIR/log"
    : > "$STUBDIR/answers"
    local answer
    for answer in "$@"; do
        printf '%s\n' "$answer" >> "$STUBDIR/answers"
    done
}
# Every answer has been given, and the next is a failure that would show.
outage() {
    local n=0
    fresh
    while [ "$n" -lt 100 ]; do
        printf '%s\n' "$1" >> "$STUBDIR/answers"
        n=$((n + 1))
    done
}

vm() { (cd "$CONSUMER" && "$VM" "$@"); }
ups() { grep -c '^vagrant up' "$STUBDIR/log"; }
forced_downs() { grep -c '^vagrant halt -f' "$STUBDIR/log"; }
waits() { tr '\n' ' ' < "$STUBDIR/waits" | sed 's/ $//'; }
waited_total() { awk '{ total += $1 } END { print total + 0 }' "$STUBDIR/waits"; }
longest_wait() { sort -n "$STUBDIR/waits" | tail -n 1; }
BOUND=900

# --- an outage that ends ------------------------------------------------------

# More failures than the three attempts a boot gets, so the catalog has to be
# waited for.
fresh 503 503 503 503 ''
out="$(vm up 2>&1)"
check_eq "$?" 0 "a catalog that answers 503 and recovers is an up"
check_eq "$(ups)" 6 "the box is asked for until it comes, past the three boot attempts"
check_eq "$(waits)" "30 60 120 120" "the wait grows, then stays at two minutes"
check_eq "$(forced_downs)" 0 "no VM was started, so none is forced down"
check_contains "$out" "503" "each wait names the status"
check_contains "$out" "box catalog" "and the catalog"
check_contains "$out" "https://vagrantcloud.com/cloud-image/debian-12" "and where it is"
check_lacks "$out" "console" "the guest's console is not offered as the account of it"
check_lacks "$out" "boot failed" "and it is not called a failed boot"

# --- an outage that does not end ----------------------------------------------

outage 503
out="$(vm up 2>&1)"
check_eq "$?" 1 "a catalog that answers 503 throughout fails up"
check_contains "$out" "box catalog" "the failure names the catalog"
check_contains "$out" "503" "and the status"
check_contains "$out" "https://vagrantcloud.com/cloud-image/debian-12" "and where it is"
check_contains "$out" "No VM was started" "and says no guest was involved"
check_lacks "$out" "console" "it does not point at the guest's console"
check_lacks "$out" "would not boot" "or say the VM would not boot"
total="$(waited_total)"
check_eq "$([ "$total" -le "$BOUND" ] && echo within || echo over)" within \
    "the wait is bounded overall ($total s against $BOUND s)"
check_eq "$([ "$total" -ge 300 ] && echo minutes || echo seconds)" minutes \
    "and an outage is waited for over minutes ($total s)"
# No single wait is longer than the ceiling vm.sh names, so a catalog that comes
# back is noticed within it.
ceiling="$(sed -n 's/^BOX_RETRY_MAX_WAIT=\([0-9]*\)$/\1/p' "$REPO/scripts/vm.sh")"
check_eq "$([ "$(longest_wait)" -le "$ceiling" ] && echo within || echo over)" within \
    "no wait is longer than the ceiling ($(longest_wait) s against $ceiling s)"

# Time spent failing counts, or a catalog that fails slowly outlasts the bound.
outage 503
{ echo slow; cat "$STUBDIR/answers"; } > "$STUBDIR/answers.first"
mv "$STUBDIR/answers.first" "$STUBDIR/answers"
vm up >/dev/null 2>&1
total="$(waited_total)"
check_eq "$([ "$total" -le $((BOUND - 2)) ] && echo counted || echo ignored)" counted \
    "the time an attempt took comes out of the bound ($total s of waiting)"

# --- the other ways a box fails to arrive --------------------------------------

outage resolve
out="$(vm up 2>&1)"
check_eq "$?" 1 "a catalog that cannot be reached fails up"
check_contains "$out" "Could not resolve host: vagrantcloud.com" "naming what went wrong"
check_contains "$out" "box catalog" "and the catalog"
check_eq "$([ "$(ups)" -gt 3 ] && echo waited || echo not)" waited "after waiting for it like a 503"

outage download
out="$(vm up 2>&1)"
check_eq "$?" 1 "a box file that will not download fails up"
check_contains "$out" "502" "naming the status"
check_contains "$out" "box" "and the box"
check_lacks "$out" "would not boot" "not the boot"
check_eq "$([ "$(ups)" -gt 3 ] && echo waited || echo not)" waited "after waiting for it"

outage metadata
out="$(vm up 2>&1)"
check_eq "$?" 1 "box metadata that will not download fails up"
check_contains "$out" "504" "naming the status"
check_lacks "$out" "would not boot" "not the boot"
check_eq "$([ "$(ups)" -gt 3 ] && echo waited || echo not)" waited "after waiting for it"

# --- what is not an outage keeps the boot's retries ----------------------------

outage port
out="$(vm up 2>&1)"
check_eq "$?" 1 "a real boot failure fails up"
check_eq "$(ups)" 3 "after its three attempts"
check_eq "$(waits)" "5 5" "five seconds apart"
check_eq "$(forced_downs)" 2 "forcing the half-started VM down between them"
check_contains "$out" "would not boot after 3 attempts" "and it is reported as a boot failure"
check_contains "$out" "no console output" "with the guest's console"
check_lacks "$out" "box catalog" "and no word of a catalog"

# An emulated boot is given 1200 s per attempt, so two attempts, not three.
outage port
out="$(FLTH_ACCELERATOR=tcg FLTH_VM_MEM=1024 FLTH_GUEST_MEM=768 vm up 2>&1)"
check_eq "$?" 1 "a TCG boot failure fails up"
check_eq "$(ups)" 2 "after its two attempts"
check_contains "$out" "would not boot after 2 attempts" "and says how many"

# A box that is not there will not arrive however long it is waited for.
outage 404
out="$(vm up 2>&1)"
check_eq "$?" 1 "a catalog that answers 404 fails up"
check_eq "$(ups)" 3 "without waiting for it"
check_eq "$(waits)" "5 5" "on the boot's own retries"
check_contains "$out" "The requested URL returned error: 404" "with Vagrant's own account of it"

# What one attempt said is not what the next one says.
fresh 503 port port port
out="$(vm up 2>&1)"
check_eq "$?" 1 "a real failure after a catalog that recovered fails up"
check_eq "$(ups)" 4 "the wait for the box costs none of the boot's attempts"
check_eq "$(waits)" "30 5 5" "and a boot failure that follows is not read as the earlier outage"
check_contains "$out" "would not boot after 3 attempts" "and is reported as itself"

outage checksum
out="$(vm up 2>&1)"
check_eq "$?" 1 "a corrupt box fails up"
check_eq "$(ups)" 1 "one checksum mismatch stops before another download"
check_eq "$(waits)" "" "the checksum failure does not wait"
check_eq "$(forced_downs)" 0 "the checksum failure does not force down a VM"
check_contains "$out" "Expected: e1efd70f85742ea3d7f94844ce512a6a9662fabda2df0047a966fa97384de02e" "the expected hash is shown"
check_contains "$out" "Received: 26096765daa33894755762ad45206fcc4f6e8aa748f2f97cbf8229b123db7034" "the received hash is shown"
check_contains "$out" "No VM was started" "the checksum failure never reached a VM"
check_lacks "$out" "boot failed" "a corrupt box is not a failed guest boot"

# Vagrant has already exhausted the SSH readiness wait. Rebooting with
# the same disk and credentials will only repeat that wait.
outage auth
out="$(vm up 2>&1)"
check_eq "$?" 1 "an SSH authentication timeout fails up"
check_contains "$out" "SSH authentication timed out during guest boot" "the failure names SSH authentication"
check_eq "$(ups)" 1 "SSH authentication timeout does not retry the same credentials"
check_eq "$(forced_downs)" 1 "the half-started guest is forced down"
check_eq "$(waits)" "" "no reboot waits after authentication timed out"

finish box-catalog
