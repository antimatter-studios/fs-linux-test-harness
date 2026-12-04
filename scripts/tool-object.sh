#!/usr/bin/env bash
#
# tool-object.sh -- anything a script installs, built once and used by every runner.
#
#   tool-object.sh key <recipe>           the object's key
#   tool-object.sh get <recipe> <dest>    make <dest> hold the tools: mounted, restored or built
#   tool-object.sh publish <recipe>       build the object and publish it (pushes to main only)
#
# A RECIPE is a bash script run as `bash <recipe> <dest>`, which installs everything into
# <dest> and nowhere else. Its header names what else the object depends on:
#
#   # tool-object: name <name>            required
#   # tool-object: version <what> <v>     any number
#   # tool-object: file <path>            a file it reads, relative to the recipe
#   # tool-object: env <NAME>             a variable passed through to it, and into the key
#   # tool-object: weekly                 what it installs changes by itself: a new key each ISO week
#
# A recipe runs with a fixed PATH, an empty HOME and, of the job's environment, only TMPDIR,
# the proxy and certificate settings and the variables it names. The named ones are in the
# key. The proxy and certificate settings are not: they decide whom a download is asked
# from, so a recipe checks what it downloads against a pinned hash where it can. What the
# host has installed on the fixed PATH is not in the key either.
#
# THE KEY is the SHA-256 of the format number, the recipe's content, the content of every
# file it names, its version lines, the variables it names, the week if it is weekly, the
# architecture and the base OS release. The same
# inputs give the same key on every runner; a new version is a new key.
#
# WHERE AN OBJECT COMES FROM, in this order:
#   mounted   TOOL_OBJECT_MOUNTS/<key>/{tree,seal}: a host folder bind-mounted read-only;
#             <dest> becomes a link to it, and nothing is written out.
#             TOOL_OBJECT_MOUNTS/<key>.{image,seal}: an image mounted on <dest> by
#             TOOL_OBJECT_MOUNT_COMMAND <image> <dest>; without that command, not used.
#   restored  TOOL_OBJECT_CACHE/<key>/{tree.tar,seal}: the archive is hashed, then unpacked.
#   built     the recipe runs, as it would without any of this.
#
# WHO MAY WRITE IS WHERE THE TRUST COMES FROM. A seal shows damage, not authorship: whoever
# can write an object can seal it. So a mount counts only if it is mounted read-only, owned
# by root, with no write bit and no mount inside (Linux; elsewhere it is not used), and a
# cache folder only if this job cannot write it, or it is the job's own folder under
# RUNNER_TEMP, writable by nobody else (what actions/cache restores into).
#
# PUBLISHING needs TOOL_OBJECT_PUBLISH=1 and a push to refs/heads/main as GitHub names
# them; unset is no. It builds into a directory of its own, hashes and archives that, and
# takes the name in one rename, so nothing can change it between the build and the seal,
# and a publisher that dies leaves nothing in the way of the next.
set -uo pipefail

TOOL_OBJECT_FORMAT=2
# What every recipe runs with, whatever the job's PATH says. The format number covers it.
TOOL_OBJECT_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
TOOL_OBJECT_MOUNTS="${TOOL_OBJECT_MOUNTS:-/opt/tool-objects}"
TOOL_OBJECT_CACHE="${TOOL_OBJECT_CACHE:-}"
# For the tests, which are not root and mount nothing. Whoever sets a job's environment
# runs its commands already, so these give nobody anything.
TOOL_OBJECT_OWNER="${TOOL_OBJECT_OWNER:-0}"
TOOL_OBJECT_MOUNTINFO="${TOOL_OBJECT_MOUNTINFO:-/proc/self/mountinfo}"

say() { printf 'tool-object: %s\n' "$*" >&2; }
die() { say "$*"; exit 1; }

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

header() { sed -n "s/^# tool-object: $2 //p" "$1"; }

base_os() {
    if [ -n "${TOOL_OBJECT_OS:-}" ]; then printf '%s\n' "$TOOL_OBJECT_OS"; return; fi
    if [ -r /etc/os-release ]; then
        # A rolling release has no VERSION_ID; its codename is the release then.
        # shellcheck source=/dev/null
        (. /etc/os-release && printf '%s-%s\n' "${ID:?}" "${VERSION_ID:-${VERSION_CODENAME:?}}")
    elif command -v sw_vers >/dev/null 2>&1; then
        printf 'macos-%s\n' "$(sw_vers -productVersion | cut -d. -f1)"
    else
        die "cannot tell the base OS release; set TOOL_OBJECT_OS"
    fi
}

object_name() {
    local name
    name="$(header "$1" name | head -n 1)"
    case "$name" in '' | *[!A-Za-z0-9._-]*) die "$1 names no object: '# tool-object: name <name>'" ;; esac
    printf '%s\n' "$name"
}

object_key() {
    local recipe="$1" dir file os
    [ -f "$recipe" ] || die "no such recipe: $recipe"
    object_name "$recipe" >/dev/null || exit 1
    dir="$(dirname "$recipe")"
    os="$(base_os)" || exit 1
    while IFS= read -r file; do
        [ -z "$file" ] || [ -f "$dir/$file" ] || die "$recipe names a file that is not there: $file"
    done <<<"$(header "$recipe" file)"
    {
        printf 'format %s\narch %s\nos %s\n' "$TOOL_OBJECT_FORMAT" "${TOOL_OBJECT_ARCH:-$(uname -m)}" "$os"
        printf 'recipe %s\n' "$(sha < "$recipe")"
        header "$recipe" version | LC_ALL=C sort | sed 's/^/version /'
        header "$recipe" env | LC_ALL=C sort | while IFS= read -r file; do
            [ -n "$file" ] && printf 'env %s=%s\n' "$file" "${!file-}"
        done
        if grep -qx '# tool-object: weekly' "$recipe"; then
            printf 'week %s\n' "${TOOL_OBJECT_WEEK:-$(date -u +%G-W%V)}"
        fi
        header "$recipe" file | LC_ALL=C sort | while IFS= read -r file; do
            [ -n "$file" ] && printf 'file %s %s\n' "$file" "$(sha < "$dir/$file")"
        done
    } | sha
}

# What a tree may hold: directories, files without setuid or setgid, and links that end
# inside it. Anything else is no tool, and is not published or used.
tree_safe() {
    local odd link
    odd="$(find "$1" ! -type f ! -type d ! -type l | head -n 1)"
    [ -z "$odd" ] || { say "refused $odd: a pipe, socket or device"; return 1; }
    odd="$(find "$1" -type f \( -perm -4000 -o -perm -2000 \) | head -n 1)"
    [ -z "$odd" ] || { say "refused $odd: setuid or setgid"; return 1; }
    while IFS= read -r link; do
        [ -z "$link" ] || perl -MCwd=realpath -e '
            my ($root, $link) = map { scalar realpath($_) } @ARGV;
            exit !(defined $root && defined $link && index("$link/", "$root/") == 0)' "$1" "$link" ||
            { say "refused $link: a link that leads outside the tool, or nowhere"; return 1; }
    done <<<"$(find "$1" -type l)"
}

# What a tree holds: every directory, file content and executable bit, and link target.
# Owners and times are left out: they differ between runners and change nothing.
tree_hash() {
    tree_safe "$1" || return 1
    (
        cd "$1" || exit 1
        {
            find . -type d | LC_ALL=C sort | sed 's/^/D /'
            find . -type f -perm -u+x | LC_ALL=C sort | sed 's/^/X /'
            find . -type f -print0 | LC_ALL=C sort -z |
                if command -v sha256sum >/dev/null 2>&1; then xargs -0 sha256sum; else xargs -0 shasum -a 256; fi
            find . -type l | LC_ALL=C sort | while IFS= read -r link; do printf 'L %s %s\n' "$link" "$(readlink "$link")"; done
        } | sha
    )
}

owner_of() { stat -c %u "$1" 2>/dev/null || stat -f %u "$1"; }

# read_only <path>: on a read-only mount, with nothing mounted below, everything in it
# owned by root and carrying no write bit.
read_only() {
    local path options odd
    path="$(perl -MCwd=realpath -e 'print realpath($ARGV[0]) // ""' "$1")"
    { [ -n "$path" ] && [ -r "$TOOL_OBJECT_MOUNTINFO" ]; } || { say "refused $1: cannot tell how it is mounted"; return 1; }
    # The options of the deepest mount holding it (the last one wins over what it hides).
    options="$(awk -v p="$path" '
        index(p "/", ($5 == "/" ? "" : $5) "/") == 1 && length($5) >= n { n = length($5); o = $6 }
        END { print o }' "$TOOL_OBJECT_MOUNTINFO")"
    case ",$options," in *,ro,*) ;; *) say "refused $1: it is not mounted read-only"; return 1 ;; esac
    awk -v p="$path/" 'index($5, p) == 1 { found = 1 } END { exit found }' "$TOOL_OBJECT_MOUNTINFO" ||
        { say "refused $1: something is mounted inside it"; return 1; }
    odd="$(find "$path" ! -type l \( -perm -200 -o -perm -020 -o -perm -002 -o ! -user "$TOOL_OBJECT_OWNER" \) | head -n 1)"
    [ -z "$odd" ] || { say "refused $1: $odd can be written, or is not root's"; return 1; }
}

# A cache folder whose writers are known: none from this job, or this job alone.
cache_trusted() {
    local dir temp
    [ -w "$1" ] || return 0
    dir="$(cd "$1" && pwd -P)" || return 1
    if [ -n "${RUNNER_TEMP:-}" ] && temp="$(cd "$RUNNER_TEMP" && pwd -P)"; then
        case "$dir/" in
            "$temp"/*)
                [ "$(owner_of "$dir")" = "$(id -u)" ] &&
                    [ -z "$(find "$dir" -prune \( -perm -020 -o -perm -002 \))" ] && return 0
                ;;
        esac
    fi
    say "refused $1: this job can write it and it is not the job's own folder under RUNNER_TEMP"
    return 1
}

# entry_trusted <path>...: an object's own folder and files, each judged for itself: no
# link, no write bit for group or others, and if this job can write it (or owns it, and so
# could make it writable), it is the job's own under RUNNER_TEMP.
entry_trusted() {
    local path temp='' real
    [ -z "${RUNNER_TEMP:-}" ] || temp="$(cd "$RUNNER_TEMP" 2>/dev/null && pwd -P)"
    for path in "$@"; do
        [ ! -L "$path" ] || { say "refused $path: it is a link"; return 1; }
        [ -e "$path" ] || { say "refused $path: it is not there, its writing did not finish"; return 1; }
        [ -z "$(find "$path" -prune \( -perm -020 -o -perm -002 \))" ] ||
            { say "refused $path: group or others can write it"; return 1; }
        if [ -w "$path" ] || [ "$(owner_of "$path")" = "$(id -u)" ]; then
            real="$(cd "$(dirname "$path")" && pwd -P)/${path##*/}" || return 1
            { [ -n "$temp" ] && [ "${real#"$temp"/}" != "$real" ] && [ "$(owner_of "$path")" = "$(id -u)" ]; } ||
                { say "refused $path: this job can write it and it is not the job's own under RUNNER_TEMP"; return 1; }
        fi
    done
}

# seal_says <seal> <key>: the sealed hashes (of the tree, and of its archive), or why the
# seal does not count.
seal_says() {
    local format="" key="" sum="" archive=""
    [ -f "$1" ] || { say "refused $1: no seal, its writing did not finish"; return 1; }
    read -r format key sum archive < "$1" || true
    [ "$format" = "$TOOL_OBJECT_FORMAT" ] || { say "refused $1: format '$format', not $TOOL_OBJECT_FORMAT"; return 1; }
    [ "$key" = "$2" ] || { say "refused $1: sealed for another key"; return 1; }
    [ -n "$sum" ] || { say "refused $1: no hash"; return 1; }
    printf '%s %s\n' "$sum" "$archive"
}

report() { say "$1 $2: $3, wrote $4 bytes"; }
bytes_of() { echo $(($(du -sk "$1" | cut -f1) * 1024)); }

from_mounted_folder() {
    local name="$1" key="$2" dest="$3" dir sum
    dir="$TOOL_OBJECT_MOUNTS/$key"
    [ -d "$dir" ] || return 1
    { [ ! -L "$dir" ] && [ ! -L "$dir/seal" ] && [ ! -L "$dir/tree" ]; } ||
        { say "refused $dir: it, its seal or its tree is a link"; return 1; }
    sum="$(seal_says "$dir/seal" "$key")" || return 1
    sum="${sum%% *}"
    [ -d "$dir/tree" ] || { say "refused $dir: no tree"; return 1; }
    read_only "$dir" || return 1
    [ "$(tree_hash "$dir/tree")" = "$sum" ] || { say "refused $dir: its contents are not the sealed ones"; return 1; }
    ln -s "$dir/tree" "$dest" || return 1
    report "$name" "${key:0:12}" "mounted from $dir" 0
}

from_mounted_image() {
    local name="$1" key="$2" dest="$3" image sum
    image="$TOOL_OBJECT_MOUNTS/$key.image"
    [ -f "$image" ] || return 1
    { [ ! -L "$image" ] && [ ! -L "$TOOL_OBJECT_MOUNTS/$key.seal" ]; } ||
        { say "refused $image: it or its seal is a link"; return 1; }
    sum="$(seal_says "$TOOL_OBJECT_MOUNTS/$key.seal" "$key")" || return 1
    sum="${sum%% *}"
    read_only "$image" && read_only "$TOOL_OBJECT_MOUNTS/$key.seal" || return 1
    [ "$(sha < "$image")" = "$sum" ] || { say "refused $image: it is not the sealed image"; return 1; }
    [ -n "${TOOL_OBJECT_MOUNT_COMMAND:-}" ] ||
        { say "$image is there, but TOOL_OBJECT_MOUNT_COMMAND names nothing to mount it"; return 1; }
    mkdir "$dest" || return 1
    "$TOOL_OBJECT_MOUNT_COMMAND" "$image" "$dest" || { rmdir "$dest" 2>/dev/null; return 1; }
    report "$name" "${key:0:12}" "mounted from $image" 0
}

# cache_unpack <dir> <key> <into>: <into>, an empty folder, gets the object at <dir> if its
# folder and files are trusted and it is what its seal says.
cache_unpack() {
    local dir="$1" key="$2" into="$3" sums
    entry_trusted "$dir" || return 1
    sums="$(seal_says "$dir/seal" "$key")" || return 1
    entry_trusted "$dir/seal" "$dir/tree.tar" || return 1
    # Before anything of it is unpacked.
    [ "$(sha < "$dir/tree.tar")" = "${sums#* }" ] || { say "refused $dir: its archive is not the sealed one"; return 1; }
    tar -xf "$dir/tree.tar" -C "$into" 2>/dev/null || { say "refused $dir: its archive does not unpack"; return 1; }
    [ "$(tree_hash "$into")" = "${sums%% *}" ] || { say "refused $dir: its contents are not the sealed ones"; return 1; }
}

from_cache() {
    local name="$1" key="$2" dest="$3" dir work
    [ -n "$TOOL_OBJECT_CACHE" ] || return 1
    dir="$TOOL_OBJECT_CACHE/$key"
    { [ -e "$dir" ] || [ -L "$dir" ]; } || return 1
    cache_trusted "$TOOL_OBJECT_CACHE" || return 1
    work="$(mktemp -d "$dest.restoring.XXXXXX")" || return 1
    if cache_unpack "$dir" "$key" "$work" && mv "$work" "$dest"; then
        report "$name" "${key:0:12}" "restored from the cache" "$(bytes_of "$dest")"
        return 0
    fi
    rm -rf "${work:?}"
    return 1
}

# run_recipe <recipe> <dest>: with nothing of the job's environment but what is named here.
run_recipe() {
    local recipe="$1" dest="$2" home name rc=0
    local -a keep=()
    home="$(mktemp -d)" || return 1
    for name in TMPDIR http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY SSL_CERT_FILE \
        $(header "$recipe" env); do
        [ -z "${!name+set}" ] || keep+=("$name=${!name}")
    done
    /usr/bin/env -i HOME="$home" LANG=C PATH="$TOOL_OBJECT_PATH" "${keep[@]+"${keep[@]}"}" bash "$recipe" "$dest" >&2 || rc=$?
    rm -rf "${home:?}"
    return "$rc"
}

build() {
    local recipe="$1" name="$2" key="$3" dest="$4"
    mkdir "$dest" || return 1
    if ! run_recipe "$recipe" "$dest"; then
        rm -rf "${dest:?}"
        say "$name: the recipe failed"
        return 1
    fi
    report "$name" "${key:0:12}" "built by running the recipe" "$(bytes_of "$dest")"
}

# Where a get came from, as a step output: "built" is when the workflow should publish.
told() { [ -z "${GITHUB_OUTPUT:-}" ] || printf 'source=%s\n' "$1" >> "$GITHUB_OUTPUT"; }

object_get() {
    local recipe="$1" dest="$2" name key
    key="$(object_key "$recipe")" || exit 1
    name="$(object_name "$recipe")"
    { [ ! -e "$dest" ] && [ ! -L "$dest" ]; } || die "$dest is already there"
    mkdir -p "$(dirname "$dest")" || exit 1
    if from_mounted_folder "$name" "$key" "$dest" || from_mounted_image "$name" "$key" "$dest"; then
        told mounted
    elif from_cache "$name" "$key" "$dest"; then
        told restored
    else
        build "$recipe" "$name" "$key" "$dest" && told built
    fi
}

may_publish() {
    [ "${TOOL_OBJECT_PUBLISH:-}" = 1 ] || { say "not publishing: TOOL_OBJECT_PUBLISH is not 1"; return 1; }
    [ "${GITHUB_EVENT_NAME:-}" = push ] ||
        { say "not publishing: the event is '${GITHUB_EVENT_NAME:-unset}', not push"; return 1; }
    [ "${GITHUB_REF:-}" = refs/heads/main ] ||
        { say "not publishing: the ref is '${GITHUB_REF:-unset}', which is not main"; return 1; }
}

object_publish() {
    local recipe="$1" name key dir made work sum rc=0
    key="$(object_key "$recipe")" || exit 1
    name="$(object_name "$recipe")"
    may_publish || exit 1
    [ -n "$TOOL_OBJECT_CACHE" ] || die "no TOOL_OBJECT_CACHE to publish to"
    dir="$TOOL_OBJECT_CACHE/$key"
    mkdir -p "$TOOL_OBJECT_CACHE" && chmod go-w "$TOOL_OBJECT_CACHE" || exit 1
    if [ -f "$dir/seal" ] || [ -L "$dir" ]; then
        # Left as it is only if a reader would take it: a damaged copy would stay for ever.
        made="$(mktemp -d)" || exit 1
        if cache_unpack "$dir" "$key" "$made"; then
            rm -rf "${made:?}"
            say "$name ${key:0:12}: already published, left as it is"
            return 0
        fi
        rm -rf "${made:?}"
        work="$(mktemp -d "$TOOL_OBJECT_CACHE/.damaged-$key.XXXXXX")" || exit 1
        mv "$dir" "$work/was" 2>/dev/null
        rm -rf "${work:?}"
    fi
    # Built here, by this process, in a directory only it knows: hashed and archived as built.
    made="$(mktemp -d)" || exit 1
    work="$(mktemp -d "$TOOL_OBJECT_CACHE/.publishing-$key.XXXXXX")" || exit 1
    chmod 755 "$work"
    mkdir "$made/tree" "$made/check" && run_recipe "$recipe" "$made/tree" &&
        sum="$(tree_hash "$made/tree")" && tar -cf "$work/tree.tar" -C "$made/tree" . &&
        tar -xf "$work/tree.tar" -C "$made/check" && [ "$(tree_hash "$made/check")" = "$sum" ] &&
        printf '%s %s %s %s\n' "$TOOL_OBJECT_FORMAT" "$key" "$sum" "$(sha < "$work/tree.tar")" > "$work/seal" &&
        chmod go-w "$work/tree.tar" "$work/seal" || rc=1
    rm -rf "${made:?}"
    [ "$rc" = 0 ] || { rm -rf "${work:?}"; die "$name: not published"; }
    # THERE IS NO CLAIM TO LEAVE BEHIND: the object is whole in its temporary directory
    # before it takes the name, in one rename. What is at the name without a seal is no
    # object (a copy cut short, an empty folder): it is moved aside, never written into.
    if [ -e "$dir" ] && [ ! -f "$dir/seal" ]; then
        mv "$dir" "$(mktemp -d "$TOOL_OBJECT_CACHE/.unsealed-$key.XXXXXX")/was" 2>/dev/null
    fi
    if [ ! -e "$dir" ]; then
        mv "$work" "$dir" 2>/dev/null
    fi
    # Another publisher took the name: mv then moved this one inside theirs, or not at all.
    if [ -e "$work" ] || [ -e "$dir/${work##*/}" ]; then
        rm -rf "${work:?}" "${dir:?}/${work##*/}"
        [ -f "$dir/seal" ] && { say "$name ${key:0:12}: another publisher was first, left as it is"; return 0; }
        die "$name: publishing to $dir failed"
    fi
    report "$name" "${key:0:12}" "published" "$(bytes_of "$dir")"
}

# Sourced (scripts/guest-layer.sh shares the checks), it only defines.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

case "${1:-}" in
    key) [ "$#" = 2 ] || die "usage: key <recipe>"; object_key "$2" ;;
    get) [ "$#" = 3 ] || die "usage: get <recipe> <dest>"; object_get "$2" "$3" ;;
    publish) [ "$#" = 2 ] || die "usage: publish <recipe>"; object_publish "$2" ;;
    *) die "usage: tool-object.sh key|get|publish <recipe> [dest]" ;;
esac
