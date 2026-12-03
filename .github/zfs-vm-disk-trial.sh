#!/usr/bin/env bash
set -euo pipefail

report="${RUNNER_TEMP:?}/zfs-vm-disk-report.txt"
work="$(mktemp -d "$RUNNER_TEMP/zfs-disk.XXXXXXXX")"
export TMPDIR="$work"
pid=
exec 3> >(tee "$report")
report_pid=$!
cleanup() {
    local status=$?
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    if [ "$status" != 0 ]; then
        for log in "$work"/*.serial; do
            [ ! -f "$log" ] || tail -n 80 "$log" >&2
        done
        printf 'Trial failed (exit %s). See the step log.\n' "$status" >&3
    fi
    rm -rf "$work"
    exec 3>&-
    wait "$report_pid"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

device="$(findmnt -n -o MAJ:MIN -T "$work")"
host_stat="/sys/dev/block/$device/stat"
test -r "$host_stat"

# Linux reports 512-byte sectors in field 7. Host numbers cover the backing
# block device and include unrelated runner writes. sync -f drains writeback.
host_written() { awk '{printf "%.0f\n", $7 * 512}' "$host_stat"; }
measure() {
    local label="$1" start before
    shift
    sync -f "$work"
    before="$(host_written)"
    start=$SECONDS
    "$@"
    sync -f "$work"
    printf '%s seconds=%s host_write_bytes=%s\n' \
        "$label" "$((SECONDS - start))" "$(("$(host_written)" - before))" >&3
}

box_version="$(sed -n 's/.*"debian-13" => \["cloud-image\/debian-13", "\([^"]*\)"\].*/\1/p' vagrant/Vagrantfile)"
test -n "$box_version"
box_url="https://vagrantcloud.com/cloud-image/boxes/debian-13/versions/$box_version/providers/qemu/amd64/vagrant.box"
profile="$(ruby scripts/run-profile.rb resolve run-profiles/zfs.toml x86_64)"
release="$(awk '$1 == "release" {print $2}' <<<"$profile")"
test -n "$release"
printf 'input_box=%s kernel=%s host_device=%s\n' "$box_url" "$release" "$device" >&3
sha256sum run-profiles/prepare-zfs.sh >&3
printf '%s\n' 'Guest bytes are writes to vda since boot, sampled before shutdown. Preparation ends at sync; its clean shutdown is measured with image sealing.' >&3

measure current.download curl --fail --silent --show-error --location \
    --retry 3 --max-time 300 --output "$work/plain.box" "$box_url"
sha256sum "$work/plain.box" >&3
mkdir "$work/box"
measure current.extract tar -xf "$work/plain.box" -C "$work/box"
plain_disk="$work/box/box.img"
printf 'current.input box_bytes=%s qcow2_bytes=%s\n' \
    "$(stat -c %s "$work/plain.box")" "$(stat -c %s "$plain_disk")" >&3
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
    [[ "$sectors" =~ ^[0-9]+$ ]]
    printf '%s guest_write_bytes=%s\n' "$1" "$((sectors * 512))" >&3
}

boot() {
    local disk="$1" snapshot="$2" attempt
    ssh-keygen -q -t ed25519 -N '' -f "$work/$phase.key"
    cat > "$work/user-data" <<CLOUD
#cloud-config
users:
  - name: flth-trial
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$work/$phase.key.pub")
ssh_pwauth: false
ssh_authorized_keys: []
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
        kill -0 "$pid" || return 1
        if ssh_guest true </dev/null 2>/dev/null; then
            guest timeout 180 cloud-init status --wait </dev/null
            return
        fi
        sleep 2
    done
    echo "$phase VM did not accept SSH" >&2
    return 1
}

await_poweroff() {
    timeout 90 tail --pid="$pid" -f /dev/null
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
    test -s "$work/vmlinuz"
    test -s "$work/initrd"
    guest sync
}

seal_and_poweroff() {
    guest bash -s -- "$release" <<'GUEST'
set -euo pipefail
release="$1"
printf 'GRUB_TOP_LEVEL="/boot/vmlinuz-%s"\nGRUB_DEFAULT=0\n' "$release" > /etc/default/grub.d/zz-flth-trial.cfg
update-grub
first_kernel="$(awk '$1 == "linux" {print $2; exit}' /boot/grub/grub.cfg)"
[[ "$first_kernel" == */vmlinuz-"$release" ]]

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
printf 'current.prep_to_sync seconds=%s host_write_bytes=%s\n' \
    "$((SECONDS - prep_start))" "$(("$(host_written)" - prep_before))" >&3
report_guest_writes current.prep_to_sync
build_id="$(guest cat /etc/machine-id)"
measure image.seal_and_poweroff seal_and_poweroff

measure image.compact qemu-img convert -f qcow2 -O qcow2 "$work/build.qcow2" "$work/zfs.qcow2"
info="$(qemu-img info --output=json "$work/zfs.qcow2")"
jq -e '.format == "qcow2" and (has("backing-filename") | not)' <<<"$info" >/dev/null
printf 'image raw_bytes=%s qcow2_bytes=%s\n' \
    "$(jq -er '."virtual-size"' <<<"$info")" "$(stat -c %s "$work/zfs.qcow2")" >&3
compressed_size() { zstd -q -3 -c "$work/zfs.qcow2" | wc -c; }
start=$SECONDS
zstd_bytes="$(compressed_size)"
printf 'image.zstd zstd_bytes=%s seconds=%s\n' "$zstd_bytes" "$((SECONDS - start))" >&3
sha256sum "$work/zfs.qcow2" > "$work/base.sha256"

phase=verify
measure image.snapshot_boot boot "$work/zfs.qcow2" on
report_guest_writes image.snapshot_boot
verify_guest() {
    local prep_key verify_key actual_key
    prep_key="$(awk '{print $2, $3}' "$work/build.known-hosts")"
    verify_key="$(awk '{print $2, $3}' "$work/verify.known-hosts")"
    test -n "$verify_key"
    test "$prep_key" != "$verify_key"
    actual_key="$(ssh_guest "awk 'NF {print \$1, \$2}' ~/.ssh/authorized_keys")"
    test "$actual_key" = "$(awk '{print $1, $2}' "$work/verify.key.pub")"
    guest bash -s -- "$release" "$build_id" <<'GUEST'
set -euo pipefail
[ "$(uname -r)" = "$1" ]
[ -s /etc/machine-id ] && [ "$(cat /etc/machine-id)" != "$2" ]
modprobe zfs
test -c /dev/zfs
test "$(cat /sys/module/zfs/parameters/zfs_arc_max)" = 268435456
for package in zfs-dkms zfsutils-linux; do
    test "$(dpkg-query -W -f='${Version}' "$package")" = 2.3.9-0+deb13u1
done
versions="$(zfs version)"
printf '%s\n' "$versions"
grep -q '^zfs-2\.3\.9\>' <<<"$versions"
grep -q '^zfs-kmod-2\.3\.9\>' <<<"$versions"
test -e "/sys/dev/block/$(findmnt -n -o MAJ:MIN -T /tmp)"
GUEST
    guest bash -s -- verify < vagrant/guest/disk-tmp.sh
    guest bash -s -- /var/lib < tests/smoke-zfs/guest.sh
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
printf '%s\n' 'PASS: pinned kernel, ZFS module and tools, file-backed pool, disk-backed /tmp, fresh SSH keys and machine identity, unchanged base SHA-256.' >&3
