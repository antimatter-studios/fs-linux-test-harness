#!/usr/bin/env bash
#
# guest-layer.sh -- a prepared guest layer: what a guest's setup installs, built once.
#
#   guest-layer.sh key <box> <box-version> <kernel> <disk> <setup>
#   guest-layer.sh box-pin <guest>            the "<box> <version>" the Vagrantfile pins
#   guest-layer.sh box-image <box> <box-version>
#   guest-layer.sh build <root> <key> <box-image>
#   guest-layer.sh use <root> <key> <box-image>       prints the layer, or says why not
#
# A layer is a qcow2 whose backing file is the box image. A guest booted from it has the
# chain box <- layer <- machine image <- temporary overlay (vagrant/Vagrantfile,
# FLTH_VM_LAYER). `use` failing is not an error for the caller: it boots from the box.
#
# THE KEY covers the format, the box and its version, the kernel, the disk size, the
# architecture, the setup script, the harness's setup and scrub scripts, and the ISO week, so
# that the distribution's security updates arrive weekly (FLTH_LAYER_WEEK names another). A
# job keeps the week it first chose, in RUNNER_TEMP, so that its build and its boots agree.
# The key does not hold what the setup downloads: that can change within the week.
#
# <root>/<key>/ holds layer.qcow2 and seal: format, key, the layer's SHA-256, the box
# image's SHA-256. It is built in a temporary directory and takes its name in one rename.
# WHO MAY WRITE IS WHERE THE TRUST COMES FROM, as for tool objects (tool-object.sh): the
# root and the layer's directory must be unwritable to this job, or the job's own under
# RUNNER_TEMP. `build` writes only to such a folder of its own (a throwaway layer), or on a
# push to main with TOOL_OBJECT_PUBLISH=1. Nothing here sends a layer anywhere.
#
# `build` drives the guest through the commands (or functions) the caller names:
#   LAYER_BOOT    boot a new machine over the box, keeping writes and the box's SSH key
#   LAYER_SETUP   run the setup in it
#   LAYER_SCRUB   run vagrant/guest/layer-scrub.sh in it
#   LAYER_DOWN    shut it down cleanly
#   LAYER_DISK    print the machine's disk image, the qcow2 over the box
set -uo pipefail

GUEST_LAYER_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tool-object.sh
. "$GUEST_LAYER_HERE/tool-object.sh"

LAYER_FORMAT=1
QEMU_IMG="${QEMU_IMG:-qemu-img}"

say() { printf 'guest-layer: %s\n' "$*" >&2; }

layer_week() {
    local kept="" week
    if [ -n "${FLTH_LAYER_WEEK:-}" ]; then printf '%s\n' "$FLTH_LAYER_WEEK"; return; fi
    [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ] || kept="$RUNNER_TEMP/flth-layer-week"
    if [ -n "$kept" ] && [ -s "$kept" ]; then cat "$kept"; return; fi
    week="$(date -u +%G-W%V)"
    [ -z "$kept" ] || printf '%s\n' "$week" > "$kept" 2>/dev/null
    printf '%s\n' "$week"
}

layer_key() {
    local box="$1" version="$2" kernel="$3" disk="$4" setup="$5" script
    [ -f "$setup" ] || die "no setup script: $setup"
    {
        printf 'format %s\nbox %s\nversion %s\nkernel %s\ndisk %s\narch %s\n' \
            "$LAYER_FORMAT" "$box" "$version" "$kernel" "$disk" "${FLTH_LAYER_ARCH:-$(uname -m)}"
        for script in layer-setup layer-scrub; do
            printf '%s %s\n' "$script" "$(sha < "$GUEST_LAYER_HERE/../vagrant/guest/$script.sh")"
        done
        printf 'week %s\n' "$(layer_week)"
        printf 'setup %s\n' "$(sha < "$setup")"
    } | sha
}

# "<box> <version>" the Vagrantfile pins for a guest: the same box a run
# profile's preparation starts from, named here because a layer is built over it.
# FLTH_LAYER_BOX_PIN names one instead, for a test or a checkout without one.
layer_box_pin() {
    local guest="${1:-${CFG_vm_guest:-}}" pin
    [ -n "$guest" ] || { say "no guest: its box is not named"; return 1; }
    if [ -n "${FLTH_LAYER_BOX_PIN:-}" ]; then
        printf '%s\n' "$FLTH_LAYER_BOX_PIN"
        return 0
    fi
    pin="$(sed -n "s|^ *\"$guest\" => \[\"\(cloud-image[^\"]*\)\", \"\([^\"]*\)\"\].*|\1 \2|p" \
        "$GUEST_LAYER_HERE/../vagrant/Vagrantfile" | sed -n 1p)"
    [ -n "$pin" ] && printf '%s\n' "$pin"
}

# The box's URL and the SHA-256 of what it downloads, from its catalogue.
layer_box_source() {
    local box="$1" version="$2" arch="$3" file rc
    for file in "${FLTH_LAYER_BOX_CATALOG:-$GUEST_LAYER_HERE/../vagrant/boxes}"/*.json; do
        [ -f "$file" ] || continue
        python3 -I - "$file" "$box" "$version" "$arch" <<'PY_SOURCE'
import json
import sys

path, box, version, arch = sys.argv[1:5]
try:
    entry = json.load(open(path))
except ValueError:
    sys.exit(1)
if entry.get("name") != box:
    sys.exit(2)
# An older box's entry names one release and its own checksum, with no
# architecture to choose: the rpi box is that shape.
if not entry.get("versions"):
    providers = [entry] if entry.get("sha256") else []
else:
    providers = [p for v in entry["versions"] if v.get("version") == version
                 for p in v.get("providers", [])
                 if p.get("name") == "libvirt" and p.get("architecture") == arch
                 and p.get("checksum_type") == "sha256"]
if len(providers) != 1:
    sys.exit(3)
print(providers[0]["url"])
print(providers[0].get("checksum") or providers[0]["sha256"])
PY_SOURCE
        rc=$?
        case "$rc" in
            0) return 0 ;;
            2) continue ;;
            3) say "no $arch box $box $version in $file"; return 1 ;;
            *) say "the catalogue entry $file is not readable"; return 1 ;;
        esac
    done
    say "no catalogue entry for the box $box"
    return 1
}

# THE BOX'S IMAGE COMES FROM THE BOX ITSELF, NOT VAGRANT'S CACHE: the box its
# catalogue pins is downloaded, its SHA-256 checked, and its box.img unpacked into
# a cache the next build reads. What Vagrant's cache held was the same image,
# unpacked by `vagrant box add`, which is the only thing this needed it for.
layer_box_image() {
    local box="$1" version="$2" arch source url want cache dir image sum work
    arch="${FLTH_LAYER_ARCH:-$(uname -m)}"
    case "$arch" in
        x86_64) arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *) say "no box image for $arch"; return 1 ;;
    esac
    source="$(layer_box_source "$box" "$version" "$arch")" || return 1
    url="$(printf '%s\n' "$source" | sed -n 1p)"
    want="$(printf '%s\n' "$source" | sed -n 2p)"
    # The cache sits with the layers it is built into, which layer_root has
    # already judged: one this job writes, or one only somebody else may write.
    cache="${FLTH_LAYER_BOX_CACHE:-${FLTH_LAYER_DIR:?set FLTH_LAYER_DIR}/boxes}"
    dir="$cache/${box//\//-}-$version-$arch"
    image="$dir/box.img"
    if [ -f "$dir/pinned" ] && [ "$(cat "$dir/pinned")" = "$want" ] && [ -f "$image" ]; then
        printf '%s\n' "$image"
        return 0
    fi
    [ -d "$cache" ] || mkdir -p "$cache" || { say "no box cache at $cache"; return 1; }
    # 775 is the umask of a group-writable host: a cache only this job writes,
    # as layer_root's, or one somebody else made and only reads.
    chmod go-w "$cache" 2>/dev/null || true
    # A cache is this machine's or this job's, not one somebody else writes: what
    # it holds is only as good as that.
    { cache_trusted "$cache" && cache_trusted "$dir"; } || { say "not reading or writing $cache: somebody else can write it"; return 1; }
    if [ -e "$dir" ]; then
        if [ -f "$dir/pinned" ] && [ "$(cat "$dir/pinned")" = "$want" ] && [ -f "$image" ]; then
            printf '%s\n' "$image"
            return 0
        fi
        rm -rf "$dir" || return 1
    fi
    work="$cache/.unpack.$version.$$"
    rm -rf "$work"
    mkdir -p "$work" || return 1
    if ! curl -fsSL --proto =https --proto-redir =https --retry 5 --retry-all-errors \
            --speed-limit 100000 --speed-time 60 -o "$work/box" "$url"; then
        say "the download of $url failed"
        rm -rf "$work"
        return 1
    fi
    sum="$(sha < "$work/box")"
    if [ "$sum" != "$want" ]; then
        say "the box $url is $sum, pinned $want"
        rm -rf "$work"
        return 1
    fi
    if ! tar -xzf "$work/box" -C "$work" box.img || [ ! -f "$work/box.img" ]; then
        say "the box $url holds no box.img"
        rm -rf "$work"
        return 1
    fi
    rm -f "$work/box"
    "$QEMU_IMG" check -q "$work/box.img" >/dev/null 2>&1 || {
        say "the box's image fails qemu-img check"
        rm -rf "$work"
        return 1
    }
    if ! { chmod a-w "$work/box.img" && printf '%s\n' "$want" > "$work/pinned" &&
        chmod go-w "$work/box.img" "$work/pinned"; }; then
        rm -rf "$work"
        return 1
    fi
    # The whole folder takes the name at once, or another build did first.
    if ! mv "$work" "$dir" 2>/dev/null; then
        rm -rf "$work"
    fi
    [ -f "$image" ] || { say "the box image did not reach $image"; return 1; }
    printf '%s\n' "$image"
}

# layer_check <dir> <key> <box-image>: whether the directory is that layer, whole.
layer_check() {
    local dir="$1" key="$2" box="$3" format="" sealed="" sum="" boxsum="" backing file
    for file in "$dir" "$dir/seal" "$dir/layer.qcow2"; do
        [ ! -L "$file" ] || { say "refused $dir: $file is a link"; return 1; }
    done
    [ -f "$dir/seal" ] || { say "refused $dir: no seal"; return 1; }
    read -r format sealed sum boxsum < "$dir/seal" || true
    [ "$format" = "$LAYER_FORMAT" ] || { say "refused $dir: format '$format', not $LAYER_FORMAT"; return 1; }
    [ "$sealed" = "$key" ] || { say "refused $dir: sealed for another key"; return 1; }
    [ -f "$dir/layer.qcow2" ] || { say "refused $dir: no layer"; return 1; }
    [ "$(sha < "$dir/layer.qcow2")" = "$sum" ] || { say "refused $dir: the layer is not the sealed one"; return 1; }
    { [ -f "$box" ] && [ "$(sha < "$box")" = "$boxsum" ]; } || { say "refused $dir: built over another box image"; return 1; }
    backing="$("$QEMU_IMG" info "$dir/layer.qcow2" 2>/dev/null | sed -n 's/^backing file: //p' | sed 's/ (actual path: .*//')"
    [ "$backing" = "$box" ] || { say "refused $dir: its backing file is '${backing:-none}', not $box"; return 1; }
    ! "$QEMU_IMG" info "$dir/layer.qcow2" 2>/dev/null | grep '^[[:space:]]*data file:' >/dev/null ||
        { say "refused $dir: it names an external data file"; return 1; }
    "$QEMU_IMG" check -q "$dir/layer.qcow2" >/dev/null 2>&1 || { say "refused $dir: qemu-img check fails"; return 1; }
}

# Each file that is there is judged for itself; one that is not is layer_check's to name.
layer_files_trusted() {
    local file
    for file in "$1/seal" "$1/layer.qcow2"; do
        { [ ! -e "$file" ] && [ ! -L "$file" ]; } || entry_trusted "$file" || return 1
    done
}

layer_use() {
    local root="$1" key="$2" box="$3"
    [ -d "$root/$key" ] || { say "no layer for ${key:0:12}: the guest sets itself up"; return 1; }
    { cache_trusted "$root" && cache_trusted "$root/$key"; } || { say "the guest sets itself up"; return 1; }
    { layer_files_trusted "$root/$key" && layer_check "$root/$key" "$key" "$box"; } ||
        { say "the guest sets itself up"; return 1; }
    printf '%s\n' "$root/$key/layer.qcow2"
}

# layer_root <root>: a folder a layer may be built into, checked before anything is made.
# One that is there is left as it is; one that is not is made only where a build is allowed.
layer_root() {
    local root="$1"
    case "$root" in /*) ;; *) say "the layer root must be an absolute path: $root"; return 1 ;; esac
    if [ -e "$root" ] || [ -L "$root" ]; then
        { [ -d "$root" ] && entry_trusted "$root"; } 2>/dev/null && return 0
        { [ -d "$root" ] && [ ! -L "$root" ] && [ -z "$(find "$root" -prune \( -perm -020 -o -perm -002 \))" ] && may_publish; } && return 0
        say "not building into $root: not the job's own folder, nor a push to main with a folder only it writes"
        return 1
    fi
    case "$root/" in
        "${RUNNER_TEMP:-/nonexistent}"/*) ;;
        *) may_publish || return 1 ;;
    esac
    mkdir -p "$root" && chmod 755 "$root"
}

layer_build() {
    local root="$1" key="$2" box="$3" work step disk rc=0
    [ -n "$key" ] || die "no key"
    [ -f "$box" ] || die "no box image: $box"
    for step in LAYER_BOOT LAYER_SETUP LAYER_SCRUB LAYER_DOWN LAYER_DISK; do
        [ -n "${!step:-}" ] || die "$step is not set"
    done
    layer_root "$root" || return 1
    if layer_check "$root/$key" "$key" "$box" 2>/dev/null; then say "${key:0:12}: already built"; return 0; fi
    work="$(mktemp -d "$root/.building-$key.XXXXXX")" || return 1
    chmod 755 "$work"
    "$LAYER_BOOT" >&2 && "$LAYER_SETUP" >&2 && "$LAYER_SCRUB" >&2 && "$LAYER_DOWN" >&2 || rc=1
    if [ "$rc" = 0 ]; then
        disk="$("$LAYER_DISK")" && [ -f "$disk" ] &&
            # Compacted over the same box: only what differs from it, compressed.
            "$QEMU_IMG" convert -O qcow2 -c -B "$box" -F qcow2 "$disk" "$work/layer.qcow2" &&
            "$QEMU_IMG" check -q "$work/layer.qcow2" >/dev/null &&
            chmod a-w "$work/layer.qcow2" &&
            printf '%s %s %s %s\n' "$LAYER_FORMAT" "$key" "$(sha < "$work/layer.qcow2")" "$(sha < "$box")" > "$work/seal" &&
            chmod go-w "$work/seal" "$work/layer.qcow2" || rc=1
    else
        # A guest left running holds the image; ask it down before the caller removes it.
        "$LAYER_DOWN" >&2 || true
    fi
    if [ "$rc" != 0 ]; then
        rm -rf "${work:?}"
        say "${key:0:12}: building failed; nothing was kept"
        return 1
    fi
    if [ -e "$root/$key" ] && ! layer_check "$root/$key" "$key" "$box" 2>/dev/null; then
        mv "$root/$key" "$(mktemp -d "$root/.refused-$key.XXXXXX")/was" 2>/dev/null
    fi
    [ -e "$root/$key" ] || mv "$work" "$root/$key" 2>/dev/null
    # Another build took the name first: drop ours, wherever the rename left it.
    [ ! -e "$work" ] || rm -rf "${work:?}"
    [ ! -e "$root/$key/${work##*/}" ] || rm -rf "${root:?}/${key:?}/${work##*/}"
    layer_check "$root/$key" "$key" "$box" && say "${key:0:12}: built"
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

case "${1:-}" in
    key) [ "$#" = 6 ] || die "usage: key <box> <version> <kernel> <disk> <setup>"; shift; layer_key "$@" ;;
    box-pin) [ "$#" = 2 ] || die "usage: box-pin <guest>"; shift; layer_box_pin "$@" ;;
    box-image) [ "$#" = 3 ] || die "usage: box-image <box> <version>"; shift; layer_box_image "$@" ;;
    build) [ "$#" = 4 ] || die "usage: build <root> <key> <box-image>"; shift; layer_build "$@" ;;
    use) [ "$#" = 4 ] || die "usage: use <root> <key> <box-image>"; shift; layer_use "$@" ;;
    *) die "usage: guest-layer.sh key|box-pin|box-image|build|use ..." ;;
esac
