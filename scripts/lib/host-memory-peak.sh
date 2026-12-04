# shellcheck shell=bash
# The exact peak of this process’s cgroup v2, or unknown on unsupported hosts.
# Arguments permit isolated fixtures without changing the host's cgroup.
flth_host_memory_peak_bytes() {
    local cgroup_file="${1:-/proc/self/cgroup}" mount_file="${2:-/proc/self/mountinfo}"
    local group mount root relative bytes
    group="$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' "$cgroup_file" 2>/dev/null)" || group=""
    [ -n "$group" ] || { echo unknown; return; }
    # The mount's root can be a subtree of the hierarchy. Paths containing
    # escaped whitespace are left unknown rather than reading the wrong group.
    read -r root mount <<EOF_MOUNT
$(awk '$0 ~ / - cgroup2 / { print $4, $5; exit }' "$mount_file" 2>/dev/null)
EOF_MOUNT
    case "$root$mount$group" in *\\* | *' '..*) echo unknown; return ;; esac
    if [ -z "$root" ] || [ -z "$mount" ]; then
        echo unknown
        return
    fi
    if [ "$root" = / ]; then
        relative="$group"
    elif [ "$group" = "$root" ]; then
        relative=""
    else
        case "$group" in "$root"/*) relative="${group#"$root"}" ;; *) echo unknown; return ;; esac
    fi
    bytes="$(cat "$mount$relative/memory.peak" 2>/dev/null)" || bytes=""
    case "$bytes" in '' | *[!0-9]*) echo unknown ;; *) printf '%s\n' "$bytes" ;; esac
}


# The per-run report uses MiB. Keep an exact value for the CI ceiling.
flth_host_memory_peak() {
    local bytes
    bytes="$(flth_host_memory_peak_bytes "$@")"
    case "$bytes" in
        unknown) echo unknown ;;
        *) awk -v bytes="$bytes" 'BEGIN { printf "%.0f\n", bytes / 1048576 }' ;;
    esac
}

# A dedicated runner pod must supply its job peak and fit in its 4 GiB budget.
# Other runners still report the peak of the cgroup available to the job.
flth_report_ci_job_memory() {
    local required="$1" bytes ceiling=4294967296
    shift
    bytes="$(flth_host_memory_peak_bytes "$@")"
    printf 'flth-job-memory: peak_bytes=%s budget_bytes=%s enforced=%s\n' "$bytes" "$ceiling" "$required"
    [ "$required" = 1 ] || return 0
    if [ "$bytes" = unknown ]; then
        echo 'flth-job-memory: the runner pod requires a readable cgroup v2 memory.peak' >&2
        return 1
    fi
    if [ "$bytes" -gt "$ceiling" ]; then
        echo 'flth-job-memory: the measured peak exceeds the 4 GiB job budget' >&2
        return 1
    fi
}
