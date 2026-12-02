#!/usr/bin/env bash
#
# tool-object.sh -- anything a script installs, built once and used by every runner.
#
#   tool-object.sh key <recipe>           the object's key
#   tool-object.sh get <recipe> <dest>    make <dest> hold the tools: mounted, restored or built
#   tool-object.sh put <recipe> <dest>    publish <dest> under the key (trusted builds only)
#
# A RECIPE is a bash script run as `bash <recipe> <dest>`, which installs everything into
# <dest> and nowhere else. Its header names what else the object depends on:
#
#   # tool-object: name <name>            required
#   # tool-object: version <what> <v>     any number
#   # tool-object: file <path>            a file it reads, relative to the recipe
#
# THE KEY is the SHA-256 of the format number, the recipe's content, the content of every
# file it names, its version lines, the architecture and the base OS release. The same
# inputs give the same key on every runner; a new version is a new key.
#
# WHERE AN OBJECT COMES FROM, in this order:
#   mounted   TOOL_OBJECT_MOUNTS/<key>/{tree,seal}: a host folder bind-mounted read-only;
#             <dest> becomes a link to it, and nothing is written out.
#             TOOL_OBJECT_MOUNTS/<key>.{squashfs,seal}: an image mounted on <dest> with
#             squashfuse, or by TOOL_OBJECT_MOUNT_COMMAND <image> <dest>.
#   restored  TOOL_OBJECT_CACHE/<key>/{tree.tar,seal}: unpacked beside <dest> and moved in.
#   built     the recipe runs, as it would without any of this.
# A directory with no seal, a seal for another key or format, or contents that are not the
# sealed ones is refused, says why, and the next source is tried. A mount that this job
# can write to is refused too: a job that can write an object can poison every later one.
#
# PUBLISHING needs TOOL_OBJECT_PUBLISH=1, and is refused for a pull request or a ref other
# than main whatever that says. The object is written under a temporary name, read back and
# checked, then renamed; a key that is already there is never overwritten. A publisher that
# dies leaves nothing in the way of the next.
set -uo pipefail

TOOL_OBJECT_FORMAT=1
TOOL_OBJECT_MOUNTS="${TOOL_OBJECT_MOUNTS:-/opt/tool-objects}"
TOOL_OBJECT_CACHE="${TOOL_OBJECT_CACHE:-}"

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
        header "$recipe" file | LC_ALL=C sort | while IFS= read -r file; do
            [ -n "$file" ] && printf 'file %s %s\n' "$file" "$(sha < "$dir/$file")"
        done
    } | sha
}

# What a tree holds: every directory, file content and executable bit, and link target.
# Owners and times are left out: they differ between runners and change nothing.
tree_hash() {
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

# seal_says <seal> <key>: the sealed hash, or why the seal does not count.
seal_says() {
    local format="" key="" sum=""
    [ -f "$1" ] || { say "refused $1: no seal, its writing did not finish"; return 1; }
    read -r format key sum < "$1" || true
    [ "$format" = "$TOOL_OBJECT_FORMAT" ] || { say "refused $1: format '$format', not $TOOL_OBJECT_FORMAT"; return 1; }
    [ "$key" = "$2" ] || { say "refused $1: sealed for another key"; return 1; }
    [ -n "$sum" ] || { say "refused $1: no hash"; return 1; }
    printf '%s\n' "$sum"
}

report() { say "$1 $2: $3, wrote $4 bytes"; }
bytes_of() { echo $(($(du -sk "$1" | cut -f1) * 1024)); }

from_mounted_folder() {
    local name="$1" key="$2" dest="$3" dir sum
    dir="$TOOL_OBJECT_MOUNTS/$key"
    [ -d "$dir" ] || return 1
    sum="$(seal_says "$dir/seal" "$key")" || return 1
    [ -d "$dir/tree" ] || { say "refused $dir: no tree"; return 1; }
    if [ -w "$dir" ] || [ -w "$dir/tree" ] || [ -w "$dir/seal" ]; then
        say "refused $dir: this job can write to it, so it is not a read-only object"
        return 1
    fi
    [ "$(tree_hash "$dir/tree")" = "$sum" ] || { say "refused $dir: its contents are not the sealed ones"; return 1; }
    ln -s "$dir/tree" "$dest" || return 1
    report "$name" "${key:0:12}" "mounted from $dir" 0
}

from_mounted_image() {
    local name="$1" key="$2" dest="$3" image sum
    image="$TOOL_OBJECT_MOUNTS/$key.squashfs"
    [ -f "$image" ] || return 1
    sum="$(seal_says "$TOOL_OBJECT_MOUNTS/$key.seal" "$key")" || return 1
    [ "$(sha < "$image")" = "$sum" ] || { say "refused $image: it is not the sealed image"; return 1; }
    mkdir "$dest" || return 1
    if [ -n "${TOOL_OBJECT_MOUNT_COMMAND:-}" ]; then
        "$TOOL_OBJECT_MOUNT_COMMAND" "$image" "$dest"
    elif command -v squashfuse >/dev/null 2>&1; then
        squashfuse "$image" "$dest"
    else
        say "$image is there, but nothing here can mount it"
        false
    fi || { rmdir "$dest" 2>/dev/null; return 1; }
    report "$name" "${key:0:12}" "mounted from $image" 0
}

from_cache() {
    local name="$1" key="$2" dest="$3" dir sum work
    [ -n "$TOOL_OBJECT_CACHE" ] || return 1
    dir="$TOOL_OBJECT_CACHE/$key"
    [ -d "$dir" ] || return 1
    sum="$(seal_says "$dir/seal" "$key")" || return 1
    work="$(mktemp -d "$dest.restoring.XXXXXX")" || return 1
    if ! tar -xf "$dir/tree.tar" -C "$work" 2>/dev/null; then
        say "refused $dir: its archive does not unpack"
    elif [ "$(tree_hash "$work")" != "$sum" ]; then
        say "refused $dir: its contents are not the sealed ones"
    elif mv "$work" "$dest"; then
        report "$name" "${key:0:12}" "restored from the cache" "$(bytes_of "$dest")"
        return 0
    fi
    rm -rf "$work"
    return 1
}

build() {
    local recipe="$1" name="$2" key="$3" dest="$4"
    mkdir "$dest" || return 1
    if ! bash "$recipe" "$dest" >&2; then
        rm -rf "$dest"
        say "$name: the recipe failed"
        return 1
    fi
    report "$name" "${key:0:12}" "built by running the recipe" "$(bytes_of "$dest")"
}

object_get() {
    local recipe="$1" dest="$2" name key
    key="$(object_key "$recipe")" || exit 1
    name="$(object_name "$recipe")"
    [ ! -e "$dest" ] && [ ! -L "$dest" ] || die "$dest is already there"
    mkdir -p "$(dirname "$dest")" || exit 1
    from_mounted_folder "$name" "$key" "$dest" ||
        from_mounted_image "$name" "$key" "$dest" ||
        from_cache "$name" "$key" "$dest" ||
        build "$recipe" "$name" "$key" "$dest"
}

may_publish() {
    [ "${TOOL_OBJECT_PUBLISH:-}" = 1 ] || { say "not publishing: TOOL_OBJECT_PUBLISH is not 1"; return 1; }
    case "${GITHUB_EVENT_NAME:-}" in
        pull_request*) say "not publishing: this is a pull request's build"; return 1 ;;
    esac
    case "${GITHUB_REF:-refs/heads/main}" in
        refs/heads/main) ;;
        *) say "not publishing: ref $GITHUB_REF is not main"; return 1 ;;
    esac
}

object_put() {
    local recipe="$1" dest="$2" name key dir work sum
    key="$(object_key "$recipe")" || exit 1
    name="$(object_name "$recipe")"
    may_publish || exit 1
    [ -n "$TOOL_OBJECT_CACHE" ] || die "no TOOL_OBJECT_CACHE to publish to"
    [ -d "$dest" ] || die "$dest is not a directory"
    dir="$TOOL_OBJECT_CACHE/$key"
    if [ -f "$dir/seal" ]; then say "$name ${key:0:12}: already published, left as it is"; return 0; fi
    mkdir -p "$TOOL_OBJECT_CACHE" || exit 1
    work="$(mktemp -d "$TOOL_OBJECT_CACHE/.publishing-$key.XXXXXX")" || exit 1
    sum="$(tree_hash "$dest")" && mkdir "$work/check" &&
        tar -cf "$work/tree.tar" -C "$dest/" . && tar -xf "$work/tree.tar" -C "$work/check" &&
        [ "$(tree_hash "$work/check")" = "$sum" ] ||
        { rm -rf "$work"; die "$name: what was written does not read back as $dest"; }
    rm -rf "$work/check"
    printf '%s %s %s\n' "$TOOL_OBJECT_FORMAT" "$key" "$sum" > "$work/seal"
    # THERE IS NO CLAIM TO LEAVE BEHIND: the object is whole in its temporary directory
    # before it takes the name, in one rename. A publisher that dies leaves only a
    # temporary directory nobody reads. What is at the name without a seal is no object
    # (a copy cut short): it is moved aside, never written into.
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

case "${1:-}" in
    key) [ "$#" = 2 ] || die "usage: key <recipe>"; object_key "$2" ;;
    get) [ "$#" = 3 ] || die "usage: get <recipe> <dest>"; object_get "$2" "$3" ;;
    put) [ "$#" = 3 ] || die "usage: put <recipe> <dest>"; object_put "$2" "$3" ;;
    *) die "usage: tool-object.sh key|get|put <recipe> [dest]" ;;
esac
