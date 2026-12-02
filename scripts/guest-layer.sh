#!/usr/bin/env bash
#
# guest-layer.sh -- a prepared guest layer: what a guest's setup installs, built once.
#
#   guest-layer.sh key <box> <box-version> <kernel> <setup> <packages>
#   guest-layer.sh build <root> <key> <box-image>     (builds of main only)
#   guest-layer.sh use <root> <key> <box-image>       prints the layer, or says why not
#
# A layer is a qcow2 whose backing file is the box image. A guest booted from it has the
# chain box <- layer <- machine image <- temporary overlay (vagrant/Vagrantfile,
# FLTH_VM_LAYER). `use` failing is not an error for the caller: it boots from the box and
# runs its setup, as it does without layers.
#
# THE KEY covers the format, the box and its version, the kernel, the architecture, the
# setup script's content, the package list, and the ISO week, so that the distribution's
# security updates arrive weekly (FLTH_LAYER_WEEK names another week).
#
# <root>/<key>/ holds layer.qcow2 and seal: format, key, the layer's SHA-256, the box
# image's SHA-256. It is built in a temporary directory and takes its name in one rename.
#
# `build` drives the guest through commands the caller gives, each of which must succeed:
#   LAYER_BOOT <image>   boot, keeping writes, with the box's SSH key left in place
#   LAYER_SETUP          run the setup in it
#   LAYER_SCRUB          run vagrant/guest/layer-scrub.sh in it
#   LAYER_DOWN           shut it down cleanly
set -uo pipefail

LAYER_FORMAT=1
QEMU_IMG="${QEMU_IMG:-qemu-img}"

say() { printf 'guest-layer: %s\n' "$*" >&2; }
die() { say "$*"; exit 1; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

layer_key() {
    local box="$1" version="$2" kernel="$3" setup="$4" packages="$5"
    [ -f "$setup" ] || die "no setup script: $setup"
    [ -f "$packages" ] || die "no package list: $packages"
    {
        printf 'format %s\nbox %s\nversion %s\nkernel %s\narch %s\n' \
            "$LAYER_FORMAT" "$box" "$version" "$kernel" "${FLTH_LAYER_ARCH:-$(uname -m)}"
        printf 'week %s\n' "${FLTH_LAYER_WEEK:-$(date -u +%G-W%V)}"
        printf 'setup %s\n' "$(sha < "$setup")"
        sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^$/d' "$packages" | LC_ALL=C sort -u | sed 's/^/package /'
    } | sha
}

# layer_check <dir> <key> <box-image>: whether the directory is that layer, whole.
layer_check() {
    local dir="$1" key="$2" box="$3" format="" sealed="" sum="" boxsum="" backing
    [ -f "$dir/seal" ] || { say "refused $dir: no seal"; return 1; }
    read -r format sealed sum boxsum < "$dir/seal" || true
    [ "$format" = "$LAYER_FORMAT" ] || { say "refused $dir: format '$format', not $LAYER_FORMAT"; return 1; }
    [ "$sealed" = "$key" ] || { say "refused $dir: sealed for another key"; return 1; }
    [ -f "$dir/layer.qcow2" ] || { say "refused $dir: no layer"; return 1; }
    [ "$(sha < "$dir/layer.qcow2")" = "$sum" ] || { say "refused $dir: the layer is not the sealed one"; return 1; }
    { [ -f "$box" ] && [ "$(sha < "$box")" = "$boxsum" ]; } || { say "refused $dir: built over another box image"; return 1; }
    backing="$("$QEMU_IMG" info "$dir/layer.qcow2" 2>/dev/null | sed -n 's/^backing file: //p' | sed 's/ (actual path: .*//')"
    [ "$backing" = "$box" ] || { say "refused $dir: its backing file is '${backing:-none}', not $box"; return 1; }
    "$QEMU_IMG" check -q "$dir/layer.qcow2" >/dev/null 2>&1 || { say "refused $dir: qemu-img check fails"; return 1; }
}

layer_use() {
    local root="$1" key="$2" box="$3"
    [ -d "$root/$key" ] || { say "no layer for ${key:0:12}: the guest sets itself up"; return 1; }
    layer_check "$root/$key" "$key" "$box" || { say "the guest sets itself up"; return 1; }
    printf '%s\n' "$root/$key/layer.qcow2"
}

may_build() {
    [ "${TOOL_OBJECT_PUBLISH:-}" = 1 ] || { say "not building: TOOL_OBJECT_PUBLISH is not 1"; return 1; }
    case "${GITHUB_EVENT_NAME:-}" in pull_request*) say "not building: this is a pull request's build"; return 1 ;; esac
    case "${GITHUB_REF:-refs/heads/main}" in refs/heads/main) ;; *) say "not building: ref $GITHUB_REF is not main"; return 1 ;; esac
}

layer_build() {
    local root="$1" key="$2" box="$3" work step
    may_build || return 1
    [ -f "$box" ] || die "no box image: $box"
    case "$root" in /*) ;; *) die "the layer root must be an absolute path: $root" ;; esac
    [ -n "$key" ] || die "no key"
    for step in LAYER_BOOT LAYER_SETUP LAYER_SCRUB LAYER_DOWN; do
        [ -n "${!step:-}" ] || die "$step is not set"
    done
    if layer_check "$root/$key" "$key" "$box" 2>/dev/null; then say "${key:0:12}: already built"; return 0; fi
    mkdir -p "$root" || return 1
    work="$(mktemp -d "$root/.building-$key.XXXXXX")" || return 1
    if "$QEMU_IMG" create -q -f qcow2 -F qcow2 -b "$box" "$work/build.qcow2" &&
        "$LAYER_BOOT" "$work/build.qcow2" >&2 &&
        "$LAYER_SETUP" >&2 && "$LAYER_SCRUB" >&2 && "$LAYER_DOWN" >&2 &&
        # Compacted over the same box: only what differs from it, compressed.
        "$QEMU_IMG" convert -O qcow2 -c -B "$box" -F qcow2 "$work/build.qcow2" "$work/layer.qcow2" &&
        "$QEMU_IMG" check -q "$work/layer.qcow2" >/dev/null; then
        rm -f "${work:?}/build.qcow2"
        chmod a-w "$work/layer.qcow2"
        printf '%s %s %s %s\n' "$LAYER_FORMAT" "$key" "$(sha < "$work/layer.qcow2")" "$(sha < "$box")" > "$work/seal"
    else
        # A guest left running would hold the image; ask it down before removing.
        "$LAYER_DOWN" >&2 || true
        rm -rf "${work:?}"
        die "${key:0:12}: building failed; nothing was kept"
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

case "${1:-}" in
    key) [ "$#" = 6 ] || die "usage: key <box> <version> <kernel> <setup> <packages>"; shift; layer_key "$@" ;;
    build) [ "$#" = 4 ] || die "usage: build <root> <key> <box-image>"; shift; layer_build "$@" ;;
    use) [ "$#" = 4 ] || die "usage: use <root> <key> <box-image>"; shift; layer_use "$@" ;;
    *) die "usage: guest-layer.sh key|build|use ..." ;;
esac
