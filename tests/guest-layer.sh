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
    info) sed -n '1s/^backing \(.*\)/backing file: \1/p' "$last" ;;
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
printf 'mtools\ne2fsprogs\n' > "$tmp/packages"
key() { FLTH_LAYER_WEEK="${week:-2026-W49}" layer key "${box_name:-debian-12}" "${box_version:-1}" "${kernel:-stock}" "${disk:-32G}" "$tmp/setup.sh" "$tmp/packages"; }
# shellcheck disable=SC2034  # first and scrub are read inside check's eval
first="$(key)"
check "a key is a SHA-256" '[ "${#first}" = 64 ]'
check "the same inputs, the same key" '[ "$(key)" = "$first" ]'
printf '# why\ne2fsprogs\n\nmtools  # fat\n' > "$tmp/packages"
check "order, comments and blanks of the list change nothing" '[ "$(key)" = "$first" ]'
check "another box" '[ "$(box_name=debian-13 key)" != "$first" ]'
check "another box version" '[ "$(box_version=2 key)" != "$first" ]'
check "another kernel" '[ "$(kernel=6.18 key)" != "$first" ]'
check "another disk size" '[ "$(disk=64G key)" != "$first" ]'
check "another week" '[ "$(week=2026-W50 key)" != "$first" ]'
echo openssl >> "$tmp/packages"
check "another package" '[ "$(key)" != "$first" ]'
printf 'mtools\ne2fsprogs\n' > "$tmp/packages"
echo true >> "$tmp/setup.sh"
check "another setup script" '[ "$(key)" != "$first" ]'
check "no setup script is an error" '! layer key b 1 k 32G "$tmp/none" "$tmp/packages" 2>/dev/null'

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
cp -r "$root/$k" "$tmp/good"
restore() { chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; cp -r "$tmp/good" "$root/$k"; }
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
restore; mv "$root/$k/layer.qcow2" "$tmp/elsewhere.qcow2"; ln -s "$tmp/elsewhere.qcow2" "$root/$k/layer.qcow2"
check "a layer that is a link" 'skipped "" "is a link"'
chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; mkdir "$root/$k"
check "an empty folder with the key's name does not block a build" 'build && layer use "$root" "$k" "$tmp/box.img" >/dev/null'

mkdir -p "$tmp/vh/boxes/cloud-image-VAGRANTSLASH-debian-12/1/amd64/libvirt"
echo b > "$tmp/vh/boxes/cloud-image-VAGRANTSLASH-debian-12/1/amd64/libvirt/box.img"
check "the box image is found where Vagrant keeps it" '[ "$(VAGRANT_HOME="$tmp/vh" layer box-image cloud-image/debian-12 1)" = "$tmp/vh/boxes/cloud-image-VAGRANTSLASH-debian-12/1/amd64/libvirt/box.img" ]'
check "a box not downloaded has none" '! VAGRANT_HOME="$tmp/vh" layer box-image cloud-image/debian-12 2 2>/dev/null'

# A build that died leaves only its temporary directory, which stops nobody.
chmod -R u+w "${root:?}"; rm -rf "${root:?}/${k:?}"; mkdir "$root/.building-$k.dead"
check "after a dead build" 'build && layer use "$root" "$k" "$tmp/box.img" >/dev/null'

# The scrub, on a made-up tree.
# shellcheck disable=SC2034
scrub="$here/vagrant/guest/layer-scrub.sh"
check "the scrub refuses to run outside a guest" '! "$scrub" 2>"$tmp/err" && grep -q "nothing was touched" "$tmp/err"'
g="$tmp/guest"
mkdir -p "$g"/etc/ssh "$g"/home/vagrant/.ssh "$g"/var/lib/dbus "$g"/var/lib/systemd "$g"/var/lib/apt/lists \
    "$g"/var/cache/apt/archives "$g"/var/log/journal/x "$g"/tmp "$g"/var/tmp "$g"/root \
    "$g"/var/lib/cloud/instances/i
echo data > "$g/var/log/cloud-init.log"
echo 'ssh-rsa AAAA vagrant insecure public key' > "$g/home/vagrant/.ssh/authorized_keys"
echo id > "$g/etc/machine-id"
echo log > "$g/var/log/syslog"
for f in var/lib/dbus/machine-id var/lib/systemd/random-seed etc/ssh/ssh_host_rsa_key var/cache/apt/archives/a.deb \
    var/lib/apt/lists/l var/log/journal/x/j tmp/t var/tmp/t root/.bash_history home/vagrant/.bash_history; do
    echo x > "$g/$f"
done
echo 'ssh-ed25519 BBBB someone@host' >> "$g/home/vagrant/.ssh/authorized_keys"
check "a key that is not the box's stops it, before anything goes" '! LAYER_SCRUB_ROOT="$g" "$scrub" 2>/dev/null && [ -s "$g/etc/machine-id" ] && [ -e "$g/tmp/t" ]'
echo 'ssh-rsa AAAA vagrant insecure public key' > "$g/home/vagrant/.ssh/authorized_keys"
check "the scrub" 'LAYER_SCRUB_ROOT="$g" "$scrub" >/dev/null'
check "cloud-init instance data gone" '[ ! -e "$g/var/lib/cloud/instances" ] && [ ! -e "$g/var/log/cloud-init.log" ]'
check "machine id emptied" '[ -f "$g/etc/machine-id" ] && [ ! -s "$g/etc/machine-id" ]'
check "logs emptied" '[ -f "$g/var/log/syslog" ] && [ ! -s "$g/var/log/syslog" ]'
check "identity, caches, histories and scratch gone" '[ -z "$(cd "$g" && ls var/lib/dbus/machine-id var/lib/systemd/random-seed etc/ssh/ssh_host_rsa_key var/cache/apt/archives/a.deb var/lib/apt/lists/l var/log/journal/x/j tmp/t var/tmp/t root/.bash_history home/vagrant/.bash_history 2>/dev/null)" ]'
check "host keys are made again at boot" '[ -f "$g/etc/systemd/system/multi-user.target.wants/flth-host-keys.service" ]'
check "the box's key stays" 'grep -q "vagrant insecure" "$g/home/vagrant/.ssh/authorized_keys"'

# What the Vagrantfile tells the provider.
# On Linux the Vagrantfile refuses a host without KVM, before it configures anything.
if command -v ruby >/dev/null 2>&1 && { [ "$(uname -s)" != Linux ] || { [ -r /dev/kvm ] && [ -w /dev/kvm ]; }; }; then
    cat > "$tmp/vagrantfile.rb" <<'RUBY'
class Any
  attr_reader :set
  def initialize; @set = {}; @kids = {}; end
  def method_missing(name, *args)
    return @set[name.to_s.chomp("=")] = args.first if name.to_s.end_with?("=")
    yield(self) if block_given?
    return @set[name.to_s] if @set.key?(name.to_s)
    @kids[name] ||= Any.new
  end
  def respond_to_missing?(*); true; end
  def provider(name)
    yield(@qemu ||= Any.new) if name == "qemu"
  end
  def qemu = @qemu
end
module Vagrant
  def self.configure(_)
    config = Any.new
    yield config
    vm = config.vm
    puts "image=#{vm.qemu&.set&.fetch("image_path", nil).inspect} insert=#{config.ssh.set["insert_key"].inspect}"
  end
  def self.has_plugin?(*) = true
end
load ARGV[0]
RUBY
    export FLTH_VM_NAME=t FLTH_VM_GUEST=debian-12 FLTH_VM_MEMORY=1G FLTH_VM_CPUS=1 FLTH_VM_DISK=32G \
        FLTH_VM_SSH_PORT=50022 FLTH_VM_DEADLINE_MINUTES=10 FLTH_VM_QMP=/tmp/q FLTH_VM_SLOTS=1 \
        FLTH_VM_DISPOSABLE=0 FLTH_VM_CONSOLE_LOG=/tmp/c FLTH_VM_MEM_DIR=/tmp FLTH_QEMU_DIR=/usr/share/qemu
    seen() { ruby "$tmp/vagrantfile.rb" "$here/vagrant/Vagrantfile" 2>"$tmp/err" | tail -1; }
    check "without a layer the provider keeps the box" '[ "$(seen)" = "image=nil insert=nil" ]'
    check "a layer becomes the provider's image" '[ "$(FLTH_VM_LAYER=/c/layer.qcow2 seen)" = "image=[\"/c/layer.qcow2\"] insert=nil" ]'
    check "the building boot keeps the box key" '[ "$(FLTH_VM_LAYER_BUILD=1 seen)" = "image=nil insert=false" ]'
    check "a relative layer is refused" '[ -z "$(FLTH_VM_LAYER=layer.qcow2 seen)" ] && grep -q "absolute path" "$tmp/err"'
else
    echo "SKIP: no ruby or no KVM, the Vagrantfile checks did not run" >&2
fi

echo "$checks checks, $failed failed"
[ "$failed" = 0 ]
