# shellcheck shell=bash
#
# lib/apt.sh — apt-get for setting up a CI runner, bounded (#77).
#
# Sourced, never executed. On 2026-10-22 a stalled package mirror held
# ci-setup-linux.sh's QEMU group for up to 26 minutes, printing nothing,
# and cancelled fixture jobs with their budget spent. A stall is one
# runner's, not the mirror's: in merge-queue run 40013652597 the debian-12
# smoke job installed QEMU in 42 s while the debian-13 one passed 600 s, and
# a healthy install takes 40 to 55 s. So each call:
#
#   - retries a failed fetch, and gives up on a connection that goes
#     silent, through apt's own Acquire::Retries and Acquire::http(s)::Timeout;
#   - bounds each attempt with `timeout`, FLTH_APT_TIMEOUT seconds (240 by
#     default), and makes FLTH_APT_ATTEMPTS attempts (3): a fresh attempt
#     opens fresh connections, and what the last one fetched stays in apt's
#     cache. An attempt cut off mid-install leaves dpkg interrupted, which
#     apt refuses to run past, so the next one runs `dpkg --configure -a`
#     first;
#   - keeps apt-get's output, and prints its tail when the last attempt
#     fails, so the log says what it was waiting on;
#   - prints a line before each attempt and one, with its duration, when it
#     ends, so a stall shows in the log where it is;
#   - leaves a stalled Ubuntu mirror behind (#200). A stall that outlasted
#     every fresh attempt on the same mirror failed six CI runs in eight
#     hours, so after a stall the next attempt points the Ubuntu mirror in
#     FLTH_APT_SOURCES at the next of FLTH_APT_MIRRORS, fetches the package
#     index from it, and tries again there. Security updates keep their own
#     host. A stall on every attempt names each mirror it tried, in order;
#   - waits between attempts when no other mirror is left to try (#304): an
#     index with no candidate for a package, and no mirror list to move to, is
#     fetched again after FLTH_APT_RETRY_WAIT seconds times the attempt before
#     it, rather than at once, and the failure names the sources it fetched;
#   - takes an index that did not all download for one that is not done (#218).
#     apt-get update exits 0 having ignored index files it could not fetch, and an
#     install from those lists finds none of the packages it was asked for, on
#     every retry, because each reuses them. So an update that says so is treated
#     as a stall, and an install first asks apt-cache for a candidate for each
#     package: one with none fetches the next mirror's index before it installs.
#
# Environment:
#   FLTH_APT_SOURCES   the Ubuntu source lists to read and rewrite (default:
#                      the runner's /etc/apt/sources.list.d/ubuntu.sources)
#   FLTH_APT_MIRRORS   the Ubuntu mirrors to move to, in order (default:
#                      http://archive.ubuntu.com/ubuntu/ and
#                      http://mirrors.edge.kernel.org/ubuntu/)
#   FLTH_APT_RETRY_WAIT
#                      the seconds one step of the wait before a retry with no
#                      other mirror to try (default 30); the wait before
#                      attempt n is n-1 steps (#304)
#
#   flth_apt <what> <apt-get args...>
#       flth_apt "QEMU" install -y -qq qemu-system-x86 qemu-utils

FLTH_APT_OPTIONS=(-o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)

# The sources files that exist, one per line. Every helper here returns 0
# whatever it finds: ci-setup-linux.sh runs under `set -e`, and a search
# that found nothing once ended its setup step there, printing nothing.
flth_apt_sources() {
    local f
    for f in ${FLTH_APT_SOURCES:-/etc/apt/sources.list.d/ubuntu.sources}; do
        if [ -f "$f" ]; then printf '%s\n' "$f"; fi
    done
    return 0
}

# The Ubuntu mirror the sources name now: the first archive URI, from a
# deb822 `URIs:` field or a one-line `deb` entry, that is not the security
# host. GitHub's runner image names a mirror list there, `mirror+file:` a
# file of mirrors, and that URI is the mirror too. Empty when there is none,
# and then nothing switches.
flth_apt_mirror() {
    local files
    files="$(flth_apt_sources)"
    [ -n "$files" ] || return 0
    # shellcheck disable=SC2086  # one path per line, none with spaces
    awk '
        /^[[:space:]]*#/ { next }
        $1 == "URIs:" { for (i = 2; i <= NF; i++) if (keep($i)) { print $i; exit } next }
        $1 == "deb" {
            i = 2
            if ($2 ~ /^\[/) { while (i <= NF && $i !~ /\]$/) i++; i++ }
            if (i <= NF && keep($i)) { print $i; exit }
        }
        function keep(u) { return u !~ /:\/\/security\.ubuntu\.com/ }
    ' $files || true
}

# How a log names <mirror>: a mirror list with the first mirror it tries.
flth_apt_mirror_name() {
    local first=""
    case "$1" in
        mirror+file:*)
            first="$(awk 'NF && $1 !~ /^#/ { print $1; exit }' "${1#mirror+file:}" 2>/dev/null || true)"
            ;;
    esac
    printf '%s%s\n' "$1" "${first:+ ($first first)}"
}

# The mirror after <current>: the first of FLTH_APT_MIRRORS that is neither
# it nor one already tried (<tried>, space-separated).
flth_apt_next_mirror() {
    local current="$1" tried="$2" m
    for m in ${FLTH_APT_MIRRORS:-http://archive.ubuntu.com/ubuntu/ http://mirrors.edge.kernel.org/ubuntu/}; do
        [ "$m" = "$current" ] && continue
        case " $tried " in *" $m "*) continue ;; esac
        printf '%s\n' "$m"
        return 0
    done
}

# Point every sources file's <from> at <to>. Written through a copy, so the
# file keeps its owner and mode, and with no `sed -i`, which BSD and GNU
# spell differently.
flth_apt_switch_mirror() {
    local from="$1" to="$2" f tmp
    tmp="$(mktemp)" || return 1
    while IFS= read -r f; do
        awk -v from="$from" -v to="$to" '{
            out = ""; s = $0
            while ((i = index(s, from)) > 0) { out = out substr(s, 1, i - 1) to; s = substr(s, i + length(from)) }
            print out s
        }' "$f" > "$tmp" && sudo cp "$tmp" "$f"
    done < <(flth_apt_sources)
    rm -f "$tmp"
}

# The packages an install names that the scoped index has no candidate for.
# Use the same options as the calling flth_apt, including its source scope.
flth_apt_missing() {
    local pkg policy missing=""
    local -a pkgs=()
    shift
    # A version or release pinned to a name (`vagrant=2.4.9-*`) is the name's.
    for pkg in "$@"; do
        case "$pkg" in -*) ;; *) pkg="${pkg%%=*}"; pkgs+=("${pkg%%/*}") ;; esac
    done
    [ "${#pkgs[@]}" -gt 0 ] || return 0
    policy="$(apt-cache policy "${pkgs[@]}" "${apt_options[@]}" 2>/dev/null || true)"
    for pkg in "${pkgs[@]}"; do
        printf '%s\n' "$policy" | awk -v want="$pkg:" '
            $0 == want { inside = 1; next }
            /^[^ ]/ { inside = 0 }
            inside && $1 == "Candidate:" && $2 != "(none)" { found = 1 }
            END { exit !found }' || missing="${missing:+$missing }$pkg"
    done
    printf '%s\n' "$missing"
}

# An apt-get run whose index files did not all download, from what it printed.
flth_apt_index_incomplete() { grep -qE 'Some index files failed to download|^(W|E): Failed to fetch' "$1"; }

flth_apt() {
    local what="$1" limit="${FLTH_APT_TIMEOUT:-240}" attempts="${FLTH_APT_ATTEMPTS:-3}"
    local attempt=1 start rc log mirror name="" next tried="" named="" refresh="" missing="" incomplete="" refresh_done="" wait from
    local -a apt_options=("${FLTH_APT_OPTIONS[@]}")
    if [ -n "${FLTH_APT_SOURCE_PARTS:-}" ]; then
        # A scoped update must preserve the lists fetched by the other scope.
        apt_options+=(
            -o "Dir::Etc::sourcelist=${FLTH_APT_SOURCE_LIST:--}"
            -o "Dir::Etc::sourceparts=$FLTH_APT_SOURCE_PARTS"
            -o APT::Get::List-Cleanup=false
            -o APT::Update::Error-Mode=any
        )
    fi
    shift
    log="$(mktemp)" || return 1
    mirror="$(flth_apt_mirror)"
    while :; do
        [ -z "$mirror" ] || name="$(flth_apt_mirror_name "$mirror")"
        echo "apt: $what: apt-get $1, attempt $attempt of $attempts, at most $limit s${mirror:+, from $name}"
        tried="${tried:+$tried }$mirror"
        [ -z "$mirror" ] || named="${named:+$named, then }$name"
        start=$SECONDS
        rc=0
        incomplete=""
        refresh_done=""
        missing=""
        # What this attempt printed, and nothing of the last one's.
        : > "$log"
        if [ -n "$refresh" ]; then
            # A new mirror's package index, before an install can use it.
            timeout --kill-after=30 "$limit" \
                sudo DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" update -qq > "$log" 2>&1 ||
                rc=$?
            refresh=""
            refresh_done=1
        fi
        if [ -n "$refresh_done" ] && { [ "$rc" -eq 0 ] || [ "$rc" -eq 100 ]; } && flth_apt_index_incomplete "$log"; then
            rc=100
            incomplete=1
        fi
        if [ "$rc" -eq 0 ] && [ "$1" = install ]; then
            missing="$(flth_apt_missing "$@")"
            if [ -n "$missing" ]; then
                echo "apt: $what: the package index has no candidate for $missing"
                rc=100
                incomplete=1
            fi
        fi
        if [ "$rc" -eq 0 ] && [ "$1" = install ]; then
            # Only the download is bounded: a mirror can stall, but unpacking
            # and configuring are local work, and a timeout that cuts dpkg off
            # leaves it interrupted, which no later attempt recovers from when
            # the killed dpkg outlives the sudo that started it.
            timeout --kill-after=30 "$limit" \
                sudo DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" "$@" --download-only >> "$log" 2>&1 ||
                rc=$?
            # shellcheck disable=SC2024  # the log is this script's, written as its user, not root's
            [ "$rc" -ne 0 ] ||
                sudo DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" "$@" >> "$log" 2>&1 ||
                rc=$?
        elif [ "$rc" -eq 0 ]; then
            timeout --kill-after=30 "$limit" \
                sudo DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" "$@" >> "$log" 2>&1 ||
                rc=$?
        fi
        if [ "$1" = update ] && { [ "$rc" -eq 0 ] || [ "$rc" -eq 100 ]; } && flth_apt_index_incomplete "$log"; then
            rc=100
            incomplete=1
        fi
        if [ "$rc" -eq 0 ]; then
            echo "apt: $what: done in $((SECONDS - start)) s"
            rm -f "$log"
            return 0
        fi
        if [ -n "$incomplete" ]; then
            [ -n "$missing" ] || echo "apt: $what: apt-get update did not download every index"
        else
            case "$rc" in
                124 | 137) echo "apt: $what: apt-get $1 did not finish within $limit s" ;;
                *) echo "apt: $what: apt-get $1 failed (exit $rc)" ;;
            esac
        fi
        [ "$attempt" -lt "$attempts" ] || break
        attempt=$((attempt + 1))
        timeout --kill-after=30 "$limit" \
            sudo DEBIAN_FRONTEND=noninteractive dpkg --configure -a >> "$log" 2>&1 || true
        if [ -n "$incomplete" ] || [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
            next="$(flth_apt_next_mirror "$mirror" "$tried")"
            if [ -n "$mirror" ] && [ -n "$next" ]; then
                if [ -n "$incomplete" ]; then
                    echo "apt: $what: the index from $name is incomplete; the next attempt uses $next"
                else
                    echo "apt: $what: the mirror $name stalled; the next attempt uses $next"
                fi
                flth_apt_switch_mirror "$mirror" "$next"
                mirror="$next"
                [ "$1" = update ] || refresh=1
            elif [ -n "$incomplete" ]; then
                # No other mirror to try: the same index is fetched again, after
                # a wait that grows with each attempt (#304).
                wait=$((${FLTH_APT_RETRY_WAIT:-30} * (attempt - 1)))
                echo "apt: $what: the index has no other mirror to try; waiting $wait s before attempt $attempt of $attempts"
                sleep "$wait"
                [ "$1" = update ] || refresh=1
            fi
        fi
    done
    echo "ci-setup-linux: the last lines apt-get printed for $what:" >&2
    tail -n 20 "$log" >&2
    rm -f "$log"
    case "$rc" in
        124 | 137)
            echo "ci-setup-linux: apt-get $1 for $what did not finish within $limit s in $attempts attempts: a package mirror stalled${named:+: $named}" >&2
            return 1
            ;;
        *)
            from="${named:-$(flth_apt_sources | tr '\n' ' ')}"
            echo "ci-setup-linux: apt-get $1 for $what failed (exit $rc) in $attempts attempts${from:+; the index came from ${from% }}" >&2
            return "$rc"
            ;;
    esac
}
