# shellcheck shell=bash
# The peak of this process's cgroup v2, in MiB; unknown on unsupported hosts.
# Arguments permit isolated fixtures without changing the host's cgroup.
flth_host_memory_peak() {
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
    case "$bytes" in '' | *[!0-9]*) echo unknown ;; *) awk -v bytes="$bytes" 'BEGIN { printf "%.0f\n", bytes / 1048576 }' ;; esac
}
