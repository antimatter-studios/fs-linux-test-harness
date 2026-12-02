#!/usr/bin/env bash
#
# guest-layer.sh -- a prepared guest layer: what a guest's setup installs, built once.
#
#   guest-layer.sh key <box> <box-version> <kernel> <disk> <setup>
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

# The box's disk as Vagrant stores it.
layer_box_image() {
    local dir found
    dir="${VAGRANT_HOME:-$HOME/.vagrant.d}/boxes/${1//\//-VAGRANTSLASH-}/$2"
    found="$(find "$dir" -type f -name '*.img' -path '*libvirt*' 2>/dev/null)"
    case "$found" in
        '') say "no box image under $dir"; return 1 ;;
        *$'\n'*) say "more than one box image under $dir"; return 1 ;;
    esac
    printf '%s\n' "$found"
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
    box-image) [ "$#" = 3 ] || die "usage: box-image <box> <version>"; shift; layer_box_image "$@" ;;
    build) [ "$#" = 4 ] || die "usage: build <root> <key> <box-image>"; shift; layer_build "$@" ;;
    use) [ "$#" = 4 ] || die "usage: use <root> <key> <box-image>"; shift; layer_use "$@" ;;
    *) die "usage: guest-layer.sh key|box-image|build|use ..." ;;
esac
