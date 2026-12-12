#!/usr/bin/env bash
#
# The prepared guest layer, with a stand-in qemu-img and stand-in boot steps: no VM.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'chmod -R u+w "${tmp:?}"; rm -rf "${tmp:?}"' EXIT
checks=0 failed=0
check() {
    checks=$((checks + 1))
    if ! eval "$2"; then failed=$((failed + 1)); echo "FAIL: $1" >&2; fi
}
unset GITHUB_EVENT_NAME GITHUB_REF TOOL_OBJECT_PUBLISH FLTH_GUEST LAYER_SCRUB_ROOT FLTH_LAYER_DIR
# The job's own folder.
export RUNNER_TEMP="$tmp"

# A qemu-img that records a layer's backing file in its first line.
cat > "$tmp/qemu-img" <<'STUB'
#!/usr/bin/env bash
cmd="$1"; shift
last=""; prev=""; backing=""
while [ $# -gt 0 ]; do
    case "$1" in -b | -B) backing="$2"; shift ;; -f | -F | -O) shift ;; -q | -c) ;; *) prev="$last"; last="$1" ;; esac
    shift
done
case "$cmd" in
    create) printf 'backing %s\n' "$backing" > "$last" ;;
    convert) { printf 'backing %s\n' "$backing"; sed 1d "$prev"; } > "$last" ;;
    info) sed -n '1s/^backing \(.*\)/backing file: \1/p' "$last"
        if grep -q has-data-file "$last"; then printf 'Format specific information:\n    data file: /elsewhere\n'; fi ;;
    check) ! grep -q corrupt "$last" ;;
esac
STUB
for step in boot setup scrub down disk; do
    cat > "$tmp/$step" <<STUB
#!/usr/bin/env bash
echo $step >> "$tmp/steps"
[ "\${FAIL_STEP:-}" != $step ] || exit 1
[ $step != boot ] || echo "backing box" > "$tmp/machine.img"
[ $step != setup ] || echo installed >> "$tmp/machine.img"
[ $step != disk ] || echo "$tmp/machine.img"
STUB
done
chmod +x "$tmp"/qemu-img "$tmp"/boot "$tmp"/setup "$tmp"/scrub "$tmp"/down "$tmp"/disk
export QEMU_IMG="$tmp/qemu-img" LAYER_BOOT="$tmp/boot" LAYER_SETUP="$tmp/setup" LAYER_SCRUB="$tmp/scrub" LAYER_DOWN="$tmp/down" LAYER_DISK="$tmp/disk"
layer() { "$here/scripts/guest-layer.sh" "$@"; }

# The key.
echo 'apt-get install x' > "$tmp/setup.sh"
key() { FLTH_LAYER_WEEK="${week-2026-W49}" layer key "${box_name:-debian-12}" "${box_version:-1}" "${kernel:-stock}" "${disk:-32G}" "$tmp/setup.sh"; }
# shellcheck disable=SC2034  # first and scrub are read inside check's eval
first="$(key)"
check "a key is a SHA-256" '[ "${#first}" = 64 ]'
check "the same inputs, the same key" '[ "$(key)" = "$first" ]'
check "another box" '[ "$(box_name=debian-13 key)" != "$first" ]'
check "another box version" '[ "$(box_version=2 key)" != "$first" ]'
check "another kernel" '[ "$(kernel=6.18 key)" != "$first" ]'
check "another disk size" '[ "$(disk=64G key)" != "$first" ]'
check "another week" '[ "$(week=2026-W50 key)" != "$first" ]'
echo true >> "$tmp/setup.sh"
check "another setup script" '[ "$(key)" != "$first" ]'
check "no setup script is an error" '! layer key b 1 k 32G "$tmp/none" 2>/dev/null'
mkdir "$tmp/clock"
printf '#!/bin/sh\ncat "%s/clock/week"\n' "$tmp" > "$tmp/clock/date"; chmod +x "$tmp/clock/date"
echo 2026-W49 > "$tmp/clock/week"
# shellcheck disable=SC2034  # read inside check's eval
before="$(week='' PATH="$tmp/clock:$PATH" key)"
echo 2026-W50 > "$tmp/clock/week"
check "a job keeps the week it first chose" '[ "$(week="" PATH="$tmp/clock:$PATH" key)" = "$before" ]'
check "outside a job the week comes from the clock" '[ "$(RUNNER_TEMP= week="" PATH="$tmp/clock:$PATH" key)" != "$before" ]'

# Building: into the job's own folder, or on a push to main.
echo box > "$tmp/box.img"
k="$(key)" root="$tmp/layers"
build() { layer build "$root" "$k" "$tmp/box.img" 2>"$tmp/err"; }
for event in "" pull_request workflow_dispatch; do
    check "outside the job's folder, no build ($event)" '! RUNNER_TEMP= TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=$event GITHUB_REF=refs/heads/main build && [ ! -e "$root" ]'
done
check "nor without a ref" '! RUNNER_TEMP= TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push build && [ ! -e "$root" ]'
check "a push to main may build anywhere" 'RUNNER_TEMP= TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main build'
chmod -R u+w "${root:?}"; rm -rf "${root:?}"
check "nothing built yet: the guest sets itself up" '! layer use "$root" "$k" "$tmp/box.img" >"$tmp/out" 2>"$tmp/err" && [ ! -s "$tmp/out" ] && grep -q "sets itself up" "$tmp/err"'
for step in boot setup scrub down disk; do
    check "a failing $step keeps nothing" '! FAIL_STEP=$step build && [ -z "$(ls -A "$root")" ]'
done
: > "$tmp/steps"
check "a failing setup still shuts the guest down" '! FAIL_STEP=setup build && grep -qx down "$tmp/steps"'
: > "$tmp/steps"
check "a pull request builds a throwaway layer in its own folder" 'GITHUB_EVENT_NAME=pull_request build'
check "boot, setup, scrub, shut down, in that order" '[ "$(tr "\n" " " < "$tmp/steps")" = "boot setup scrub down disk " ]'
check "the layer and its seal, nothing else" '[ "$(ls "$root/$k" | tr "\n" " ")" = "layer.qcow2 seal " ] && [ "$(ls -A "$root")" = "$k" ]'
check "use names the layer" '[ "$(layer use "$root" "$k" "$tmp/box.img")" = "$root/$k/layer.qcow2" ]'
: > "$tmp/steps"
check "a built layer is not built again" 'build && [ ! -s "$tmp/steps" ]'

# Using: anything wrong and the layer is skipped.
cp -R "$root/$k" "$tmp/good"
restore() { chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; cp -R "$tmp/good" "$root/$k"; }
skipped() {
    ! layer use "$root" "$k" "${1:-$tmp/box.img}" >"$tmp/out" 2>"$tmp/err" && [ ! -s "$tmp/out" ] && grep -q "$2" "$tmp/err"
}
rm -f "${root:?}/${k:?}/seal"
check "no seal" 'skipped "" "no seal"'
restore; sed -i.bak 's/^1 /9 /' "$root/$k/seal"
check "another format" 'skipped "" "format"'
restore; sed -i.bak "s/$k/0000/" "$root/$k/seal"
check "sealed for another key" 'skipped "" "another key"'
restore; chmod u+w "$root/$k/layer.qcow2"; echo more >> "$root/$k/layer.qcow2"
check "a changed layer" 'skipped "" "not the sealed one"'
restore; rm -f "${root:?}/${k:?}/layer.qcow2"
check "a missing layer" 'skipped "" "no layer"'
restore; echo other > "$tmp/box2.img"
check "another box image" 'skipped "$tmp/box2.img" "another box image"'
cp "$tmp/box.img" "$tmp/box-moved.img"
check "the same box under another path" 'skipped "$tmp/box-moved.img" "backing file"'
# A layer that qemu-img faults, sealed as it is.
restore; chmod u+w "$root/$k/layer.qcow2"; echo corrupt >> "$root/$k/layer.qcow2"
sum="$(if command -v sha256sum >/dev/null 2>&1; then sha256sum "$root/$k/layer.qcow2"; else shasum -a 256 "$root/$k/layer.qcow2"; fi | cut -d' ' -f1)"
awk -v s="$sum" '{ $3 = s; print }' "$tmp/good/seal" > "$root/$k/seal"
check "qemu-img check fails" 'skipped "" "qemu-img check"'
check "a refused layer is replaced by the next build of main" 'build && layer use "$root" "$k" "$tmp/box.img" >/dev/null'

restore
check "a root others can write is not used" 'chmod o+w "$root" && skipped "" "this job can write it"'
chmod o-w "$root"
check "nor a writable root that is not the job's own" '! RUNNER_TEMP= layer use "$root" "$k" "$tmp/box.img" >/dev/null 2>&1'
for file in layer.qcow2 seal; do
    restore; chmod o+w "$root/$k/$file"
    check "a $file others can write" 'skipped "" "group or others"'
done
restore; chmod u+w "$root/$k/layer.qcow2"; echo has-data-file >> "$root/$k/layer.qcow2"
sum="$(if command -v sha256sum >/dev/null 2>&1; then sha256sum "$root/$k/layer.qcow2"; else shasum -a 256 "$root/$k/layer.qcow2"; fi | cut -d' ' -f1)"
awk -v s="$sum" '{ $3 = s; print }' "$tmp/good/seal" > "$root/$k/seal"; chmod a-w "$root/$k/layer.qcow2"
check "a layer with an external data file" 'skipped "" "external data file"'
restore; mv "$root/$k/layer.qcow2" "$tmp/elsewhere.qcow2"; ln -s "$tmp/elsewhere.qcow2" "$root/$k/layer.qcow2"
check "a layer that is a link" 'skipped "" "is a link"'
chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; mkdir "$root/$k"
check "an empty folder with the key's name does not block a build" 'build && layer use "$root" "$k" "$tmp/box.img" >/dev/null'

# THE BOX A LAYER IS BUILT OVER is the one the Vagrantfile pins for the guest.
pin() { CFG_vm_guest="$1" layer box-pin "$1"; }
check "the box a guest runs is the one the Vagrantfile pins" 'pin debian-13 | grep -F "cloud-image/debian-13 " >/dev/null'
check "another guest's box is another" '[ "$(pin debian-12)" != "$(pin debian-13)" ]'
check "a guest the Vagrantfile does not pin has none" '! pin debian-10 2>/dev/null'
check "a named pin is taken as it is" 'FLTH_LAYER_BOX_PIN="a/b 1" layer box-pin debian-13 | grep -Fx "a/b 1" >/dev/null'

# THE BOX IMAGE COMES FROM THE BOX, NOT VAGRANT'S CACHE: the catalogue pins the
# box's URL and SHA-256, and box.img is unpacked from it once.
catalogue="$tmp/catalogue" boxcache="$tmp/box-cache"
mkdir -p "$catalogue" "$tmp/bin"
printf 'image\n' > "$tmp/box.img"
tar -czf "$tmp/box.tar" -C "$tmp" box.img
mkdir -p "$tmp/other"
printf 'other\n' > "$tmp/other/box.img"
tar -czf "$tmp/other.box" -C "$tmp/other" box.img
sum="$( { sha256sum "$tmp/box.tar" 2>/dev/null || shasum -a 256 "$tmp/box.tar"; } | awk '{print $1}')"
cat > "$catalogue/debian-12.json" <<JSON
{"name": "cloud-image/debian-12", "versions": [{"version": "1", "providers": [
 {"name": "libvirt", "architecture": "amd64", "checksum_type": "sha256",
  "url": "https://boxes.example/debian-12-1.box", "checksum": "$sum"}]}]}
JSON
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo curl >> "$STUB_CALLS"
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then cp "$STUB_BOX" "$2"; exit 0; fi
    shift
done
exit 3
STUB
chmod +x "$tmp/bin/curl"
export STUB_CALLS="$tmp/curl-calls"
: > "$STUB_CALLS"
box_image() {
    PATH="$tmp/bin:$PATH" STUB_BOX="${STUB_BOX:-$tmp/box.tar}" \
        FLTH_LAYER_BOX_CATALOG="$catalogue" FLTH_LAYER_BOX_CACHE="$boxcache" FLTH_LAYER_ARCH=x86_64 \
        layer box-image "${box_name:-cloud-image/debian-12}" "${version:-1}" 2>"$tmp/box-err"
}
# shellcheck disable=SC2034  # read inside check's eval
image="$(box_image)"
check "the box image is unpacked from the box the catalogue pins" '[ -f "$image" ] && [ "$(cat "$image")" = image ]'
check "and it is read only" '[ ! -w "$image" ]'
check "the next call reads the cache, not the box" '[ "$(box_image)" = "$image" ] && [ "$(wc -l < "$STUB_CALLS" | tr -d " ")" = 1 ]'
check "another box than the catalogue pins is refused" \
    'STUB_BOX="$tmp/other.box" boxcache="$tmp/other-cache" box_image && false || [ ! -e "$tmp/other-cache"/*/box.img ]'
check "and it says which box it got" 'STUB_BOX="$tmp/other.box" boxcache="$tmp/other-cache-2" box_image; grep -F "pinned" "$tmp/box-err" >/dev/null'
check "a box that is not in the catalogue has none" 'box_name=cloud-image/debian-13 box_image && false || grep -F "no catalogue entry" "$tmp/box-err" >/dev/null'
check "a box version the catalogue does not pin has none" 'version=2 box_image && false || grep -F "no amd64 box" "$tmp/box-err" >/dev/null'

# A build that died leaves only its temporary directory, which stops nobody.
chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; mkdir "$root/.building-$k.dead"
check "after a dead build" 'build && layer use "$root" "$k" "$tmp/box.img" >/dev/null'

# The scrub, on a made-up tree.
# shellcheck disable=SC2034
scrub="$here/vagrant/guest/layer-scrub.sh"
check "the scrub refuses to run outside a guest" '! "$scrub" 2>"$tmp/err" && grep -q "nothing was touched" "$tmp/err"'
g="$tmp/guest"
# The public half of the key every box trusts until Vagrant replaces it.
boxkey="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN1YdxBpNlzxDqfJyw/QKow1F+wvG9hXGoqiysfJOn5Y vagrant insecure public key"
mkdir -p "$g"/etc/ssh "$g"/home/vagrant/.ssh "$g"/var/lib/dbus "$g"/var/lib/systemd "$g"/var/lib/apt/lists \
    "$g"/var/cache/apt/archives "$g"/var/log/journal/x "$g"/tmp "$g"/var/tmp "$g"/root \
    "$g"/var/lib/cloud/instances/i
echo data > "$g/var/log/cloud-init.log"
echo "$boxkey" > "$g/home/vagrant/.ssh/authorized_keys"
echo id > "$g/etc/machine-id"
echo log > "$g/var/log/syslog"
for f in var/lib/dbus/machine-id var/lib/systemd/random-seed etc/ssh/ssh_host_rsa_key var/cache/apt/archives/a.deb \
    var/lib/apt/lists/l var/log/journal/x/j tmp/t var/tmp/t root/.bash_history home/vagrant/.bash_history; do
    echo x > "$g/$f"
done
echo 'ssh-ed25519 BBBB someone@host' >> "$g/home/vagrant/.ssh/authorized_keys"
check "a key that is not the box's stops it, before anything goes" '! LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null && [ -s "$g/etc/machine-id" ] && [ -e "$g/tmp/t" ]'
echo "$boxkey" > "$g/home/vagrant/.ssh/authorized_keys"
echo 'ssh-ed25519 BBBB vagrant insecure public key' > "$g/home/vagrant/.ssh/authorized_keys"
check "another key under the box key's comment" '! LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null && [ -e "$g/tmp/t" ]'
echo "command=\"x\" $boxkey" > "$g/home/vagrant/.ssh/authorized_keys"
check "the box's key with options before it" '! LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null'
echo "ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA6NF8iallvQVp22WDkTkyrtvp9eWW6A8YVr+kz4TjGYe7gHzIw+niNltGEFHzD8+v1I2YJ6oXevct1YeS0o9HZyN1Q9qgCgzUFtdOKLv6IedplqoPkcmF0aYet2PkEDo3MlTBckFXPITAMzF8dJSIFo9D8HfdOV0IAdx4O7PtixWKn5y2hMNG0zQPyUecp4pzC6kivAIhyfHilFR61RGL+GPXQ2MWZWFYbAGjyiYJnAmCP3NOTd0jMZEnDkbUvxhMmBYSdETk1rRgm+R4LOzFUGaHqHDLKLX+FIPKcF96hrucXzcWyLbIbEgE98OHlnVYCzRdK8jlqm8tehUc9c9WhQ== another comment" > "$g/home/vagrant/.ssh/authorized_keys"
echo "$boxkey" >> "$g/home/vagrant/.ssh/authorized_keys"
# cloud-init's own line for root: the box's key, behind a command that refuses the login.
refuses="no-port-forwarding,no-agent-forwarding,no-X11-forwarding,command=\"echo 'Please login as the user \\\"debian\\\" rather than the user \\\"root\\\".';echo;sleep 10;exit 142\""
rootkeys="$g/root/.ssh/authorized_keys"
mkdir -p "$g/root/.ssh"
refused() { ! LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null && [ -e "$g/tmp/t" ]; }
echo "$refuses ssh-ed25519 BBBB someone@host" > "$rootkeys"
check "another key behind root's refusal" refused
echo "${refuses/exit 142/exec sh} $boxkey" > "$rootkeys"
check "the box's key behind another command" refused
echo "${refuses/debian/\$(sh)} $boxkey" > "$rootkeys"
check "the box's key behind a refusal that runs something" refused
echo "${refuses/debian/NONE} $boxkey" > "$rootkeys"
check "the box's key behind the placeholder its image ships" 'LAYER_SCRUB_ROOT="$g" "$scrub" >/dev/null 2>&1'
# That scrub passed, so it removed what the next refusals read: put one back.
: > "$g/tmp/t"
{ echo "$refuses $boxkey"; echo 'ssh-ed25519 BBBB someone@host'; } > "$rootkeys"
check "another key after root's refusal" refused
echo "$refuses $boxkey" > "$rootkeys"
cp "$rootkeys" "$tmp/userkeys"; cp "$g/home/vagrant/.ssh/authorized_keys" "$tmp/vagrantkeys"
cp "$tmp/userkeys" "$g/home/vagrant/.ssh/authorized_keys"
check "root's refusal in a user's file" refused
cp "$tmp/vagrantkeys" "$g/home/vagrant/.ssh/authorized_keys"
# THE BUILDING ENGINE'S OWN KEY IS TAKEN OUT FIRST: the QEMU engine seeds one
# into the guest to run the setup, and a layer keeps the box's key only.
echo "$boxkey" > "$g/home/vagrant/.ssh/authorized_keys"
echo 'ssh-ed25519 CCCC the engine seeded this' >> "$g/home/vagrant/.ssh/authorized_keys"
check "the building engine's own key is taken out" \
    'FLTH_LAYER_SEED_KEY="ssh-ed25519 CCCC" LAYER_SCRUB_ROOT="$g" "$scrub" >/dev/null && ! grep -F "CCCC" "$g/home/vagrant/.ssh/authorized_keys" >/dev/null'
echo "$boxkey" > "$g/home/vagrant/.ssh/authorized_keys"
echo 'ssh-ed25519 CCCC the engine seeded this' >> "$g/home/vagrant/.ssh/authorized_keys"
echo 'ssh-ed25519 DDDD another key' >> "$g/home/vagrant/.ssh/authorized_keys"
check "and another key still stops it" '! FLTH_LAYER_SEED_KEY="ssh-ed25519 CCCC" LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null'
# The whole scrub below runs with root's file as the box makes it.
cp "$tmp/vagrantkeys" "$g/home/vagrant/.ssh/authorized_keys"
mkdir -p "$g/etc/iscsi"; echo hostid > "$g/etc/hostid"; echo 'InitiatorName=iqn.1993-08.org.debian:01:abc' > "$g/etc/iscsi/initiatorname.iscsi"
check "the scrub" 'LAYER_SCRUB_ROOT="$g" "$scrub" >/dev/null'
check "cloud-init instance data gone" '[ ! -e "$g/var/lib/cloud/instances" ] && [ ! -e "$g/var/log/cloud-init.log" ]'
check "no host id" '[ ! -e "$g/etc/hostid" ]'
check "an iSCSI name is made anew" '[ "$(cat "$g/etc/iscsi/initiatorname.iscsi")" = "GenerateName=yes" ]'
check "machine id emptied" '[ -f "$g/etc/machine-id" ] && [ ! -s "$g/etc/machine-id" ]'
check "logs emptied" '[ -f "$g/var/log/syslog" ] && [ ! -s "$g/var/log/syslog" ]'
check "identity, caches, histories and scratch gone" '[ -z "$(cd "$g" && ls var/lib/dbus/machine-id var/lib/systemd/random-seed etc/ssh/ssh_host_rsa_key var/cache/apt/archives/a.deb var/lib/apt/lists/l var/log/journal/x/j tmp/t var/tmp/t root/.bash_history home/vagrant/.bash_history 2>/dev/null)" ]'
check "host keys are made again at boot" '[ -f "$g/etc/systemd/system/multi-user.target.wants/flth-host-keys.service" ]'
check "the box's key stays" 'grep -qF "$boxkey" "$g/home/vagrant/.ssh/authorized_keys"'

# The setup, as the building guest runs it: a changed kernel makes no layer.
guest_setup="$here/vagrant/guest/layer-setup.sh"
mkdir "$tmp/slashboot" && echo kernel > "$tmp/slashboot/vmlinuz-1"
setup_with() { printf '%s\n' "$1" > "$tmp/s.sh"; LAYER_BOOT_DIR="$tmp/slashboot" LAYER_SETUP_FILE="$tmp/s.sh" bash "$guest_setup" 2>"$tmp/err"; }
check "a setup that leaves the kernel" 'setup_with "echo ok >&2"'
check "a setup that adds a kernel" '! setup_with "echo k > $tmp/slashboot/vmlinuz-2" && grep -q "changed the kernel" "$tmp/err"'
check "a setup that replaces one in place" '! setup_with "echo other > $tmp/slashboot/vmlinuz-1" && grep -q "changed the kernel" "$tmp/err"'
check "a failing setup" '! setup_with "exit 3"'
check "the setup refuses to run outside a guest" '! LAYER_SETUP_FILE="$tmp/s.sh" bash "$guest_setup" 2>/dev/null'

echo "$checks checks, $failed failed"
[ "$failed" = 0 ]
