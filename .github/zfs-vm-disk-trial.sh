#!/usr/bin/env bash
set -Eeuo pipefail

inspect_disk() {
    local scrub_report="$1" status=0
    shift
    python3 -I .github/zfs-vm-disk-inspect.py "$@" > "$scrub_report" || status=$?
    cat "$scrub_report" || return
    return "$status"
}

# The fixture suite exercises the same exit-status gate without a VM.
if [ "${1:-}" = --inspect ]; then
    shift
    inspect_disk "$@"
    exit
fi

report="${RUNNER_TEMP:?GitHub Actions must provide RUNNER_TEMP}/zfs-vm-disk-report.txt"
work=
pid=
host_artifact=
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

printf 'runner_environment=%s runner_name=%s\n' "${RUNNER_ENVIRONMENT:-unset}" "${RUNNER_NAME:-unset}" >&3
out="${ZFS_DISK_OUT:?the workflow must name the directory the sealed disk is left in}"
# shellcheck source=.github/zfs-vm-disk-inputs.sh
. .github/zfs-vm-disk-inputs.sh
disk_inputs || fail "could not resolve publication inputs"
arch="$(uname -m)"
[ "$arch" = "$kernel_arch" ] || fail "expected $kernel_arch, got $arch"
work="$(mktemp -d "$RUNNER_TEMP/zfs-disk.XXXXXXXX")"
export TMPDIR="$work"
qemu="qemu-system-$kernel_arch"
case "$disk_arch" in
    amd64)
        qemu_packages=(qemu-system-x86)
        machine=(-machine "q35,accel=kvm" -cpu host)
        ;;
    arm64)
        # qemu-system-arm only Recommends ipxe-qemu on Ubuntu arm64, and the
        # virtio-net-pci boot needs its efi-virtio.rom (#432).
        qemu_packages=(qemu-system-arm qemu-efi-aarch64 ipxe-qemu)
        machine=(-machine "virt,highmem=on" -cpu "max,pauth-impdef=on")
        ;;
esac
cache="${VAGRANT_HOME:-$HOME/.vagrant.d}/boxes/cloud-image-VAGRANTSLASH-debian-13/$box_version/$disk_arch/libvirt/box.img"

# Capture the actual runner before apt changes it. This trial measures a cold
# download and extraction, even if a local Vagrant box happens to be present.
df -B1 --output=source,fstype,size,used,avail,target "$work" >&3
for tool in "$qemu" qemu-img vagrant; do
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

if [ "$disk_arch" = amd64 ]; then
    [ -c /dev/kvm ] || fail "missing character device /dev/kvm"
    stat -c 'host_kvm_before %A %U:%G %n' /dev/kvm >&3
    if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
        sudo chown "$(id -u)" /dev/kvm
    fi
    : <> /dev/kvm || fail "could not open /dev/kvm for reading and writing"
    stat -c 'host_kvm_opened %A %U:%G %n' /dev/kvm >&3
fi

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
sudo apt-get install -y --no-install-recommends "${qemu_packages[@]}" qemu-utils cloud-image-utils \
    ruby jq openssh-client e2fsprogs fdisk python3 curl util-linux
export PATH="$PATH:/usr/sbin:/sbin"
for tool in "$qemu" qemu-img cloud-localds ruby jq ssh debugfs mke2fs e2fsck sfdisk fallocate python3 curl; do
    command -v "$tool" >/dev/null || fail "required command missing after host setup: $tool"
done
python3 -I .github/test-zfs-vm-disk.py
"$qemu" --version | sed -n '1p' >&3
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

printf 'input_box=%s kernel=%s\n' "$box_url" "$release" >&3
sha256sum "$setup" >&3
printf '%s\n' 'Guest bytes are writes to vda. The seal sample excludes shutdown, which is included in host writes.' >&3

measure current.download curl --fail --silent --show-error --location \
    --retry 3 --max-time 300 --output "$work/plain.box" "$box_url"
sha256sum "$work/plain.box" >&3
printf '%s  %s\n' "$box_sha256" "$work/plain.box" | sha256sum --check --quiet ||
    fail "the downloaded box is not the pinned one"
mkdir "$work/box"
measure current.extract tar -xf "$work/plain.box" -C "$work/box"
plain_disk="$work/box/box.img"
if [ ! -s "$plain_disk" ]; then
    plain_disk="$work/box/box.qcow2"
fi
[ -s "$plain_disk" ] || fail "extracted $disk_arch box is missing box.img"
box_bytes="$(stat -c %s "$work/plain.box")"
plain_bytes="$(stat -c %s "$plain_disk")"
printf 'current.input box_bytes=%s qcow2_bytes=%s\n' "$box_bytes" "$plain_bytes" >&3
# Match the ext4 block size so virtio discards can unmap even a single block.
measure current.overlay qemu-img create -f qcow2 -o cluster_size=4096 -F qcow2 -b "$plain_disk" "$work/build.qcow2" 10G

ssh_guest() {
    ssh -T -p 2222 -i "$work/$phase.key" -o BatchMode=yes -o IdentitiesOnly=yes \
        -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new \
        -o "UserKnownHostsFile=$work/$phase.known-hosts" flth-trial@127.0.0.1 "$@"
}
guest() { ssh_guest sudo -n "$@"; }
guest_written() {
    local sectors
    sectors="$(ssh_guest "awk '{print \$7}' /sys/block/vda/stat")"
    [[ "$sectors" =~ ^[0-9]+$ ]] || fail "$phase guest vda sectors written was not a number: $sectors"
    printf '%s\n' "$((sectors * 512))"
}
report_guest_writes() {
    local bytes
    bytes="$(guest_written)"
    printf '%s guest_write_bytes=%s\n' "$1" "$bytes" >&3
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
    local disk="$1" snapshot="$2" attempt public_key memory=2G accelerator
    local -a destination=() seed=() firmware=()
    local -a boot_machine=("${machine[@]}")
    if [ "$disk_arch" = arm64 ]; then
        accelerator="$(scripts/qemu-tcg-accel.sh "$memory")" || return 1
        boot_machine+=(-accel "$accelerator")
    fi
    if [ "$phase" = build ]; then
        destination=(-drive "file=$work/zfs.raw,if=virtio,format=raw,cache=writeback,discard=unmap")
    fi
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
ssh_quiet_keygen: true
ssh:
  emit_keys_to_console: false
CLOUD
    printf 'instance-id: flth-%s\nlocal-hostname: flth-trial\n' "$phase" > "$work/meta-data"
    cloud-localds "$work/$phase.seed" "$work/user-data" "$work/meta-data"
    if [ "$disk_arch" = arm64 ]; then
        cp /usr/share/AAVMF/AAVMF_VARS.fd "$work/$phase.vars.fd"
        firmware=(-drive "if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/AAVMF/AAVMF_CODE.fd"
                  -drive "if=pflash,format=raw,unit=1,file=$work/$phase.vars.fd")
        seed=(-drive "file=$work/$phase.seed,if=none,id=flth-seed,format=raw,readonly=on"
              -device "virtio-blk-pci,drive=flth-seed")
    else
        seed=(-drive "file=$work/$phase.seed,media=cdrom,format=raw,readonly=on")
    fi
    "$qemu" "${boot_machine[@]}" ${firmware[@]+"${firmware[@]}"} -m "$memory" -smp 2 \
        -display none -monitor none -serial "file:$work/$phase.serial" \
        -drive "file=$disk,if=virtio,format=qcow2,cache=writeback,discard=unmap,snapshot=$snapshot" \
        ${destination[@]+"${destination[@]}"} \
        "${seed[@]}" \
        -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22 </dev/null &
    pid=$!
    for ((attempt=0; attempt<300; attempt++)); do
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

# THE PROFILE'S HOST HALF, exactly as scripts/lib/profile.sh's
# profile_host_prepare runs it for a run: the module is built here, on the
# host, and the guest's half only installs it. Without this the guest booted,
# found no /share/zfs-<release>.tar and failed (#374).
host_prepare() {
    local artifact bytes
    [ -n "${prepare:-}" ] || return 0
    artifact="$(FLTH_PROFILE_RELEASE="$release" FLTH_PROFILE_ARCH="$kernel_arch" \
        FLTH_PROFILE_DIR="$profile_dir" FLTH_SHARE="$work/share" \
        bash "$prepare" </dev/null | tail -n 1)" ||
        fail "the profile's host half failed: $prepare"
    [ -f "$artifact" ] || fail "the profile's host half left no artifact: '$artifact'"
    bytes="$(stat -c %s "$artifact")" || fail "could not size $artifact"
    printf 'host_prepare artifact=%s bytes=%s\n' "$artifact" "$bytes" >&3
    host_artifact="$artifact"
}

prepare() {
    guest bash -s < vagrant/guest/disk-tmp.sh
    guest bash -s < vagrant/guest/apt-ready.sh
    # The guest installs the tar at /share, which the trial's own share
    # directory is not: this machine has no virtiofs device, so the artifact
    # crosses the same SSH channel the recipe does.
    if [ -n "${host_artifact:-}" ]; then
        guest mkdir -p /share
        # shellcheck disable=SC2094  # the file is read here, written there
        guest tee "/share/$(basename "$host_artifact")" >/dev/null < "$host_artifact"
    fi
    guest env FLTH_GUEST=1 "FLTH_KERNEL_ARCH=$kernel_arch" "FLTH_KERNEL_RELEASE=$release" \
        TMPDIR=/var/tmp bash -s < "$setup"
}

copy_boot_files() {
    guest cat "/boot/vmlinuz-$release" > "$work/vmlinuz"
    guest cat "/boot/initrd.img-$release" > "$work/initrd"
    guest cat /proc/cmdline | ruby scripts/run-profile.rb cmdline > "$work/cmdline"
    [ -s "$work/vmlinuz" ] || fail "empty boot copy of /boot/vmlinuz-$release"
    [ -s "$work/initrd" ] || fail "empty boot copy of /boot/initrd.img-$release"
    guest sync
}

seal_guest() {
    guest bash -s -- "$release" "$disk_arch" <<'GUEST'
set -Eeuo pipefail
trap 'printf "Guest seal failed at line %s (exit %s): %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR
exec 3>&1 1>&2
release="$1"
disk_arch="$2"
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

copy_root() (
    # A non-recursive, private bind exposes the root filesystem under its
    # mountpoints. Tar never stats the live procfs, sysfs, tmpfs or devtmpfs.
    source_root="$(mktemp -d /run/flth-source.XXXXXXXX)"
    frozen=0
    trap '
        status=$?
        if [ "$frozen" = 1 ]; then
            fsfreeze --unfreeze "$source_root" || status=1
        fi
        if mountpoint -q "$source_root"; then
            umount "$source_root" || status=1
        fi
        rmdir "$source_root" || status=1
        exit "$status"
    ' EXIT
    # Bash resets caught signal handlers on entry to a subshell.
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mount --bind / "$source_root"
    mount --make-private "$source_root"
    # disk-tmp.sh may have covered the original /tmp with a bind mount.
    # Empty the directories from the same view that tar will read.
    find "$source_root/tmp" "$source_root/var/tmp" \
        "$source_root/var/lib/fs-linux-test-harness/boot-tmp" -mindepth 1 -delete
    mount -o remount,bind,ro "$source_root"

    # A read-only bind prevents atime writes by tar. Freeze the underlying
    # filesystem as well so other processes cannot change /var during the
    # copy. The extracting tar writes to the separate /dev/vdb filesystem.
    frozen=1
    fsfreeze --freeze "$source_root"
    tar --one-file-system --numeric-owner --xattrs --xattrs-include='*' --acls --sparse -C "$source_root" -cpf - . |
        tar --numeric-owner --xattrs --xattrs-include='*' --acls -C "$1" -xpf -
)

printf 'GRUB_TOP_LEVEL="/boot/vmlinuz-%s"\nGRUB_DEFAULT=0\n' "$release" > /etc/default/grub.d/zz-flth-trial.cfg
update-grub
first_kernel="$(awk '$1 == "linux" {print $2; exit}' /boot/grub/grub.cfg)"
if [[ "$first_kernel" != */vmlinuz-"$release" ]]; then
    echo "GRUB defaults to ${first_kernel:-no kernel}, expected vmlinuz-$release" >&2
    exit 1
fi

# Keep the rest of this boot's log in memory, so shutdown writes none to disk.
mkdir -p /run/systemd/journald.conf.d
printf '[Journal]\nStorage=volatile\n' > /run/systemd/journald.conf.d/zz-seal.conf
systemctl restart systemd-journald
for unit in rsyslog.service unattended-upgrades.service wtmpdb-update-boot.service; do
    systemctl stop "$unit" 2>/dev/null || true
done
systemctl stop systemd-random-seed.service
# Runtime masks last only until this poweroff.
systemctl mask --runtime wtmpdb-update-boot.service systemd-update-utmp.service \
    systemd-random-seed.service >/dev/null 2>&1 || true
cloud-init clean --logs --seed
rm -f /etc/cloud/cloud.cfg.d/99_vagrant.cfg
rm -f /var/lib/dkms/mok.key /var/lib/dkms/mok.pub /var/lib/systemd/credential.secret
rm -f /var/lib/systemd/random-seed /var/lib/dbus/machine-id /etc/hostid
: > /etc/machine-id
rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys* /home/*/.ssh/authorized_keys*
rm -f /root/.*_history /home/*/.*_history
rm -rf /var/log/journal/* /var/lib/cloud
find /var/log -type f -exec truncate -s 0 {} +
# A guest without DKMS has no /var/lib/dkms: since #368 the module is a
# package, so `find` on the absent directory exits 1 and took the seal with it.
[ ! -d /var/lib/dkms ] || find /var/lib/dkms -type d -name log -prune -exec rm -rf {} +
swapoff -a
rm -f /swap /swapfile /swapfile.[0-9]* /swap.img /var/swapfile /var/swap.img
rm -rf /var/crash/* /var/lib/systemd/coredump/* /var/lib/apport/coredump/*
rm -f /core /core.[0-9]* /vmcore /vmcore.*
rm -rf /var/lib/wtmpdb/*
rm -rf /var/cache/apt/archives/*.deb /var/cache/apt/*.bin /var/lib/apt/lists/* \
    /var/lib/dkms/zfs/*/build
sync

# Copy live files to an initially sparse disk. Keeping filesystem/partition
# identities and partition numbers preserves the existing GRUB menu and fstab.
target="$(mktemp -d /run/flth-root.XXXXXXXX)"
cleanup_target() {
    local status=$?
    if mountpoint -q "$target"; then
        umount -R "$target" || status=1
    fi
    rmdir "$target" || status=1
    exit "$status"
}
trap cleanup_target EXIT
test "$(findmnt -rn -o SOURCE -T /boot)" = /dev/vda1
test "$(findmnt -rn -o SOURCE -T /boot/efi)" = /dev/vda15
partid() { blkid -s PARTUUID -o value "/dev/vda$1"; }
disk_id="$(lsblk -dnro PTUUID /dev/vda)"
root_partid="$(partid 1)"
efi_partid="$(partid 15)"
root_type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709
bios_partition=
if [ "$disk_arch" = amd64 ]; then
    bios_partition="/dev/vdb14 : start=2048, size=6144, type=21686148-6449-6E6F-744E-656564454649, uuid=$(partid 14)"
else
    root_type=B921B045-1DF0-41C3-AF44-4C6F280D3FAE
fi
root_sectors=$((($(blockdev --getsz /dev/vdb) - 33 - 262144) / 8 * 8))
sfdisk /dev/vdb <<PARTITIONS
label: gpt
label-id: $disk_id
first-lba: 2048
/dev/vdb1 : start=262144, size=$root_sectors, type=$root_type, uuid=$root_partid
$bios_partition
/dev/vdb15 : start=8192, size=253952, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=$efi_partid
PARTITIONS
udevadm settle
root_id="$(blkid -s UUID -o value /dev/vda1)"
root_label="$(lsblk -nro LABEL /dev/vda1)"
efi_id="$(blkid -s UUID -o value /dev/vda15)"
efi_label="$(lsblk -nro LABEL /dev/vda15)"
mkfs.ext4 -q -b 4096 -L "$root_label" -U "$root_id" /dev/vdb1
mkfs.vfat -F 32 -n "${efi_label:-EFI}" -i "${efi_id//-/}" /dev/vdb15
mount /dev/vdb1 "$target"
copy_root "$target"
mount /dev/vdb15 "$target/boot/efi"
cp -R /boot/efi/. "$target/boot/efi/"
if [ "$disk_arch" = amd64 ]; then
    grub-install --recheck --target=i386-pc --boot-directory="$target/boot" /dev/vdb
else
    grub-install --recheck --target=arm64-efi --boot-directory="$target/boot" \
        --efi-directory="$target/boot/efi" --removable --no-nvram
fi
sync
fstrim --verbose "$target"
umount -R "$target"
rmdir "$target"
trap - EXIT
fresh_sha="$(sha256sum /dev/vdb | cut -d ' ' -f1)"
printf '%s %s %s\n' "$(awk '{print $7}' /sys/block/vda/stat)" \
    "$(awk '{print $7}' /sys/block/vdb/stat)" "$fresh_sha" >&3
systemd-run --quiet --on-active=3s /usr/bin/systemctl poweroff
GUEST
}

seal_and_poweroff() {
    local before result after copied extra
    before="$(guest_written)"
    result="$(seal_guest)"
    read -r after copied fresh_sha extra <<<"$result"
    [[ "$after" =~ ^[0-9]+$ && "$copied" =~ ^[0-9]+$ && "$fresh_sha" =~ ^[a-f0-9]{64}$ && -z "$extra" ]] ||
        fail "guest seal did not report disk writes and the fresh disk digest"
    printf 'image.seal_before_shutdown guest_write_bytes=%s\n' "$((after * 512 - before))" >&3
    printf 'image.fresh_disk guest_write_bytes=%s\n' "$((copied * 512))" >&3
    await_poweroff
}

phase=build
# The host half builds before any machine boots, so a failed build costs no boot.
host_prepare
truncate -s 10G "$work/zfs.raw"
prep_start=$SECONDS
prep_before="$(host_written)"
measure current.boot boot "$work/build.qcow2" off
report_guest_writes current.boot
measure current.prepare prepare
measure current.copy_boot_files copy_boot_files
report_host_writes current.prep_to_sync "$prep_start" "$prep_before"
report_guest_writes current.prep_to_sync
build_id="$(guest cat /etc/machine-id)"
mkdir -p "$out"
measure image.seal_and_poweroff seal_and_poweroff
seal_raw() {
    local before after
    before="$(stat -c %b "$work/zfs.raw")"
    python3 -I .github/zfs-vm-disk-inspect.py --seal "$work/zfs.raw" --fresh-sha256 "$fresh_sha" --architecture "$disk_arch" > "$work/seal.txt"
    cat "$work/seal.txt" >&3
    after="$(stat -c %b "$work/zfs.raw")"
    printf 'image.offline_discard raw_allocated_bytes_before=%s raw_allocated_bytes_after=%s\n' \
        "$((before * 512))" "$((after * 512))" >&3
}
measure image.offline_discard seal_raw
outside_sha="$(sed -n 's/^seal outside_sha256=//p' "$work/seal.txt")"
sealed_sha="$(sed -n 's/^seal sealed_sha256=//p' "$work/seal.txt")"
builder_key="$(awk '{print $2}' "$work/build.key.pub")"
inspect_disk "$work/scrub.txt" "$work/zfs.raw" "$build_id" "$builder_key" \
    --architecture "$disk_arch" --known-hosts "$work/build.known-hosts" --outside-sha256 "$outside_sha" \
    --sealed-sha256 "$sealed_sha" --metadata-dir "$out" --kernel-release "$release" >&3 ||
    fail "the sealed disk is not scrubbed"
# THE GUEST INSTALLS NO DKMS AND NO HEADERS: the host's container built the
# module into zfs-modules-<release>, so the OpenZFS source is the one behind
# zfsutils-linux, the package that arrives on the disk.
zfs_source="$(awk -F '\t' '$1 == "zfsutils-linux" {print $4 "/" $5}' "$out/PACKAGES.tsv")"
image_source="$(awk -F '\t' -v p="linux-image-$release" '$1 == p {print $4 "/" $5}' "$out/PACKAGES.tsv")"
if [[ -z "$zfs_source" || -z "$image_source" ]]; then
    fail "a source version is missing from the package list"
fi
box_stamp="${box_version%%.*}"
cat > "$out/SOURCES.md" <<SOURCES
# Sources and licences of this disk

This Debian 13 $disk_arch test VM disk is based on the Vagrant box cloud-image/debian-13
$box_version (SHA-256 $box_sha256), which the cloud-image project packaged
from official Debian cloud images, with a kernel and OpenZFS from Debian added
and the OpenZFS kernel module built from Debian's OpenZFS source.

| Part | Licence | Exact source |
| --- | --- | --- |
| Linux kernel image | GPL-2 (LICENSE.linux.txt, LICENSE.GPL-2.txt) | https://snapshot.debian.org/package/$image_source/ |
| OpenZFS tools and module | CDDL-1.0 and others (LICENSE.openzfs.txt) | https://snapshot.debian.org/package/$zfs_source/ |

The kernel and OpenZFS packages came from
https://snapshot.debian.org/archive/debian/20260915T000000Z/ (main contrib).
The module is built from Debian's OpenZFS source on the host, in a container,
by $prepare, and the guest installs it as zfs-modules-$release with $setup,
without headers or a compiler. Both recipes are in
https://github.com/antimatter-studios/fs-linux-test-harness.

Debian's source and build configuration for the base image are in the Debian
Cloud images project: https://salsa.debian.org/cloud-team/debian-cloud-images
The box packaging: https://github.com/alchemy-solutions/vagrant-cloud-images
Base image date: $box_stamp.

PACKAGES.tsv lists every installed package: binary package, architecture,
binary version, source package, source version. Find a package's source at
https://snapshot.debian.org/package/<source-package>/<source-version>/ and
download its .dsc file and every file that lists. Use the exact version,
including any epoch such as 1:. Each package's own licence is on the disk in
/usr/share/doc/<package>/copyright.
SOURCES
measure image.compact qemu-img convert -f raw -O qcow2 -S 4k -c -o compression_type=zstd "$work/zfs.raw" "$work/zfs.qcow2"
info="$(qemu-img info --output=json "$work/zfs.qcow2")"
raw_bytes="$(stat -c %s "$work/zfs.raw")"
jq -e --argjson bytes "$raw_bytes" \
    '.format == "qcow2" and ."virtual-size" == $bytes and (has("backing-filename") | not)' <<<"$info" >/dev/null ||
    fail "compaction did not produce a standalone qcow2 of the inspected size: $info"
qcow2_bytes="$(stat -c %s "$work/zfs.qcow2")"
printf 'image raw_bytes=%s qcow2_bytes=%s\n' "$raw_bytes" "$qcow2_bytes" >&3
measure image.compare qemu-img compare -f raw -F qcow2 "$work/zfs.raw" "$work/zfs.qcow2"
rm -f "$work/zfs.raw"
sha256sum "$work/zfs.qcow2" > "$work/base.sha256"

phase=verify
measure image.snapshot_boot boot "$work/zfs.qcow2" on
report_guest_writes image.snapshot_boot
verify_guest() {
    local verify_key reused actual_key scratch
    verify_key="$(awk '{print $2, $3}' "$work/verify.known-hosts")"
    [ -n "$verify_key" ] || fail "snapshot boot did not record an SSH host key"
    reused="$(awk 'NR == FNR { seen[$3] = 1; next } $3 in seen { reused = 1 } END { print reused + 0 }' \
        "$work/build.known-hosts" "$work/verify.known-hosts")"
    [ "$reused" = 0 ] || fail "snapshot boot reused a builder SSH host key"
    actual_key="$(ssh_guest "awk 'NF {print \$1, \$2}' ~/.ssh/authorized_keys")"
    [ "$actual_key" = "$(awk '{print $1, $2}' "$work/verify.key.pub")" ] ||
        fail "snapshot guest authorized_keys did not contain exactly the verification key"
    guest bash -s -- "$release" "$build_id" "$kernel_arch" "$zfs" <<'GUEST'
set -Eeuo pipefail
trap 'printf "Guest verification failed at line %s (exit %s): %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR
running="$(uname -r)"
if [ "$running" != "$1" ]; then
    echo "Guest booted $running; expected $1" >&2
    exit 1
fi
test "$(uname -m)" = "$3"
test -s /etc/machine-id
test "$(cat /etc/machine-id)" != "$2"
modprobe zfs
test -c /dev/zfs
test "$(cat /sys/module/zfs/parameters/zfs_arc_max)" = 268435456
# THE MODULE IS A PACKAGE, NOT zfs-dkms: the host built it for this kernel.
for package in "zfs-modules-$1" zfsutils-linux; do
    test "$(dpkg-query -W -f='${Version}' "$package")" = "$4"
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

# Hand off only the verified disk and its exact, checked layer inventory.
verified_sha="$(cut -d ' ' -f1 "$work/base.sha256")"
cp "$work/scrub.txt" "$out/SCRUB.txt"
mv "$work/zfs.qcow2" "$out/disk.qcow2"
manifest_sha="$(python3 -I .github/zfs-vm-disk-bundle.py create "$out" "$verified_sha")"
printf 'image.published_bytes sha256=%s\n' "$verified_sha" >&3
printf 'manifest_sha256=%s\n' "$manifest_sha" >> "${GITHUB_OUTPUT:?}"
