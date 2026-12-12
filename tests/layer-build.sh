#!/usr/bin/env bash
#
# layer-build.sh -- scripts/layer-build.sh and the engine's use of what it builds, against
# stand-in vagrant, ssh, qemu-img, ps and uname: the four steps in order, the machine
# destroyed after, and the next boot made over the layer. The ssh stand-in only records
# what it is sent: nothing meant for a guest ever runs here.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMPDIR="${FLTH_TEST_SOCKET_ROOT:-/tmp}" new_sandbox
export FLTH_RESOURCE_PROFILE=low
unset GITHUB_EVENT_NAME GITHUB_REF TOOL_OBJECT_PUBLISH FLTH_LAYER_PACKAGES FLTH_LAYER_WEEK

BIN="$SANDBOX/bin" STUBDIR="$SANDBOX/stubdir"
export STUBDIR
mkdir -p "$BIN" "$STUBDIR"
printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
printf '#!/bin/sh\ncase "$1" in -m) echo x86_64 ;; *) echo Linux ;; esac\n' > "$BIN/uname"
printf '#!/bin/sh\necho init\n' > "$BIN/ps"
printf '#!/bin/sh\nexit 1\n' > "$BIN/pgrep"
cat > "$BIN/vagrant" <<'STUB'
#!/usr/bin/env bash
echo "vagrant $1 layer=${FLTH_VM_LAYER:-} build=${FLTH_VM_LAYER_BUILD:-} disposable=${FLTH_VM_DISPOSABLE:-}" >> "$STUBDIR/log"
case "$1" in
    up)
        mkdir -p "$VAGRANT_DOTFILE_PATH/machines/default/qemu/vq_1"
        printf 'backing box\n' > "$VAGRANT_DOTFILE_PATH/machines/default/qemu/vq_1/linked-box.img"
        echo 'reboot: Power down' > "$FLTH_VM_CONSOLE_LOG"
        ;;
    status) echo "1,default,state,shutoff" ;;
    ssh-config) printf 'Host default\n  HostName 127.0.0.1\n' ;;
    destroy) rm -rf "${VAGRANT_DOTFILE_PATH:?}" ;;
esac
STUB
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
sent="$(cat 2>/dev/null)"
case "$sent" in
    *"layer-scrub:"*) echo scrub >> "$STUBDIR/log" ;;
    *FLTH_PROJECT=layer*) echo setup >> "$STUBDIR/log"; [ ! -e "$STUBDIR/setup-fails" ] || exit 1 ;;
    *poweroff*) echo poweroff >> "$STUBDIR/log" ;;
esac
exit 0
STUB
cat > "$BIN/qemu-img" <<'STUB'
#!/usr/bin/env bash
cmd="$1"; shift
last=""; prev=""; backing=""
while [ $# -gt 0 ]; do
    case "$1" in -B) backing="$2"; shift ;; -F | -O) shift ;; -q | -c) ;; *) prev="$last"; last="$1" ;; esac
    shift
done
case "$cmd" in
    convert) { printf 'backing %s\n' "$backing"; sed 1d "$prev"; } > "$last" ;;
    info) sed -n '1s/^backing \(.*\)/backing file: \1/p' "$last" ;;
    check) true ;;
esac
STUB
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

make_consumer "$SANDBOX/c" layer-test
export FLTH_CONFIG="$SANDBOX/c/fs-linux-test-harness.toml"
cd "$SANDBOX/c" || exit 1
pin="$(sed -n 's/^ *"debian-12" => \["cloud-image\/debian-12", "\([^"]*\)"\].*/\1/p' "$REPO/vagrant/Vagrantfile" | sed -n 1p)"
# THE BOX IMAGE COMES FROM THE BOX ITSELF: the catalogue pins its URL and its
# SHA-256, and the box's box.img is unpacked from it (tests/guest-layer.sh).
printf 'box\n' > "$SANDBOX/box.img"
tar -czf "$SANDBOX/box.box" -C "$SANDBOX" box.img
sum="$( { sha256sum "$SANDBOX/box.box" 2>/dev/null || shasum -a 256 "$SANDBOX/box.box"; } | awk '{print $1}')"
mkdir -p "$SANDBOX/catalogue"
cat > "$SANDBOX/catalogue/debian-12.json" <<JSON
{"name": "cloud-image/debian-12", "versions": [{"version": "$pin", "providers": [
 {"name": "libvirt", "architecture": "amd64", "checksum_type": "sha256",
  "url": "https://boxes.example/debian-12.box", "checksum": "$sum"}]}]}
JSON
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then cp "$STUB_BOX" "$2"; exit 0; fi
    shift
done
exit 3
STUB
chmod +x "$BIN/curl"
export STUB_BOX="$SANDBOX/box.box"
export FLTH_LAYER_BOX_CATALOG="$SANDBOX/catalogue" FLTH_LAYER_BOX_CACHE="$SANDBOX/layers/boxes"
box="$FLTH_LAYER_BOX_CACHE/cloud-image-debian-12-$pin-amd64/box.img"
export RUNNER_TEMP="$SANDBOX" FLTH_LAYER_DIR="$SANDBOX/layers" FLTH_LAYER_SETUP="$SANDBOX/setup.sh"
echo 'true' > "$FLTH_LAYER_SETUP"
steps() { grep -E '^(setup|scrub|poweroff)$|^vagrant (up|destroy)' "$STUBDIR/log" | awk '{print ($1 == "vagrant") ? $2 : $1}' | tr '\n' ' '; }

: > "$STUBDIR/log"; touch "$STUBDIR/setup-fails"
bash "$REPO/scripts/layer-build.sh" > "$SANDBOX/out" 2>&1
check_eq "$?" 1 "a failing setup fails the build"
# The box's image is a cache beside the layers, not a layer: what a failed
# build must not keep is the layer it was making and the machine it made it on.
check_eq "$(find "$FLTH_LAYER_DIR" \( -name 'layer.qcow2' -o -name '.machine.*' -o -name '.building*' \) | wc -l | tr -d ' ')" 0 \
    "and keeps neither a layer nor the building machine"
rm -f "$STUBDIR/setup-fails"

: > "$STUBDIR/log"
bash "$REPO/scripts/layer-build.sh" > "$SANDBOX/out" 2>&1
check_eq "$?" 0 "a layer is built"
check_contains "$(steps)" "setup scrub poweroff " "setup, scrub, then shutdown"
check_contains "$(steps)" "destroy" "the building machine is destroyed"
check_eq "$(grep '^vagrant up' "$STUBDIR/log" | grep -vc 'layer= build=1')" 0 "every building boot is over the box and keeps its SSH key"
layer="$(find "$FLTH_LAYER_DIR" -name layer.qcow2)"
check_eq "$(head -n 1 "$layer")" "backing $box" "the layer is over the box image"
check_eq "$(find "$FLTH_LAYER_DIR" -mindepth 1 -maxdepth 1 ! -name boxes | wc -l | tr -d ' ')" 1 \
    "and is all that is left, beside the box cache it was built from"

. "$REPO/scripts/lib/common.sh"
flth_load
engine_prepare
engine_vagrant_prepare_disk_tmp() { :; }
: > "$STUBDIR/log"
engine_state() { echo absent; }
# shellcheck disable=SC2119  # no argument: an ordinary boot
engine_up > "$SANDBOX/out" 2>&1
check_contains "$(grep '^vagrant up' "$STUBDIR/log")" "layer=$layer build= " "the next machine is made over the layer"
sum_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
key_dir="$(dirname "$layer")"
check_eq "$(cat "$(engine_vagrant_layer_record)")" "$(basename "$key_dir") $(sum_of "$layer")" "and records its key and the layer's own hash"
# Another layer under the same key: the disk over the old one is not its disk.
chmod u+w "$layer"; echo rebuilt >> "$layer"; chmod a-w "$layer"
awk -v s="$(sum_of "$layer")" '{ $3 = s; print }' "$key_dir/seal" > "$SANDBOX/seal" && cat "$SANDBOX/seal" > "$key_dir/seal"
engine_state() { if grep -q '^vagrant destroy' "$STUBDIR/log"; then echo absent; else echo stopped; fi; }
: > "$STUBDIR/log"
# shellcheck disable=SC2119  # no argument: an ordinary boot
engine_up > "$SANDBOX/out" 2>&1
check_contains "$(cat "$STUBDIR/log")" "vagrant destroy" "a swapped layer makes the machine again"

# A folder that is already there is checked before anything is made in it, and never changed.
mkdir -m 775 "$SANDBOX/theirs"
mode_of() { stat -c %A "$1" 2>/dev/null || stat -f %Sp "$1"; }
was="$(mode_of "$SANDBOX/theirs")"
: > "$STUBDIR/log"
FLTH_LAYER_DIR="$SANDBOX/theirs" bash "$REPO/scripts/layer-build.sh" > "$SANDBOX/out" 2>&1
check_eq "$?" 1 "a folder others can write is refused"
check_eq "$(mode_of "$SANDBOX/theirs")|$(find "$SANDBOX/theirs" -mindepth 1 | wc -l | tr -d ' ')|$(grep -c . "$STUBDIR/log")" "$was|0|0" "unchanged, with nothing made in it and no boot"

finish layer-build
