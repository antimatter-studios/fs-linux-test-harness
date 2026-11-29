#!/usr/bin/env bash
# The job's cgroup peak is read from its own v2 hierarchy, never the host's.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$REPO/scripts/lib/host-memory-peak.sh"
new_sandbox
mkdir -p "$SANDBOX/cgroup/job"
printf '0::/runner/job\n' > "$SANDBOX/cgroups"
printf '1 2 0:1 /runner %s/cgroup rw - cgroup2 cgroup rw\n' "$SANDBOX" > "$SANDBOX/mountinfo"
printf '3145728\n' > "$SANDBOX/cgroup/job/memory.peak"
peak() { flth_host_memory_peak "$SANDBOX/cgroups" "$SANDBOX/mountinfo"; }
check_eq "$(peak)" 3 'a subtree mount resolves the job peak in MiB'
printf '0::/other/job\n' > "$SANDBOX/cgroups"
check_eq "$(peak)" unknown 'a group outside the mount is unknown'
printf '0::/runner/job\n' > "$SANDBOX/cgroups"
printf 'invalid\n' > "$SANDBOX/cgroup/job/memory.peak"
check_eq "$(peak)" unknown 'a malformed peak is unknown'
printf '1:memory:/job\n' > "$SANDBOX/cgroups"
check_eq "$(peak)" unknown 'a v1 hierarchy is unknown'
check_eq "$(flth_host_memory_peak "$SANDBOX/missing" "$SANDBOX/mountinfo")" unknown 'an absent cgroup file is unknown'
finish host-memory-peak
