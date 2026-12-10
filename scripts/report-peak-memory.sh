#!/usr/bin/env bash
# Report what the runner job held: the cgroup v2 memory high-water mark
# without rounding away small overruns of the budget (#642), and the disk it
# read and wrote, which is the number a badly behaved pipeline shows in.
#
# cgroup v2 has no peak for I/O: `io.stat` counts every byte since the
# cgroup was made, which for a job's own cgroup is the job. So the I/O is
# the total at the end, and the memory is the peak, which is what each one
# can actually offer.
#
# A HOST WITH NO /proc HAS NO CGROUP TO READ, and macOS is the runner this
# pipeline also runs on: nothing there is a cgroup v2 file, so every figure
# is unknown and the step still reports -- `awk: can't open file
# /proc/self/cgroup` failed job 148611817829's report step (macos-host, run
# 48427642008) and would fail every macOS job this workflow gains.
#
# A TREE THAT CANNOT BE MEASURED IS UNKNOWN TOO: macOS's `du` has no `-b`
# and answers `du: illegal option -- b` with 64, which `pipefail` made this
# step's status -- run 48433496309's `unit (VM-free, macOS arm64)` failed
# every check for it. `du -sk`, the 1 KiB blocks every `du` has, is the size
# in blocks on disk; where even that fails the workspace is unknown.
#
# JOB_REPORT_PROC names the proc tree the cgroup is read from; the tests
# point it at a fake one, as JOB_MEMORY_CGROUP does for the sampler.
set -euo pipefail

proc="${JOB_REPORT_PROC:-/proc}"

group=
# An absent /proc/self/cgroup is macOS, not a failure: awk would exit 2 on it.
if [[ -r "$proc/self/cgroup" ]]; then
    group="$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' "$proc/self/cgroup" 2>/dev/null)" || group=
fi
root=
mount=
if [[ -r "$proc/self/mountinfo" ]]; then
    read -r root mount < <(awk '/ - cgroup2 / { print $4, $5; exit }' "$proc/self/mountinfo") || true
fi

peak=unknown
read_bytes=unknown
written_bytes=unknown
relative=
# mountinfo escapes whitespace and backslashes. Reject escaped paths and
# parent traversal so a namespaced runner cannot report an ancestor's peak.
if [[ -n "$group" && -n "$root" && -n "$mount" &&
      "$group$root$mount" != *\\* && "$group/" != *'/../'* ]]; then
    if [[ "$root" == / ]]; then
        relative=$group
    elif [[ "$group" == "$root" ]]; then
        relative=/
    elif [[ "$group" == "$root/"* ]]; then
        relative=${group#"$root"}
    fi
fi

if [[ -n "$relative" ]]; then
    # The job's own I/O, summed over every device its cgroup recorded.
    read_bytes=0
    written_bytes=0
    if io="$(cat "$mount${relative%/}/io.stat" 2>/dev/null)"; then
        for field in $io; do
            case "$field" in
                rbytes=*) read_bytes=$((read_bytes + ${field#rbytes=})) ;;
                wbytes=*) written_bytes=$((written_bytes + ${field#wbytes=})) ;;
            esac
        done
    fi
    if read -r bytes 2>/dev/null <"$mount${relative%/}/memory.peak" &&
        [[ "$bytes" =~ ^[0-9]+$ ]]; then
        peak="$bytes bytes"
    fi
fi

# The workspace's own size, which a job that wrote a 3 GiB fixture tree
# shows in and a job that read nothing does not.
held=
if [[ -n "${GITHUB_WORKSPACE:-}" && -d "$GITHUB_WORKSPACE" ]]; then
    held="$(du -sk "$GITHUB_WORKSPACE" 2>/dev/null | cut -f1)" || held=
    if [[ "$held" =~ ^[0-9]+$ ]]; then
        held=$((held * 1024))
    else
        held=
    fi
fi

printf '%s: cgroup peak memory %s; read %s; wrote %s; workspace %s bytes\n' \
    "${GITHUB_JOB:-unknown}" "$peak" \
    "$([[ "$read_bytes" = unknown ]] && echo unknown || echo "$read_bytes bytes")" \
    "$([[ "$written_bytes" = unknown ]] && echo unknown || echo "$written_bytes bytes")" \
    "${held:-unknown}" |
    tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
