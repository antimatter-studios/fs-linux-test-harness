#!/usr/bin/env bash
# The resource report is one block on every runner the pipeline has, and
# macOS is one of them: it has no /proc, so no cgroup v2 file to read, and
# the step must report that rather than die (macos-host, run 48427642008,
# job 148611817829: "awk: can't open file /proc/self/cgroup", exit 2).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

script="$REPO/scripts/report-peak-memory.sh"
report() {
    GITHUB_JOB=unit GITHUB_WORKSPACE="$SANDBOX/ws" GITHUB_STEP_SUMMARY="$SANDBOX/summary" \
        JOB_REPORT_PROC="$1" bash "$script" 2>&1
}
mkdir -p "$SANDBOX/ws" "$SANDBOX/noproc" "$SANDBOX/cgroup2/runner/job"
printf 'payload\n' > "$SANDBOX/ws/file"

# The macOS runner: a proc tree with no cgroup files in it.
output="$(report "$SANDBOX/noproc")"; rc=$?
check_eq "$rc" 0 'a host with no /proc reports and passes'
check_contains "$output" 'cgroup peak memory unknown' 'no cgroup read leaves the peak unknown'
check_contains "$output" 'read unknown; wrote unknown' 'no cgroup read leaves the I/O unknown'
check_contains "$output" 'workspace ' 'the workspace is still reported'
check_contains "$(cat "$SANDBOX/summary")" 'cgroup peak memory unknown' 'the block reaches the step summary'

# A host whose du refuses to measure the tree: macOS's du has no -b, and it
# answers 64, which pipefail turned into the step's status.
mkdir -p "$SANDBOX/bin"
printf '#!/bin/sh\necho "du: illegal option" >&2\nexit 64\n' > "$SANDBOX/bin/du"
chmod +x "$SANDBOX/bin/du"
output="$(PATH="$SANDBOX/bin:$PATH" report "$SANDBOX/noproc")"; rc=$?
check_eq "$rc" 0 'a du that cannot measure reports and passes'
check_contains "$output" 'workspace unknown bytes' 'an unmeasurable workspace is unknown'

# The runner pod: its own cgroup, read from the proc tree it was given.
printf '0::/runner/job\n' > "$SANDBOX/proc-cgroup"
printf '1 2 0:1 / %s/cgroup2 rw - cgroup2 cgroup2 rw\n' "$SANDBOX" > "$SANDBOX/proc-mountinfo"
mkdir -p "$SANDBOX/proc/self"
cp "$SANDBOX/proc-cgroup" "$SANDBOX/proc/self/cgroup"
cp "$SANDBOX/proc-mountinfo" "$SANDBOX/proc/self/mountinfo"
printf '3145728\n' > "$SANDBOX/cgroup2/runner/job/memory.peak"
printf '8:0 rbytes=4096 wbytes=8192 8:16 rbytes=2048 wbytes=1024\n' > "$SANDBOX/cgroup2/runner/job/io.stat"
output="$(report "$SANDBOX/proc")"; rc=$?
check_eq "$rc" 0 'a cgroup v2 host reports and passes'
check_contains "$output" 'cgroup peak memory 3145728 bytes' 'the job peak is the one it read'
check_contains "$output" 'read 6144 bytes' 'the read bytes are summed over the cgroup devices'
check_contains "$output" 'wrote 9216 bytes' 'the written bytes are summed over the cgroup devices'

# A v1 hierarchy has no v2 group, and a mountinfo path escaping whitespace
# names an ancestor: both are unknown, and neither is guessed.
printf '1:memory:/runner/job\n' > "$SANDBOX/proc/self/cgroup"
output="$(report "$SANDBOX/proc")"; rc=$?
check_eq "$rc" 0 'a cgroup v1 host reports and passes'
check_contains "$output" 'cgroup peak memory unknown' 'a v1 hierarchy leaves the peak unknown'
cp "$SANDBOX/proc-cgroup" "$SANDBOX/proc/self/cgroup"
printf '1 2 0:1 /\\040runner %s/cgroup2 rw - cgroup2 cgroup2 rw\n' "$SANDBOX" > "$SANDBOX/proc/self/mountinfo"
output="$(report "$SANDBOX/proc")"; rc=$?
check_eq "$rc" 0 'an escaped mount path reports and passes'
check_contains "$output" 'cgroup peak memory unknown' 'an escaped mount path leaves the peak unknown'

finish report-peak-memory
