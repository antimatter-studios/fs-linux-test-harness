#!/usr/bin/env bash
# Exercise the published disk path with an anonymous, file-backed OCI registry.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
require_tool python3 "install Python 3" || finish zfs-disk
require_tool jq "apt-get install jq / brew install jq" || finish zfs-disk
require_tool sha256sum "apt-get install coreutils / brew install coreutils" || finish zfs-disk

harness="$SANDBOX/harness"
export REGISTRY="$SANDBOX/registry"
mkdir -p "$harness/vagrant/boxes" "$harness/vagrant/guest" "$harness/run-profiles" "$SANDBOX/bin" "$REGISTRY"
ln -s "$REPO/scripts" "$harness/scripts"
pin="$harness/run-profiles/zfs-disk.json"
fingerprint="$(ruby "$REPO/scripts/run-profile.rb" resolve "$REPO/run-profiles/zfs.toml" x86_64 |
    awk '$1 == "fingerprint" {print $2}')"
arm="$(ruby "$REPO/scripts/run-profile.rb" resolve "$REPO/run-profiles/zfs.toml" aarch64)"
check_contains "$arm" '6.12.107+deb13-arm64' "the bundled arm64 profile resolves its compilation recipe"

python3 - "$REGISTRY" "$harness" "$fingerprint" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

registry = Path(sys.argv[1])
harness = Path(sys.argv[2])
disk = b"x" * (1 << 20) + b"second chunk"
(registry / "disk").write_bytes(disk)

def sha(data):
    return hashlib.sha256(data).hexdigest()

vagrant = harness / "vagrant"
version = "20220101.1.0"
box_sha = sha(b"fixture box")
arm_box_sha = sha(b"fixture arm64 box")
script = b"true\n"
(vagrant / "Vagrantfile").write_text(f'"debian-13" => ["cloud-image/debian-13", "{version}"],\n')
(vagrant / "boxes/debian-13.json").write_text(json.dumps({
    "name": "cloud-image/debian-13",
    "versions": [{"version": version, "providers": [{
        "name": "libvirt", "architecture": "amd64", "checksum_type": "sha256", "checksum": box_sha,
    }, {
        "name": "libvirt", "architecture": "arm64", "checksum_type": "sha256", "checksum": arm_box_sha,
    }]}],
}))
for name in ("apt-ready.sh", "disk-tmp.sh"):
    (vagrant / "guest" / name).write_bytes(script)
(harness / "run-profiles/zfs-disk.json").write_text(json.dumps({
    "repository": "antimatter-studios/fs-linux-test-harness-zfs-disk",
    "guest": "debian-13", "architecture": "x86_64", "virtual_size_gib": 10,
    "profile_fingerprint": sys.argv[3], "box_version": version, "box_sha256": box_sha,
    "disk_tmp_sha256": sha(script), "apt_ready_sha256": sha(script),
}))

def layer(name, kind, data, hash_override=None):
    digest = "sha256:" + (hash_override or sha(data))
    (registry / digest).write_bytes(data)
    return {
        "annotations": {"org.opencontainers.image.title": name},
        "mediaType": "application/vnd.antimatter-studios." + kind,
        "digest": digest,
        "size": len(data),
    }

boot = {"vmlinuz": b"kernel-bytes\n", "initrd.img": b"initrd-bytes\n",
        "cmdline": b"root=/dev/vda2 console=ttyAMA0\n"}
for name, disk_sha in (("normal", sha(disk)), ("wrong-whole", "f" * 64)):
    chunks = (json.dumps({
        "algorithm": "sha256",
        "chunk_bytes": 1 << 20,
        "disk_bytes": len(disk),
        "disk_sha256": disk_sha,
        "chunks": [sha(disk[:1 << 20]), sha(disk[1 << 20:])],
        "virtual_size_gib": 10,
    }, indent=0) + "\n").encode()
    layers = [
        layer("disk.qcow2", "qcow2", disk, disk_sha),
        layer("chunks.json", "chunk-map.v1+json", chunks),
    ]
    manifest = json.dumps({
        "schemaVersion": 2,
        "artifactType": "application/vnd.antimatter-studios.vm-disk.v1",
        "layers": layers,
    }).encode()
    digest = "sha256:" + sha(manifest)
    (registry / digest).write_bytes(manifest)
    (registry / name).write_text(digest)
    if name == "normal":
        layers += [
            layer("vmlinuz", "kernel.v1", boot["vmlinuz"]),
            layer("initrd.img", "initrd.v1", boot["initrd.img"]),
            layer("cmdline", "cmdline.v1", boot["cmdline"]),
        ]
        pi = json.dumps({
            "schemaVersion": 2,
            "artifactType": "application/vnd.antimatter-studios.vm-disk.v1",
            "layers": layers,
        }).encode()
        pi_digest = "sha256:" + sha(pi)
        (registry / pi_digest).write_bytes(pi)
        (registry / "pi").write_text(pi_digest)
PY

cat > "$SANDBOX/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
url="${!#}"
args=("$@")
out=/dev/stdout
for ((i = 0; i < $#; i++)); do
    case "${args[i]}" in
        -o) out="${args[i+1]}" ;;
        --data-binary) payload="${args[i+1]}" ;;
    esac
done
# One dropped connection, which curl's own retry options would hide.
blip() {
    [ "${ZFS_REGISTRY_FAIL:-}" = "$1-blip" ] || return 0
    [[ "$*" == *"--retry 5 --retry-delay 2 --retry-connrefused"* ]] || exit 7
}
case "$url" in
    https://ghcr.io/token\?service=ghcr.io\&scope=repository:antimatter-studios/fs-linux-test-harness-guest-disk:pull,push)
        [[ "$*" == *"-u fixture:fixture"* ]]
        echo '{"token":"fixture-token"}' > "$out"
        ;;
    https://ghcr.io/token\?service=ghcr.io\&scope=repository:antimatter-studios/fs-linux-test-harness-*-disk:pull)
        printf 'token\n' >> "$REGISTRY/requests"
        [[ "$*" != *Authorization:* ]]
        if [ "${FLTH_TEST_REGISTRY_PRIVATE:-}" = 1 ] && [[ "$*" != *"-u fixture:fixture"* ]]; then
            exit 22
        fi
        [ "${ZFS_REGISTRY_FAIL:-}" != token ] || exit 22
        blip token "$@"
        echo '{"token":"fixture-token"}' > "$out"
        ;;
    https://ghcr.io/v2/antimatter-studios/fs-linux-test-harness-*-disk/*)
        printf '%s\n' "${url#*/fs-linux-test-harness-*-disk/}" >> "$REGISTRY/requests"
        [[ "$*" == *"Authorization: Bearer fixture-token"* ]]
        if [[ "$url" == */manifests/debian-11-amd64-box* ]]; then
            if [ "${FLTH_TEST_REGISTRY_NEW:-}" != 1 ]; then
                cat "$REGISTRY/$(cat "$REGISTRY/normal")" > "$out"
                printf '200'
            elif [[ "$*" == *"-X PUT"* ]]; then
                [ ! -e "$REGISTRY/published-tag.json" ]
                cp "${payload#@}" "$REGISTRY/published-tag.json"
                printf '201'
            elif [ -f "$REGISTRY/published-tag.json" ]; then
                cat "$REGISTRY/published-tag.json" > "$out"
                printf '200'
            else
                echo '{"errors":[{"code":"MANIFEST_UNKNOWN"}]}' > "$out"
                printf '404'
            fi
            exit
        fi
        case "${ZFS_REGISTRY_FAIL:-}:${url%/*}" in
            manifest:*/manifests) echo 'corrupt manifest' > "$out"; exit 0 ;;
            manifest-blip:*/manifests) blip manifest "$@" ;;
        esac
        if [ "$out" = /dev/stdout ]; then
            # The disk, the only request that streams.
            printf '%s\n' "$*" > "$REGISTRY/disk-args"
            if [ "${ZFS_REGISTRY_FAIL:-}" = disk-blip ] && [ ! -e "$REGISTRY/blipped" ]; then
                : > "$REGISTRY/blipped"
                head -c 1048580 "$REGISTRY/${url##*/}"
                exit 56
            fi
            if [ "${ZFS_REGISTRY_FAIL:-}" = disk-truncated ]; then
                cat "$REGISTRY/${url##*/}"
                if [[ "$*" == *"--write-out %{stderr}%{url_effective}"* ]]; then
                    printf '%s' 'https://blob.example.test/signed?token=fixture-signature' >&2
                fi
                exit 18
            fi
            cat "$REGISTRY/${url##*/}"
        else
            blip map "$@"
            cat "$REGISTRY/${url##*/}" > "$out"
        fi
        ;;
    *) echo "unexpected request $url" >&2; exit 99 ;;
esac
STUB
cat > "$SANDBOX/bin/oras" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$1" in
    login) [ "$(cat)" = fixture ] ;;
    push)
        [ "$2" = --export-manifest ]
        manifest="$REGISTRY/$(cat "$REGISTRY/normal")"
        chunks="$(jq -er '.layers[] | select(.annotations["org.opencontainers.image.title"] == "chunks.json") | .digest' "$manifest")"
        cmp disk.qcow2 "$REGISTRY/disk"
        cmp chunks.json "$REGISTRY/$chunks"
        cp "$manifest" "$3"
        ;;
    *) exit 99 ;;
esac
STUB
cat > "$SANDBOX/bin/qemu-img" <<'STUB'
#!/bin/sh
echo '{"format":"qcow2","virtual-size":10737418240}'
STUB
chmod +x "$SANDBOX/bin/"*
export PATH="$SANDBOX/bin:$PATH"

set_pin() {
    ruby -rjson -e 'path, digest = ARGV; pin = JSON.parse(File.read(path)); pin["manifest_digest"] = digest; File.write(path, JSON.generate(pin))' "$pin" "$1"
}
fetch() {
    python3 -I "$REPO/scripts/published-disk.py" "$pin" "$1" debian-13 x86_64 "${2:-$fingerprint}" "${3:-10G}"
}

set_pin UNPUBLISHED
check_eq "$(fetch "$SANDBOX/cold")" "" "an unpublished pin leaves compilation available"
normal="$(cat "$REGISTRY/normal")"
set_pin "$normal"
check_eq "$(fetch "$SANDBOX/cold" changed)" "" "changed kernel or preparation bytes bypass the registry"
check_eq "$(fetch "$SANDBOX/cold" "$fingerprint" 8G)" "" "a disk smaller than the published layout uses compilation"
box="$harness/vagrant/boxes/debian-13.json"
cp "$box" "$SANDBOX/original-box"
ruby -pi -e 'sub(/"checksum": "[0-9a-f]+"/, %q("checksum": "changed"))' "$box"
check_eq "$(fetch "$SANDBOX/cold")" "" "a changed amd64 box pin bypasses the registry"
cp "$SANDBOX/original-box" "$box"
check_eq "$([ -f "$REGISTRY/requests" ] && echo contacted)" "" "ineligible inputs make zero registry requests"

fetch "$SANDBOX/cold" > "$SANDBOX/first" & first=$!
fetch "$SANDBOX/cold" > "$SANDBOX/second" & second=$!
wait "$first"; check_eq "$?" 0 "the first cold pull verifies successfully"
wait "$second"; check_eq "$?" 0 "a second process can use the same verified cache"
disk="$SANDBOX/cold/published-disks/${normal#sha256:}/disk.qcow2"
check_eq "$(cat "$SANDBOX/first")|$(cat "$SANDBOX/second")" "$disk|$disk" "both callers see the digest-keyed disk"
check_eq "$(wc -l < "$REGISTRY/requests" | tr -d ' ')" 4 "two cold callers share one token, manifest, map and disk transfer"
check_eq "$(cmp "$disk" "$REGISTRY/disk"; echo $?)" 0 "the cached disk has the exact publisher bytes"
check_eq "$(fetch "$SANDBOX/cold" "$fingerprint" 64G)" "$disk" "larger disk settings reuse the same published base"

failure() {
    local out rc=0
    out="$(fetch "$SANDBOX/bad" 2>&1)" || rc=$?
    check_eq "$rc" 1 "$1 fails the boot"
    check_contains "$out" "$2" "the failure names $1"
    check_lacks "$out" "fixture-token" "the error omits registry authorization"
    if [ -n "${3:-}" ]; then
        check_contains "$out" "$3" "the failure identifies the serving host and runner"
        check_lacks "$out" "fixture-signature" "the error omits the signed redirect query"
    fi
    check_eq "$(find "$SANDBOX/bad" -name disk.qcow2 -o -name '*.partial')" "" "a failed pull leaves no disk or staging copy"
}
ZFS_REGISTRY_FAIL=token failure "the anonymous registry request" "curl failed (exit 22)"
ZFS_REGISTRY_FAIL=manifest failure "the wrong manifest digest" "OCI manifest digest mismatch"
set_pin "$(cat "$REGISTRY/wrong-whole")"
failure "a wrong whole-disk digest with correct chunks" "whole disk digest mismatch"
set_pin "$normal"
disk_blob="$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["layers"][0]["digest"]' "$REGISTRY/$normal")"
disk_requests() { grep -c "blobs/$disk_blob" "$REGISTRY/requests"; }
printf 'short' > "$REGISTRY/$disk_blob"
: > "$REGISTRY/requests"
RUNNER_NAME=fixture-runner ZFS_REGISTRY_FAIL=disk-truncated failure "a truncated disk transfer" \
    "ended at chunk 0" "curl exit 18, endpoint blob.example.test, runner fixture-runner"
check_eq "$(disk_requests)" 3 "a transfer that keeps ending early is tried three times"
cp "$REGISTRY/disk" "$REGISTRY/$disk_blob"
printf 'X' | dd of="$REGISTRY/$disk_blob" bs=1 seek=1048576 conv=notrunc 2>/dev/null
: > "$REGISTRY/requests"
failure "a corrupt second chunk" "disk chunk 1 digest mismatch"
check_eq "$(disk_requests)" 1 "a wrong digest is never retried"
cp "$REGISTRY/disk" "$REGISTRY/$disk_blob"
for what in token manifest map disk; do
    : > "$REGISTRY/requests"
    ZFS_REGISTRY_FAIL="$what-blip" fetch "$SANDBOX/blip-$what" > "$SANDBOX/out" 2> "$SANDBOX/err"
    check_eq "$?" 0 "one network error on the $what request does not fail the job"
done
check_eq "$(disk_requests)|$(grep -c '^token$' "$REGISTRY/requests")" "2|2" "a second disk transfer asks for a fresh token"
check_eq "$(cmp "$(cat "$SANDBOX/out")" "$REGISTRY/disk"; echo $?)" 0 "the second transfer starts from an empty file"
check_contains "$(cat "$REGISTRY/disk-args")" "--speed-limit 100000 --speed-time 60" "a stalled disk transfer is cut off"
check_lacks "$(cat "$REGISTRY/disk-args")" "--max-time" "a slow disk transfer is not"
check_eq "$(cd "${disk%/*}" && shopt -s dotglob && printf '%s ' *)" "chunks.json disk.qcow2 manifest.json " "no registry answer stays in the cache entry"

# Drive the boot handoff with the real profile and engine functions, stopping
# at the Vagrant boundary. Each boot attempt stamps its own key and seed.
. "$REPO/scripts/lib/common.sh"
FLTH_HARNESS="$harness"
FLTH_CACHE_DIR="$SANDBOX/cold"
FLTH_MACHINE_DIR="$SANDBOX/machine"
# The engine cases below fork; name the directory they must leave alone so a
# subshell case cannot shadow it (shellcheck SC2031).
machine_dir="$FLTH_MACHINE_DIR"
# These cases exercise the Linux boot path on either unit-test host.
uname() {
    if [ "$1" = -s ]; then echo Linux; else command uname "$@"; fi
}
FLTH_PROFILE_NAME=zfs FLTH_PROFILE_ARCH=x86_64 FLTH_PROFILE_ID="$fingerprint"
CFG_vm_guest=debian-13 CFG_vm_disk=10G CFG_vm_ssh_port=50200
export FLTH_VM_NAME=flth-test
mkdir -p "$FLTH_MACHINE_DIR"
engine_state() { echo stopped; }
engine_destroy() { rm -f "$FLTH_MACHINE_DIR/published-base"; }
confirmed_stopped() { :; }
unfinished_boot_marker() { echo "$FLTH_MACHINE_DIR/unfinished"; }
engine_vagrant_tmpdir() { echo "$SANDBOX"; }
engine_vagrant_ssh_port() { echo "$1"; }
engine_ssh_close() { :; }
engine_vagrant_forget_attached() { :; }
engine_ssh_config() { :; }
engine_vagrant_up() { printf '%s|%s\n' "$FLTH_VM_DISPOSABLE" "$FLTH_VM_BOOT_KERNEL"; }
engine_vagrant_prepare_disk_tmp() { bad "published boot must not prepare disk scratch on the base"; return 1; }
boot_engine() { echo "compile boot $*"; return 1; }

out="$(profile_prepare 2>&1)"
check_eq "$?" 0 "the matching profile prepares without starting a compile boot"
check_contains "$out" "using the verified published disk" "the profile reports which boot path it selected"
check_eq "$(cat "$FLTH_MACHINE_DIR/published-base")" "$disk" "the selected disk reaches the engine"
check_eq "$(engine_up)" '1|' "the engine boots disposable and without exported compile artifacts"
cp "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key.pub" "$SANDBOX/key-first"
cp "$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" "$SANDBOX/seed-first"
check_eq "$(engine_up)" '1|' "the engine can boot disposable again"
cmp -s "$SANDBOX/key-first" "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key.pub"
check_eq "$?" 1 "a new boot generates a distinct SSH key"
check_eq "$(find "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key" -perm 600 | wc -l | tr -d ' ')" 1 "only the owner can read the key"
cmp -s "$SANDBOX/seed-first" "$FLTH_MACHINE_DIR/nocloud-seed/seed.iso"
check_eq "$?" 1 "a new boot writes a fresh NoCloud seed"
seed_before="$(cat "$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key" | shasum)"
for tool in ssh-keygen python3; do
    (eval "$tool() { return 1; }"; engine_up) >/dev/null 2>&1
    check_eq "$?" 1 "a failed $tool fails the boot"
    check_eq "$(cat "$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key" | shasum)" \
        "$seed_before" "a failed $tool keeps the last key and seed"
    check_eq "$([ -e "$FLTH_MACHINE_DIR/nocloud-seed.new" ] && echo left)" "" "a failed $tool leaves nothing half made"
done
(mv() { return 1; }; profile_prepare) >/dev/null 2>&1
check_eq "$?" 1 "a marker that cannot be written fails the preparation"
check_eq "$([ -e "$FLTH_MACHINE_DIR/published-base.new" ] && echo left)" "" "and leaves no half-written marker"

# A refused memory check, then each way out of it, with the engine's real state
# and destroy functions and a vagrant that reads the real Vagrantfile and refuses
# a missing key file for every command, as Vagrant does.
cat > "$SANDBOX/vagrant.rb" <<'RUBY'
require "rbconfig"
RbConfig::CONFIG.update("host_os" => "linux-gnu", "host_cpu" => "x86_64")
class File
  class << self
    %i[exist? readable? writable?].each do |name|
      real = File.method(name)
      define_method(name) { |path| path == "/dev/kvm" || real.call(path) }
    end
  end
end
class Config
  def initialize(name, seen) ; @name, @seen = name, seen ; end
  def respond_to_missing?(*) ; true ; end
  def method_missing(name, *args, **_)
    key = "#{@name}.#{name}"
    return @seen[key.chomp("=")] = args.first if key.end_with?("=")
    yield Config.new(key, @seen) if block_given?
    Config.new(key, @seen)
  end
end
module Vagrant
  def self.has_plugin?(name) ; name == "vagrant-qemu" ; end
  def self.configure(_) ; yield Config.new("config", SEEN) ; end
end
SEEN = {}
load ARGV[0]
key = SEEN["config.ssh.private_key_path"]
abort "private_key_path file must exist: #{key}" if key && !File.file?(key)
RUBY
cat > "$SANDBOX/bin/vagrant" <<STUB
#!/usr/bin/env bash
ruby "$SANDBOX/vagrant.rb" "$REPO/vagrant/Vagrantfile" || exit 1
echo "\$1" >> "$SANDBOX/vagrant-calls"
[ "\$1" != status ] || echo "0,default,state,not_created"
STUB
chmod +x "$SANDBOX/bin/vagrant"
# shellcheck disable=SC2030,SC2034,SC2317,SC2329,SC1090 # its own subshell, read and called by the sourced libraries
stuck() (
    FLTH_MACHINE_DIR="$SANDBOX/stuck-$1" FLTH_MACHINE_NAME=flth-test
    FLTH_SHARE_HOST="$SANDBOX/share" CFG_vm_memory=2G CFG_vm_cpus=1 CFG_vm_deadline_minutes=10
    HOST_MEMORY_RESERVE_MIB=1024 BOX_RETRY_FIRST_WAIT=1 FLTH_QEMU_TB_LIMIT_MIB=0
    for lib in qemu-memory engine-vagrant; do . "$REPO/scripts/lib/$lib.sh"; done
    for name in boot_engine host_memory_check job_guests_mib; do
        eval "$(awk -v start="$name() {" 'index($0, start) == 1 {on = 1} on {print} /^}/ {on = 0}' "$REPO/scripts/vm.sh")"
    done
    engine_vagrant_prepare_disk_tmp() { return 1; }
    engine_vagrant_ssh_port() { echo "$1"; }
    engine_ssh_config() { :; }
    watchdog_start() { :; }
    engine_prepare
    host_memory_mib() { echo 100; }
    profile_prepare && boot_engine && { echo "the memory check let a boot through"; return 1; }
    if [ ! -s "$FLTH_MACHINE_DIR/published-base" ] || [ -e "$FLTH_MACHINE_DIR/nocloud-seed" ]; then
        echo "the refusal did not leave a base with no key"
        return 1
    fi
    : > "$SANDBOX/vagrant-calls"
    host_memory_mib() { echo 999999; }
    if [ "$1" = up ]; then
        profile_prepare && boot_engine && [ -f "$FLTH_MACHINE_DIR/nocloud-seed/ssh-key" ]
    else
        engine_destroy && [ ! -e "$FLTH_MACHINE_DIR/published-base" ]
    fi
)
for way in up destroy; do
    out="$(stuck "$way" 2>&1)"
    check_eq "$?" 0 "after a refused memory check, $way works (${out##*$'\n'})"
    check_contains "$out" "not enough host memory" "the memory check refused the boot before $way"
    check_contains "$(cat "$SANDBOX/vagrant-calls")" "$way" "Vagrant accepted the $way"
done

arm_id="$(awk '$1 == "fingerprint" {print $2}' <<<"$arm")"
arm_pin="$harness/run-profiles/zfs-disk-aarch64.json"
out="$(FLTH_PROFILE_ARCH=aarch64 FLTH_PROFILE_ID="$arm_id" profile_prepare 2>&1)"
check_contains "$out" "compile boot --persist" "arm64 without a pin goes through the compile boot"
# shellcheck disable=SC2031  # stuck changes this only inside its subshell
check_eq "$([ -f "$FLTH_MACHINE_DIR/published-base" ] && echo published)" "" "switching to compile clears the published boot record"

ruby -rjson -rdigest -e '
    pin = JSON.parse(File.read(ARGV[0]))
    pin["architecture"] = "aarch64"
    pin["profile_fingerprint"] = ARGV[2]
    pin["box_sha256"] = Digest::SHA256.hexdigest("fixture arm64 box")
    File.write(ARGV[1], JSON.generate(pin))
' "$pin" "$arm_pin" "$arm_id"
out="$(FLTH_PROFILE_ARCH=aarch64 FLTH_PROFILE_ID="$arm_id" profile_prepare 2>&1)"
check_eq "$?" 0 "the matching arm64 pin prepares without starting DKMS"
check_contains "$out" "using the verified published disk" "the arm64 profile reports the published boot"
# shellcheck disable=SC2031  # stuck changes this only inside its subshell
check_eq "$(cat "$FLTH_MACHINE_DIR/published-base")" "$disk" "the selected arm64 disk reaches the engine"
out="$(FLTH_PROFILE_ARCH=aarch64 profile_prepare 2>&1)"
check_contains "$out" "compile boot --persist" "a changed arm64 profile fingerprint bypasses its pin"

chmod u+w "$disk"
printf 'X' | dd of="$disk" bs=1 conv=notrunc 2>/dev/null
out="$(fetch "$SANDBOX/cold" 2>&1)"
check_eq "$?" 0 "a changed cached disk is fetched again"
check_contains "$out" "disk chunk 0 digest mismatch" "cache integrity is checked before reuse"
check_eq "$(cmp "$disk" "$REGISTRY/disk"; echo $?)" 0 "the new copy has the publisher's bytes"
rm -f "${disk%/*}/chunks.json"
out="$(fetch "$SANDBOX/cold" 2>&1)"
check_eq "$?|$([ -f "${disk%/*}/chunks.json" ] && echo whole)" "0|whole" "an incomplete cache entry is fetched again"

chmod u+w "$disk"
printf 'X' | dd of="$disk" bs=1 conv=notrunc 2>/dev/null
printf 'X' | dd of="$REGISTRY/$disk_blob" bs=1 conv=notrunc 2>/dev/null
: > "$REGISTRY/requests"
out="$(profile_prepare 2>&1)"
check_eq "$?" 1 "a bad cached disk with a bad replacement fails profile preparation"
check_lacks "$out" "compile boot" "the profile does not compile after an integrity error"
check_eq "$(disk_requests)" 1 "the replacement is fetched once"
check_eq "$([ -e "$disk" ] && echo kept)" "" "the damaged disk is gone"
# GUEST BASE DISKS (#355, stage 2): a machine with no run profile boots its
# guest's box disk, published unchanged and checked the same way.
python3 - "$REPO" <<'PY2'
import hashlib, json, sys
from pathlib import Path
repo = Path(sys.argv[1])
names = sorted(p.stem for p in (repo / "guest-disks").glob("*.json"))
assert names == ["debian-11-amd64", "debian-12-amd64", "debian-12-arm64", "debian-13-amd64", "debian-13-arm64", "rpi-arm64"], names
vagrantfile = (repo / "vagrant/Vagrantfile").read_text()
recipe = hashlib.sha256(
    (repo / ".github/guest-disk-publish.sh").read_bytes()
    + (repo / ".github/guest-disk-chunks.py").read_bytes()).hexdigest()[:16]
for name in names:
    pin = json.loads((repo / "guest-disks" / f"{name}.json").read_bytes())
    assert pin["repository"] == "antimatter-studios/fs-linux-test-harness-guest-disk", name
    assert pin["manifest_digest"].startswith("sha256:"), f"{name}: {pin['manifest_digest']}"
    assert pin["publisher_content_key"] == f"{name}-box{pin['box_sha256'][:16]}-r{recipe}", \
        f"{name}: {pin['publisher_content_key']} does not name the current publisher recipe r{recipe}"
    arch = name.rsplit("-", 1)[1]
    assert pin["architecture"] == {"amd64": "x86_64", "arm64": "aarch64"}[arch], name
    if pin["guest"] == "rpi":
        source = json.loads((repo / "vagrant/boxes/rpi.json").read_bytes())
        assert (pin["box_url"], pin["box_sha256"]) == (source["url"], source["sha256"]), name
        assert f'"{source["url"]}"' in vagrantfile and f'"{source["name"]}"' in vagrantfile, name
        continue
    catalog = json.loads((repo / f"vagrant/boxes/{pin['guest']}.json").read_bytes())
    assert f'"{pin["guest"]}" => ["{catalog["name"]}", "{pin["box_version"]}"]' in vagrantfile, name
    providers = [p for v in catalog["versions"] if v["version"] == pin["box_version"]
                 for p in v["providers"] if p["architecture"] == arch]
    assert [(p["url"], p["checksum"]) for p in providers] == [(pin["box_url"], pin["box_sha256"])], name
PY2
check_eq "$?" 0 "every guest's checked-in pin names the box the Vagrantfile and its catalog pin"

cp "$REGISTRY/disk" "$REGISTRY/$disk_blob"
mkdir -p "$harness/guest-disks"
guest_pin="$harness/guest-disks/debian-13-amd64.json"
ruby -rjson -e '
    pin = JSON.parse(File.read(ARGV[0]))
    guest = pin.slice("repository", "guest", "architecture", "virtual_size_gib", "box_version", "box_sha256")
    File.write(ARGV[1], JSON.generate(guest.merge("manifest_digest" => ARGV[2])))
' "$pin" "$guest_pin" UNPUBLISHED
guest_fetch() {
    python3 -I "$REPO/scripts/published-disk.py" guest "$guest_pin" "$SANDBOX/guest" debian-13 "${1:-x86_64}" "${2:-10G}"
}
check_eq "$(guest_fetch)" "" "an unpublished guest pin selects nothing"
ruby -rjson -e 'p = JSON.parse(File.read(ARGV[0])); p["manifest_digest"] = ARGV[1]; File.write(ARGV[0], JSON.generate(p))' "$guest_pin" "$normal"
guest_disk="$SANDBOX/guest/published-disks/${normal#sha256:}/disk.qcow2"
check_eq "$(guest_fetch)" "$guest_disk" "a published guest pin fetches and verifies the box disk"
check_eq "$(cmp "$guest_disk" "$REGISTRY/disk"; echo $?)" 0 "the guest disk has the publisher's bytes"
check_eq "$(guest_fetch aarch64)" "" "a guest pin is not used for the other architecture"
check_eq "$(guest_fetch x86_64 8G)" "" "a disk setting smaller than the box is refused"
ruby -pi -e 'sub(/"checksum": "[0-9a-f]+"/, %q("checksum": "changed"))' "$box"
check_eq "$(guest_fetch)" "" "a guest pin whose box the catalog no longer names selects nothing"
cp "$SANDBOX/original-box" "$box"
chmod u+w "$guest_disk"
printf 'X' | dd of="$guest_disk" bs=1 conv=notrunc 2>/dev/null
out="$(guest_fetch 2>&1)"
check_contains "$out" "disk chunk 0 digest mismatch" "a damaged cached guest disk is found"
check_eq "$(cmp "$guest_disk" "$REGISTRY/disk"; echo $?)" 0 "and fetched again"

rpi_url=https://github.com/christhomas/vagrant-rpi-bookworm-arm64/releases/download/v1.0.0/rpi-arm64.box
printf '%s\n' '"christhomas/vagrant-rpi-bookworm-arm64"' "\"$rpi_url\"" >> "$harness/vagrant/Vagrantfile"
rpi_sha="$(printf 'fixture rpi box' | shasum -a 256 | cut -d' ' -f1)"
printf '{"name":"christhomas/vagrant-rpi-bookworm-arm64","url":"%s","sha256":"%s"}\n' "$rpi_url" "$rpi_sha" \
    > "$harness/vagrant/boxes/rpi.json"
rpi_pin="$harness/guest-disks/rpi-arm64.json"
pi_digest="$(cat "$REGISTRY/pi")"
printf '{"manifest_digest":"%s","repository":"antimatter-studios/fs-linux-test-harness-zfs-disk","guest":"rpi","architecture":"aarch64","virtual_size_gib":10,"box_name":"christhomas/vagrant-rpi-bookworm-arm64","box_version":"1.0.0","box_url":"%s","box_sha256":"%s"}\n' \
    "$pi_digest" "$rpi_url" "$rpi_sha" > "$rpi_pin"
rpi_fetch() { python3 -I "$REPO/scripts/published-disk.py" guest "$rpi_pin" "$SANDBOX/guest" rpi aarch64 10G; }
rpi_disk="$SANDBOX/guest/published-disks/${pi_digest#sha256:}/disk.qcow2"
check_eq "$(rpi_fetch)" "$rpi_disk" "the Pi guest's pin fetches its disk"
check_eq "$(cat "${rpi_disk%/*}/vmlinuz")|$(cat "${rpi_disk%/*}/initrd.img")|$(cat "${rpi_disk%/*}/cmdline")" \
    "kernel-bytes|initrd-bytes|root=/dev/vda2 console=ttyAMA0" "and verifies the boot files beside it"
chmod u+w "${rpi_disk%/*}/vmlinuz"
printf 'X' > "${rpi_disk%/*}/vmlinuz"
out="$(rpi_fetch 2>&1)"
check_eq "$?" 0 "a damaged cached Pi boot file is fetched again"
check_eq "$(cat "${rpi_disk%/*}/vmlinuz")" kernel-bytes "restoring the publisher's kernel bytes"
rpi_set_pin() {
    ruby -rjson -e 'path, digest = ARGV; pin = JSON.parse(File.read(path)); pin["manifest_digest"] = digest; File.write(path, JSON.generate(pin))' "$rpi_pin" "$1"
}
rpi_set_pin "$normal"
out="$(rpi_fetch 2>&1)"
check_eq "$?" 1 "a Pi pin whose manifest has no boot files fails"
check_contains "$out" "unexpected OCI layer for vmlinuz" "naming the missing boot file"
rpi_set_pin "$pi_digest"
ruby -rjson -e 'p = JSON.parse(File.read(ARGV[0])); p["sha256"] = "0" * 64; File.write(ARGV[0], JSON.generate(p))' "$harness/vagrant/boxes/rpi.json"
check_eq "$(rpi_fetch)" "" "a Pi pin whose box checksum is not the recorded one selects nothing"

# A publisher rerun can find the content tag after an interrupted read-back.
debian_11_source="$REPO/.github/guest-disk-sources/debian-11-amd64.json"
jq -e --slurpfile source "$debian_11_source" '
    $source[0] as $box
    | .name == $box.box_name and any(
        .versions[] | select(.version == $box.box_version) | .providers[];
        .name == "libvirt" and .architecture == "amd64" and
        .url == $box.box_url and .checksum_type == "sha256" and .checksum == $box.box_sha256
    )
' "$REPO/vagrant/boxes/debian-11.json" >/dev/null
check_eq "$?" 0 "the Debian 11 publisher source matches the libvirt catalog"
publisher() {
    local verb="$1"
    shift
    (cd "$REPO" && GITHUB_ACTOR=fixture GHCR_TOKEN=fixture GITHUB_SERVER_URL=https://github.com \
        GITHUB_REPOSITORY=fixture/harness GITHUB_SHA=fixture \
        bash .github/guest-disk-publish.sh "$verb" debian-11-amd64 "$@")
}
mkdir -p "$SANDBOX/private-pin" "$SANDBOX/public-pin" "$SANDBOX/first-push"
out="$(FLTH_TEST_REGISTRY_PRIVATE=1 publisher pin "$SANDBOX/private-pin" "$normal" 2>&1)"
check_eq "$?" 1 "an existing Debian 11 tag with no anonymous access fails publication"
check_contains "$out" "published disk curl failed (exit 22)" "the failure comes from the anonymous consumer"
check_eq "$([ -e "$SANDBOX/private-pin/debian-11-amd64.json" ] && echo written)" "" \
    "failed anonymous read-back leaves no Debian 11 pin artifact"
out="$(publisher pin "$SANDBOX/public-pin" "$normal" 2>&1)"
check_eq "$?" 0 "an existing Debian 11 tag with anonymous access can be pinned"
check_eq "$(jq -r .manifest_digest "$SANDBOX/public-pin/debian-11-amd64.json")" "$normal" \
    "the Debian 11 pin records the verified OCI digest"
out="$(FLTH_TEST_REGISTRY_PRIVATE=1 publisher pin "$SANDBOX/public-pin" "$normal" 2>&1)"
check_eq "$?" 1 "a reused output directory still requires anonymous read-back"
check_eq "$([ -e "$SANDBOX/public-pin/debian-11-amd64.json" ] && echo written)" "" \
    "a failed retry leaves no stale pin artifact in a reused directory"

out="$(FLTH_TEST_REGISTRY_NEW=1 GITHUB_OUTPUT="$SANDBOX/publisher-key" publisher key 2>&1)"
check_eq "$?" 0 "the publisher recognizes an unpublished Debian 11 content key"
check_contains "$(cat "$SANDBOX/publisher-key")" "exists=false" "the first run needs to publish the box disk"
key="$(sed -n 's/^key=//p' "$SANDBOX/publisher-key")"
cp "$REGISTRY/disk" "$SANDBOX/first-push/disk.qcow2"
python3 -I "$REPO/.github/guest-disk-chunks.py" "$REGISTRY/disk" > "$SANDBOX/first-push/chunks.json"
out="$(FLTH_TEST_REGISTRY_NEW=1 FLTH_TEST_REGISTRY_PRIVATE=1 publisher push "$SANDBOX/first-push" "$key" 2>&1)"
check_eq "$?" 1 "a new upload whose anonymous read-back fails is rejected"
check_contains "$out" "published disk curl failed (exit 22)" "the new upload fails at anonymous read-back"
check_eq "$([ -e "$SANDBOX/first-push/debian-11-amd64.json" ] && echo written)" "" \
    "the first upload leaves no pin artifact until it is anonymously readable"
out="$(FLTH_TEST_REGISTRY_NEW=1 publisher pin "$SANDBOX/first-push" "$normal" 2>&1)"
check_eq "$?" 0 "the publisher can recover a first upload once it is anonymously readable"
check_eq "$(jq -r .manifest_digest "$SANDBOX/first-push/debian-11-amd64.json")" "$normal" \
    "the first upload yields a pin with the anonymously verified digest"

# The engine picks the guest's pin only with no run profile, and only on Linux.
out="$(
    # shellcheck disable=SC1091
    . "$REPO/scripts/lib/engine-qemu.sh"
    engine_qemu_guest_arch() { echo x86_64; }
    FLTH_CACHE_DIR="$SANDBOX/guest" CFG_vm_guest=debian-13 CFG_vm_disk=10G
    rm -f "$machine_dir/published-base"
    engine_qemu_guest_base 2>&1 && cat "$machine_dir/published-base"
    CFG_vm_guest=debian-12
    rm -f "$machine_dir/published-base"
    engine_qemu_guest_base && echo "debian-12:$([ -e "$machine_dir/published-base" ] && echo chosen)"
)"
check_contains "$out" "using the verified published debian-13 disk" "the engine reports the guest's base disk"
check_contains "$out" "$guest_disk" "the guest's base disk reaches the engine"
check_eq "${out##*debian-12:}" "" "a guest with no pin leaves the engine's refusal in place"

# The publisher's chunk map is the one published-disk.py checks.
map="$(python3 -I "$REPO/.github/guest-disk-chunks.py" "$REGISTRY/disk")"
check_eq "$(ruby -rjson -e 'm = JSON.parse(ARGV[0]); puts [m["chunks"].size, m["disk_bytes"], m["virtual_size_gib"]].join(" ")' "$map")" \
    "2 $(wc -c < "$REGISTRY/disk" | tr -d ' ') 10" "the chunk map covers every byte of the box disk"
cat > "$SANDBOX/bin/qemu-img" <<'STUB'
#!/bin/sh
echo '{"format":"qcow2","virtual-size":1000,"backing-filename":"x"}'
STUB
out="$(python3 -I "$REPO/.github/guest-disk-chunks.py" "$REGISTRY/disk" 2>&1)"
check_eq "$?" 1 "a box disk with a backing file or partial GiB is refused"
check_contains "$out" "expected a standalone qcow2" "and the refusal says why"

# A STALE PIN (#381): the checked-in pin must name the fingerprint the bundled
# profile resolves to. A profile change that does not republish the disk makes
# published-disk.py select nothing, so the QEMU engine refuses the profile and
# every Vagrant leg rebuilds from the box, with nothing red. Republish with
# zfs-vm-disk-trial.yml and check in its zfs-disk-pin-amd64 artifact.
pinned="$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["profile_fingerprint"]' "$REPO/run-profiles/zfs-disk.json")"
check_eq "$pinned" "$fingerprint" \
    "run-profiles/zfs-disk.json pins the fingerprint run-profiles/zfs.toml resolves to (republish via zfs-vm-disk-trial.yml if not)"
finish zfs-disk
