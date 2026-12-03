#!/usr/bin/env bash
set -Eeuo pipefail

report="${RUNNER_TEMP:?GitHub Actions must provide RUNNER_TEMP}/zfs-vm-disk-report.txt"
work=
pid=
exec 3> >(tee "$report")
report_pid=$!
cleanup() {
    local status=$?
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    if [ "$status" != 0 ] && [ -n "$work" ]; then
        for log in "$work"/*.serial; do
            [ ! -f "$log" ] || tail -n 80 "$log" >&2
        done
    fi
    [ -z "$work" ] || rm -rf "$work"
    exec 3>&-
    wait "$report_pid"
}
trap cleanup EXIT
fail() { printf 'Trial failed: %s\n' "$*" >&3; exit 1; }
trap 'printf "Trial failed at line %s (exit %s): %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&3' ERR
trap 'fail "interrupted by SIGINT"' INT
trap 'fail "interrupted by SIGTERM"' TERM

[ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] ||
    fail "expected a GitHub-hosted runner, got ${RUNNER_ENVIRONMENT:-unset}"
arch="$(uname -m)"
[ "$arch" = x86_64 ] || fail "expected x86_64, got $arch"
work="$(mktemp -d "$RUNNER_TEMP/zfs-disk.XXXXXXXX")"
export TMPDIR="$work"

box_version="$(sed -n 's/.*"debian-13" => \["cloud-image\/debian-13", "\([^"]*\)"\].*/\1/p' vagrant/Vagrantfile)"
[ -n "$box_version" ] || fail "missing the Debian 13 box pin in vagrant/Vagrantfile"
box_url="https://vagrantcloud.com/cloud-image/boxes/debian-13/versions/$box_version/providers/qemu/amd64/vagrant.box"
cache="${VAGRANT_HOME:-$HOME/.vagrant.d}/boxes/cloud-image-VAGRANTSLASH-debian-13/$box_version/amd64/qemu/box.img"

# Capture the actual runner before apt changes it. This trial measures a cold
# download and extraction, even if a local Vagrant box happens to be present.
df -B1 --output=source,fstype,size,used,avail,target "$work" >&3
for tool in qemu-system-x86_64 qemu-img vagrant; do
    if command -v "$tool" >/dev/null; then
        "$tool" --version | sed -n '1p' >&3
    else
        printf 'host_preinstalled %s=missing\n' "$tool" >&3
    fi
done
if [ -r "$cache" ]; then
    printf 'host_box_cache bytes=%s path=%s\n' "$(stat -c %s "$cache")" "$cache" >&3
else
    printf 'host_box_cache missing=%s\n' "$cache" >&3
fi

[ -c /dev/kvm ] || fail "missing character device /dev/kvm"
stat -c 'host_kvm_before %A %U:%G %n' /dev/kvm >&3
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    sudo chown "$(id -u)" /dev/kvm
fi
: <> /dev/kvm || fail "could not open /dev/kvm for reading and writing"
stat -c 'host_kvm_opened %A %U:%G %n' /dev/kvm >&3

# findmnt can return a filesystem's virtual device number (for example
# Btrfs). Try its source device before falling back to whole-runner counters.
device=
mount_source=
if mount_info="$(findmnt -rno SOURCE,FSTYPE,MAJ:MIN -T "$work")"; then
    read -r mount_source fstype device <<<"$mount_info"
    mount_source="${mount_source%%\[*}"
    printf 'host_mount source=%s fstype=%s mount_device=%s\n' "$mount_source" "$fstype" "$device" >&3
else
    printf 'host_mount findmnt could not resolve %s\n' "$work" >&3
fi
has_diskstats() {
    awk -v device="$1" '$1 ":" $2 == device {found=1} END {exit !found}' /proc/diskstats
}
if ! has_diskstats "$device" && [ -b "$mount_source" ]; then
    if ! device="$(lsblk -dnro MAJ:MIN "$mount_source")"; then
        printf 'host_mount lsblk could not resolve %s\n' "$mount_source" >&3
    fi
fi
if has_diskstats "$device"; then
    devices="$device"
    scope=mount-source
else
    devices="$(lsblk -dnro MAJ:MIN,TYPE | awk '$2 == "disk" {print $1}' | paste -sd ' ' -)"
    scope=runner-disks
fi
printf 'host_write_scope=%s devices=%s\n' "$scope" "${devices:-unavailable}" >&3

sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils zstd
for tool in qemu-system-x86_64 qemu-img cloud-localds zstd ruby jq; do
    command -v "$tool" >/dev/null || fail "required command missing after host setup: $tool"
done
qemu-system-x86_64 --version | sed -n '1p' >&3
qemu-img --version | sed -n '1p' >&3

# Linux reports 512-byte sectors in field 10 of /proc/diskstats. Include the
# counter scope in the report because unrelated runner writes are counted.
host_written() {
    awk -v devices="$devices" '
        index(" " devices " ", " " $1 ":" $2 " ") {sectors += $10; found=1}
        END {if (found) printf "%.0f\n", sectors * 512; else print "unavailable"}
    ' /proc/diskstats
}
report_host_writes() {
    local label="$1" start="$2" before="$3" after bytes=unavailable
    after="$(host_written)"
    if [[ "$before" != unavailable && "$after" != unavailable ]]; then
        bytes=$((after - before))
    fi
    printf '%s seconds=%s host_write_bytes=%s\n' "$label" "$((SECONDS - start))" "$bytes" >&3
}
measure() {
    local label="$1" start before
    shift
    printf 'Starting %s\n' "$label"
    sync -f "$work"
    before="$(host_written)"
    start=$SECONDS
    "$@"
    sync -f "$work"
    report_host_writes "$label" "$start" "$before"
}

profile="$(ruby scripts/run-profile.rb resolve run-profiles/zfs.toml x86_64)"
release="$(awk '$1 == "release" {print $2}' <<<"$profile")"
[ -n "$release" ] || fail "missing x86_64 kernel release in run-profiles/zfs.toml"
printf 'input_box=%s kernel=%s\n' "$box_url" "$release" >&3
sha256sum run-profiles/prepare-zfs.sh >&3
printf '%s\n' 'Guest bytes are writes to vda since boot, sampled before shutdown. Preparation ends at sync; its clean shutdown is measured with image sealing.' >&3

measure current.download curl --fail --silent --show-error --location \
    --retry 3 --max-time 300 --output "$work/plain.box" "$box_url"
sha256sum "$work/plain.box" >&3
mkdir "$work/box"
measure current.extract tar -xf "$work/plain.box" -C "$work/box"
plain_disk="$work/box/box.img"
[ -s "$plain_disk" ] || fail "extracted amd64 QEMU box is missing box.img"
box_bytes="$(stat -c %s "$work/plain.box")"
plain_bytes="$(stat -c %s "$plain_disk")"
printf 'current.input box_bytes=%s qcow2_bytes=%s\n' "$box_bytes" "$plain_bytes" >&3
measure current.overlay qemu-img create -f qcow2 -F qcow2 -b "$plain_disk" "$work/build.qcow2" 10G

ssh_guest() {
    ssh -T -p 2222 -i "$work/$phase.key" -o BatchMode=yes -o IdentitiesOnly=yes \
        -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new \
        -o "UserKnownHostsFile=$work/$phase.known-hosts" flth-trial@127.0.0.1 "$@"
}
guest() { ssh_guest sudo -n "$@"; }
report_guest_writes() {
    local sectors
    sectors="$(ssh_guest "awk '{print \$7}' /sys/block/vda/stat")"
    [[ "$sectors" =~ ^[0-9]+$ ]] || fail "$phase guest vda sectors written was not a number: $sectors"
    printf '%s guest_write_bytes=%s\n' "$1" "$((sectors * 512))" >&3
}

await_cloud_init() {
    local result status=0
    result="$(guest timeout 180 cloud-init status --wait --format json </dev/null)" || status=$?
    case "$status" in
        0 | 2) ;;
        *)
            printf '%s\n' "$result" >&3
            fail "$phase cloud-init status failed (exit $status)"
            ;;
    esac
    # Exit 2 means cloud-init completed with recoverable errors. Check that it
    # actually finished and keep its diagnostic in the report for both boots.
    printf '%s cloud-init exit=%s\n' "$phase" "$status" >&3
    jq -c '{status, extended_status, errors, recoverable_errors}' <<<"$result" >&3 ||
        fail "$phase cloud-init returned invalid status JSON"
    jq -e '.status == "done" and .errors == []' <<<"$result" >/dev/null ||
        fail "$phase cloud-init did not finish successfully"
}

boot() {
    local disk="$1" snapshot="$2" attempt public_key
    ssh-keygen -q -t ed25519 -N '' -f "$work/$phase.key"
    public_key="$(cat "$work/$phase.key.pub")"
    cat > "$work/user-data" <<CLOUD
#cloud-config
users:
  - name: flth-trial
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $public_key
ssh_pwauth: false
# Replace the box's inherited Vagrant key with the key for this boot.
ssh_authorized_keys:
  - $public_key
ssh_deletekeys: true
ssh_genkeytypes: [ed25519]
CLOUD
    printf 'instance-id: flth-%s\nlocal-hostname: flth-trial\n' "$phase" > "$work/meta-data"
    cloud-localds "$work/$phase.seed" "$work/user-data" "$work/meta-data"
    qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 2G -smp 1 \
        -display none -monitor none -serial "file:$work/$phase.serial" \
        -drive "file=$disk,if=virtio,format=qcow2,cache=writeback,discard=unmap,snapshot=$snapshot" \
        -drive "file=$work/$phase.seed,media=cdrom,format=raw,readonly=on" \
        -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22 </dev/null &
    pid=$!
    for ((attempt=0; attempt<150; attempt++)); do
        kill -0 "$pid" 2>/dev/null || fail "QEMU exited while booting $phase (pid $pid)"
        if ssh_guest true </dev/null 2>/dev/null; then
            await_cloud_init
            return
        fi
        sleep 2
    done
    ssh_guest true </dev/null || true
    fail "$phase VM did not accept SSH on 127.0.0.1:2222"
}

await_poweroff() {
    timeout 90 tail --pid="$pid" -f /dev/null || fail "$phase QEMU did not exit within 90 seconds of guest poweroff"
    wait "$pid"
    pid=
}

prepare() {
    guest bash -s < vagrant/guest/disk-tmp.sh
    guest bash -s < vagrant/guest/apt-ready.sh
    guest env FLTH_GUEST=1 FLTH_KERNEL_ARCH=x86_64 "FLTH_KERNEL_RELEASE=$release" \
        TMPDIR=/var/tmp bash -s < run-profiles/prepare-zfs.sh
}

copy_boot_files() {
    guest cat "/boot/vmlinuz-$release" > "$work/vmlinuz"
    guest cat "/boot/initrd.img-$release" > "$work/initrd"
    guest cat /proc/cmdline | ruby scripts/run-profile.rb cmdline > "$work/cmdline"
    [ -s "$work/vmlinuz" ] || fail "empty boot copy of /boot/vmlinuz-$release"
    [ -s "$work/initrd" ] || fail "empty boot copy of /boot/initrd.img-$release"
    guest sync
}

seal_and_poweroff() {
    guest bash -s -- "$release" <<'GUEST'
set -Eeuo pipefail
trap 'printf "Guest seal failed at line %s (exit %s): %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR
release="$1"
printf 'GRUB_TOP_LEVEL="/boot/vmlinuz-%s"\nGRUB_DEFAULT=0\n' "$release" > /etc/default/grub.d/zz-flth-trial.cfg
update-grub
first_kernel="$(awk '$1 == "linux" {print $2; exit}' /boot/grub/grub.cfg)"
if [[ "$first_kernel" != */vmlinuz-"$release" ]]; then
    echo "GRUB defaults to ${first_kernel:-no kernel}, expected vmlinuz-$release" >&2
    exit 1
fi

cloud-init clean --logs --seed
rm -f /etc/cloud/cloud.cfg.d/99_vagrant.cfg
systemctl stop systemd-random-seed.service
rm -f /var/lib/systemd/random-seed /var/lib/dbus/machine-id /etc/hostid
: > /etc/machine-id
rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys* /home/*/.ssh/authorized_keys*
rm -rf /var/cache/apt/archives/*.deb /var/cache/apt/*.bin /var/lib/apt/lists/* \
    /var/lib/dkms/zfs/*/build /tmp/* /var/tmp/* /var/lib/fs-linux-test-harness/boot-tmp/*
sync
fstrim /
sync
systemd-run --quiet --on-active=3s /usr/bin/systemctl poweroff
GUEST
    await_poweroff
}

phase=build
prep_start=$SECONDS
prep_before="$(host_written)"
measure current.boot boot "$work/build.qcow2" off
report_guest_writes current.boot
measure current.prepare prepare
measure current.copy_boot_files copy_boot_files
report_host_writes current.prep_to_sync "$prep_start" "$prep_before"
report_guest_writes current.prep_to_sync
build_id="$(guest cat /etc/machine-id)"
measure image.seal_and_poweroff seal_and_poweroff

measure image.compact qemu-img convert -f qcow2 -O qcow2 "$work/build.qcow2" "$work/zfs.qcow2"
info="$(qemu-img info --output=json "$work/zfs.qcow2")"
jq -e '.format == "qcow2" and (has("backing-filename") | not)' <<<"$info" >/dev/null ||
    fail "compaction did not produce standalone qcow2: $info"
raw_bytes="$(jq -er '."virtual-size"' <<<"$info")"
qcow2_bytes="$(stat -c %s "$work/zfs.qcow2")"
printf 'image raw_bytes=%s qcow2_bytes=%s\n' "$raw_bytes" "$qcow2_bytes" >&3
compressed_size() { zstd -q -3 -c "$work/zfs.qcow2" | wc -c; }
start=$SECONDS
zstd_bytes="$(compressed_size)"
printf 'image.zstd zstd_bytes=%s seconds=%s\n' "$zstd_bytes" "$((SECONDS - start))" >&3
sha256sum "$work/zfs.qcow2" > "$work/base.sha256"

phase=verify
measure image.snapshot_boot boot "$work/zfs.qcow2" on
report_guest_writes image.snapshot_boot
verify_guest() {
    local prep_key verify_key actual_key scratch
    prep_key="$(awk '{print $2, $3}' "$work/build.known-hosts")"
    verify_key="$(awk '{print $2, $3}' "$work/verify.known-hosts")"
    [ -n "$verify_key" ] || fail "snapshot boot did not record an SSH host key"
    [ "$prep_key" != "$verify_key" ] || fail "snapshot boot reused the builder SSH host key"
    actual_key="$(ssh_guest "awk 'NF {print \$1, \$2}' ~/.ssh/authorized_keys")"
    [ "$actual_key" = "$(awk '{print $1, $2}' "$work/verify.key.pub")" ] ||
        fail "snapshot guest authorized_keys did not contain exactly the verification key"
    guest bash -s -- "$release" "$build_id" <<'GUEST'
set -Eeuo pipefail
trap 'printf "Guest verification failed at line %s (exit %s): %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR
running="$(uname -r)"
if [ "$running" != "$1" ]; then
    echo "Guest booted $running; expected $1" >&2
    exit 1
fi
test -s /etc/machine-id
test "$(cat /etc/machine-id)" != "$2"
modprobe zfs
test -c /dev/zfs
test "$(cat /sys/module/zfs/parameters/zfs_arc_max)" = 268435456
for package in zfs-dkms zfsutils-linux; do
    test "$(dpkg-query -W -f='${Version}' "$package")" = 2.3.9-0+deb13u1
done
versions="$(zfs version)"
printf '%s\n' "$versions"
grep -Eq '^zfs-2\.3\.9(-|$)' <<<"$versions"
grep -Eq '^zfs-kmod-2\.3\.9(-|$)' <<<"$versions"
GUEST
    # A new directory directly under / is on the root filesystem. Keep pool
    # paths visible to the kernel and independent of how this guest mounts /tmp.
    scratch="$(guest mktemp -d /.flth-zfs-trial.XXXXXXXX)"
    printf 'image.smoke scratch_mount=' >&3
    guest findmnt -rn -o TARGET,SOURCE,FSTYPE -T "$scratch" >&3
    printf 'image.smoke tmp_mount=' >&3
    guest findmnt -rn -o TARGET,SOURCE,FSTYPE -T /tmp >&3 || printf 'unavailable\n' >&3
    guest env "TMPDIR=$scratch" bash -s -- "$scratch" < tests/smoke-zfs/guest.sh
    guest rmdir "$scratch"
    guest sync
}
measure image.smoke verify_guest
report_guest_writes image.through_smoke
stop_verified_guest() {
    guest systemd-run --quiet --on-active=3s /usr/bin/systemctl poweroff
    await_poweroff
}
measure image.snapshot_poweroff stop_verified_guest
sha256sum --check "$work/base.sha256"
printf '%s\n' 'PASS: pinned kernel, ZFS module and tools, file-backed pool on the guest root filesystem, fresh SSH keys and machine identity, unchanged base SHA-256.' >&3
