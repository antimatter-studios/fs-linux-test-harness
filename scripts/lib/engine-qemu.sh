# shellcheck shell=bash
#
# lib/engine-qemu.sh — the engine interface (lib/engine.sh) on QEMU itself, with
# no Vagrant (#355, stage 1). Chosen with FLTH_ENGINE=qemu; Vagrant stays the
# default until both have run side by side for a release.
#
# WHAT IT BOOTS. A guest's published disk (scripts/published-disk.py, which the
# engine or lib/profile.sh records in the machine directory as `published-base`).
# On Linux it is the Debian cloud box's disk; on macOS under HVF it is the Pi
# box's disk, booted from the kernel, initrd and root command line published
# beside that disk, with no UEFI firmware. The
# disk is read-only and is never written: each boot runs on a qcow2 overlay whose
# backing file it is. A disposable boot's overlay is unlinked as soon as QEMU has
# it open, so it is gone when QEMU exits, however it exits, as snapshot=on did
# under Vagrant. `engine_up --persist` boots on a kept overlay instead, the
# machine's own disk, which later disposable boots then sit on.
#
# WHAT IT REUSES. SSH, the seed disk, QMP hot-plug of a run's tree, QEMU's
# monitor, liveness and the kill are the same code as the Vagrant engine's, which
# never asked Vagrant for any of it: that file is sourced, and only what Vagrant
# did for the harness is defined again below. When Vagrant goes (#355, stage 5)
# the shared half moves to a file of its own.
#
# THE QEMU COMMAND LINE IS THE ONE VAGRANT BUILT. vagrant-qemu's driver and
# vagrant/Vagrantfile, argument for argument: the machine, cpu, smp, memory, the
# user network with its SSH forward, a virtio disk, the readline monitor `mon0`
# and the serial chardev `ser0` with its log, `-parallel null -monitor none
# -display none -vga none` then `-vga std` (#70), the memfd backend, the root ports
# and QMP (#222), the NoCloud seed and a run profile's kernel. Two things differ:
# the overlay is a file this engine makes, where Vagrant had `snapshot=on`, and the
# run disk has detect-zeroes=unmap, so zeroes the guest writes cost no host disk.
#
# NO ARCHITECTURE IS WRITTEN IN. The guest is the host's architecture, from
# uname, unless FLTH_GUEST_ARCH names the other one under TCG (flth_guest_arch),
# and the binary is qemu-system-<guest>. The accelerator is KVM when /dev/kvm can
# be opened on Linux, HVF on macOS, and TCG otherwise or when asked
# (scripts/qemu-tcg-accel.sh sizes its translation cache). An x86_64 guest is
# q35 on SeaBIOS; an aarch64 guest is virt,highmem=on on UEFI (edk2: AAVMF on
# Linux, Homebrew's on macOS), its variables a copy per machine, as the Vagrant
# provider did, and its seed a virtio disk, since virt has no CD-ROM bus.
#
# WHAT THE TASKS SHARE IS STATE. QEMU's pidfile, the forwarded SSH port, the
# record that the machine was made, and the boot's overlay and sockets are under
# FLTH_STATE_DIR (engine_qemu_state_dir and the qmp/ and tmp/ directories); only
# what is large and kept, a --persist boot's disk and its UEFI variables, is
# with the machine in the cache.

# shellcheck source=scripts/lib/engine-common.sh
. "$FLTH_HARNESS/scripts/lib/engine-common.sh"

# A cold boot takes time; the Vagrantfile's boot_timeout. Then a graceful halt is
# given this long before QEMU is killed.
ENGINE_QEMU_BOOT_TIMEOUT="${FLTH_QEMU_BOOT_TIMEOUT:-600}"
ENGINE_QEMU_HALT_WAIT="${FLTH_QEMU_HALT_WAIT:-60}"

# The directory whose path names a running QEMU on its command line (its pidfile
# is in it), and which holds this engine's record of the machine: the pid, the
# SSH port and `created`. engine_qemu_state_dir is in lib/engine-common.sh,
# which reads it to keep the two engines from booting beside each other.
engine_identity() { engine_qemu_state_dir; }

engine_qemu_dir() { engine_identity; }
# What a --persist boot keeps: large, and regenerable, so cache.
engine_qemu_kept_dir() { printf '%s/qemu\n' "$FLTH_MACHINE_DIR"; }
engine_qemu_kept_disk() { printf '%s/disk.qcow2\n' "$(engine_qemu_kept_dir)"; }
engine_qemu_kept_vars() { printf '%s/efivars.fd\n' "$(engine_qemu_kept_dir)"; }
# A PREPARED GUEST LAYER (scripts/guest-layer.sh). Off unless FLTH_LAYER_DIR
# and FLTH_LAYER_SETUP are both set, and not with a run profile, which prepares
# a disk of its own. The layer is the machine's base, so the chain is box <-
# layer <- run disk and nothing a boot writes reaches the layer.
ENGINE_QEMU_LAYER_ID=''
engine_qemu_layer_record() { printf '%s/layer\n' "$FLTH_MACHINE_DIR"; }

engine_qemu_find_layer() {
    local pin box version image key layer sum tool="$FLTH_HARNESS/scripts/guest-layer.sh"
    export FLTH_VM_LAYER=''
    ENGINE_QEMU_LAYER_ID=''
    [ -n "${FLTH_LAYER_DIR:-}" ] && [ -n "${FLTH_LAYER_SETUP:-}" ] || return 0
    [ "${FLTH_VM_LAYER_BUILD:-}" != 1 ] && [ -z "${FLTH_PROFILE_ID:-}" ] || return 0
    [ "$(uname -s)" = Linux ] || return 0
    pin="$(bash "$tool" box-pin "$CFG_vm_guest")" || return 0
    box="${pin% *}"
    version="${pin#* }"
    image="$(bash "$tool" box-image "$box" "$version")" || return 0
    key="$(bash "$tool" key "$box" "$version" box "$CFG_vm_disk" "$FLTH_LAYER_SETUP")" || return 0
    layer="$(bash "$tool" use "$FLTH_LAYER_DIR" "$key" "$image")" || return 0
    # `use` has just found the layer to be the sealed one, so the seal's hash is its hash.
    sum="$(awk '{ print $3 }' "${layer%/*}/seal")" || return 0
    FLTH_VM_LAYER="$layer"
    ENGINE_QEMU_LAYER_ID="$key $sum"
}

# A machine is made over one layer for good, so a machine made over another
# layer than the one wanted now (or over none) is destroyed and made again.
engine_qemu_apply_layer() {
    local record had='' state
    record="$(engine_qemu_layer_record)"
    engine_qemu_find_layer
    [ ! -f "$record" ] || had="$(cat "$record")"
    [ -n "$had$ENGINE_QEMU_LAYER_ID" ] || return 0
    state="$(engine_state)" || return
    if [ "$state" != absent ] && [ "$had" != "$ENGINE_QEMU_LAYER_ID" ]; then
        [ "$state" = stopped ] || { echo "vm: the guest layer changed, but the machine is not stopped (state: $state)" >&2; return 1; }
        echo "[vm] the guest layer changed: destroying the machine made over the old one" >&2
        engine_destroy || return
        state=absent
    fi
    [ "$state" = absent ] || return 0
    if [ -n "$ENGINE_QEMU_LAYER_ID" ]; then
        printf '%s\n' "$ENGINE_QEMU_LAYER_ID" > "$record"
        echo "[vm] making the machine over the guest layer ${ENGINE_QEMU_LAYER_ID:0:12}" >&2
    else
        rm -f "$record"
    fi
}

# The public key this engine seeds into a guest, which a layer must not keep.
engine_seed_key() {
    local key="$FLTH_MACHINE_DIR/nocloud-seed/ssh-key.pub"
    [ -f "$key" ] && awk 'NF >= 2 { print $1, $2 }' "$key"
}

# The disk a layer build kept: the kept disk, which a --persist boot writes and
# nothing else does.
engine_layer_disk() {
    local disk
    disk="$(engine_qemu_kept_disk)"
    [ -f "$disk" ] && printf '%s\n' "$disk"
}
engine_qemu_run_vars() { printf '%s/%s-vars.fd\n' "$(engine_overlay_dir)" "$(flth_hash8 "$FLTH_MACHINE_DIR")"; }
engine_qemu_run_disk() { printf '%s/%s-run.qcow2\n' "$(engine_overlay_dir)" "$(flth_hash8 "$FLTH_MACHINE_DIR")"; }
engine_qemu_socket() { printf '%s/qmp/%s.%s\n' "$FLTH_STATE_DIR" "$(flth_hash8 "$FLTH_MACHINE_DIR")" "$1"; }
engine_qemu_up_log() { printf '%s/qemu-up.log\n' "$FLTH_MACHINE_DIR"; }

engine_prepare() {
    export FLTH_VM_QMP
    FLTH_VM_QMP="$(engine_vagrant_qmp_socket)"
    export FLTH_VM_SLOTS="${FLTH_SHARED_SLOTS:-32}"
    export FLTH_VM_MEM_DIR="$FLTH_STATE_DIR/tmp"
    export FLTH_VM_NAME="$FLTH_MACHINE_NAME"
    export FLTH_VM_MEMORY="$CFG_vm_memory"
    export FLTH_VM_CPUS="$CFG_vm_cpus"
    export FLTH_VM_DISK="$CFG_vm_disk"
    export FLTH_VM_SSH_PORT="$CFG_vm_ssh_port"
    export FLTH_VM_DEADLINE_MINUTES="$CFG_vm_deadline_minutes"
    export FLTH_VM_GUEST="$CFG_vm_guest"
    export FLTH_VM_CONSOLE_LOG
    FLTH_VM_CONSOLE_LOG="$(engine_console_log)"
    mkdir -p "$FLTH_MACHINE_DIR" "$FLTH_SHARE_HOST" "$(dirname "$(engine_ssh_control)")" \
        "$(dirname "$FLTH_VM_QMP")" "$FLTH_VM_MEM_DIR" "$(engine_vagrant_attached_dir)"
}

# QEMU of the other engine on this machine. Both engines name the machine
# directory, so a guest one of them booted is never taken by the other for no
# guest at all, and booted beside.
engine_qemu_other_alive() { engine_alive "$FLTH_MACHINE_DIR/vagrant"; }

engine_state() {
    local rc=0 other=0
    engine_alive "$(engine_identity)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo running
        return 0
    fi
    if [ "$rc" -ne 1 ]; then
        echo unknown
        return 0
    fi
    engine_qemu_other_alive || other=$?
    if [ "$other" -ne 1 ]; then
        echo "vm: a guest the Vagrant engine booted is running for this machine; stop it with FLTH_ENGINE=vagrant first." >&2
        echo unknown
        return 0
    fi
    # The record is state and may have been cleared; a kept disk is a machine all the same.
    if [ -f "$(engine_qemu_dir)/created" ] || [ -f "$(engine_qemu_kept_disk)" ]; then
        echo stopped
    else
        echo absent
    fi
}

# No box is fetched here: the published disk was fetched and verified before the
# boot (lib/profile.sh), so a failed boot is never a download that may come back.
engine_box_failure() { return 1; }

# The accelerator's name: FLTH_QEMU_ACCEL (kvm, hvf or tcg) when set, tcg under
# FLTH_ACCELERATOR=tcg, else HVF on macOS, KVM on Linux when /dev/kvm can be
# opened, and TCG when it cannot or the guest is not the host's architecture.
engine_qemu_accel_name() {
    local accel="${FLTH_QEMU_ACCEL:-}" host
    [ -n "$accel" ] || [ "${FLTH_ACCELERATOR:-}" != tcg ] || accel=tcg
    if [ -z "$accel" ]; then
        host="$(uname -m)"
        case "$host" in arm64) host=aarch64 ;; esac
        if [ -n "${FLTH_GUEST_ARCH:-}" ] && [ "$FLTH_GUEST_ARCH" != "$host" ]; then
            accel=tcg
        elif [ "$(uname -s)" = Darwin ]; then
            accel=hvf
        elif [ "$(uname -s)" = Linux ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
            accel=kvm
        else
            accel=tcg
        fi
    fi
    case "$accel" in
        kvm | hvf | tcg) echo "$accel" ;;
        *) echo "vm: FLTH_QEMU_ACCEL must be kvm, hvf or tcg, got '$accel'" >&2; return 1 ;;
    esac
}

# The guest's architecture (flth_guest_arch), which another than the host's needs TCG.
engine_qemu_guest_arch() {
    local accel
    accel="$(engine_qemu_accel_name)" || return 1
    if [ "$accel" = tcg ]; then
        FLTH_ACCELERATOR=tcg flth_guest_arch
    else
        FLTH_ACCELERATOR="" flth_guest_arch
    fi
}

# What -accel is given: the name, or TCG with its translation cache sized.
engine_qemu_accel() {
    local accel
    accel="$(engine_qemu_accel_name)" || return 1
    case "$accel" in
        tcg) "$FLTH_HARNESS/scripts/qemu-tcg-accel.sh" "$CFG_vm_memory" ;;
        *) echo "$accel" ;;
    esac
}

# UEFI firmware for an aarch64 guest: "<code> <vars template>". On Linux the
# distribution's AAVMF (FLTH_FIRMWARE_CODE and FLTH_FIRMWARE_VARS override it);
# on macOS Homebrew's edk2, or FLTH_QEMU_DIR's, under the names it ships.
engine_qemu_firmware() {
    local code vars dir f
    if [ "$(uname -s)" = Darwin ]; then
        dir="${FLTH_QEMU_DIR:-/opt/homebrew/share/qemu}"
        code="${FLTH_FIRMWARE_CODE:-$dir/edk2-aarch64-code.fd}"
        vars="${FLTH_FIRMWARE_VARS:-$dir/edk2-arm-vars.fd}"
    else
        code="${FLTH_FIRMWARE_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}"
        vars="${FLTH_FIRMWARE_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"
    fi
    for f in "$code" "$vars"; do
        if [ ! -r "$f" ]; then
            echo "vm: the aarch64 guest's UEFI firmware $f is not readable (FLTH_FIRMWARE_CODE / FLTH_FIRMWARE_VARS)" >&2
            return 1
        fi
    done
    printf '%s %s\n' "$code" "$vars"
}

# The UEFI variables a boot is given, made before QEMU starts. A --persist boot
# keeps its own beside its disk, copied from the template once; a disposable boot
# gets a copy of those (or of the template) that goes with QEMU like its overlay.
engine_qemu_make_vars() {
    local disposable="$1" template="$2" from
    if [ "$disposable" = 0 ]; then
        [ -f "$(engine_qemu_kept_vars)" ] || cp "$template" "$(engine_qemu_kept_vars)" || return 1
        engine_qemu_kept_vars
        return 0
    fi
    from="$template"
    [ ! -f "$(engine_qemu_kept_vars)" ] || from="$(engine_qemu_kept_vars)"
    cp "$from" "$(engine_qemu_run_vars)" && chmod u+w "$(engine_qemu_run_vars)" || return 1
    engine_qemu_run_vars
}

# Paths QEMU takes inside a comma-separated option must not hold a comma.
engine_qemu_plain_path() {
    case "$1" in
        *,* | '')
            echo "vm: QEMU cannot be given the path '$1' inside an option: it holds a comma." >&2
            return 1
            ;;
    esac
}

# The QEMU command line, one argument a line, for a boot on <disk>.
# The QEMU command line, one argument a line, for a boot on <disk>; <vars> is the
# aarch64 guest's UEFI variables (engine_qemu_make_vars), empty for x86_64.
engine_qemu_args() {
    local disk="$1" disposable="$2" port="$3" vars="${4:-}" arch accel name machine cpu net i addr multifunction
    local seed="$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" kdir drive path code="" darwin=0
    [ "$(uname -s)" != Darwin ] || darwin=1
    name="$(engine_qemu_accel_name)" || return 1
    arch="$(engine_qemu_guest_arch)" || return 1
    accel="$(engine_qemu_accel)" || return 1
    case "$arch" in
        x86_64) machine=q35 net=virtio-net-pci ;;
        aarch64)
            machine=virt,highmem=on net=virtio-net-device
            if [ "$(flth_guest_box)" = rpi ]; then
                # The Pi box has no bootloader: it boots its kernel directly.
                code=""
            else
                code="$(engine_qemu_firmware)" || return 1
                code="${code%% *}"
                [ -n "$vars" ] || { echo "vm: an aarch64 boot needs its UEFI variables" >&2; return 1; }
            fi
            ;;
    esac
    case "$name" in
        kvm | hvf)
            machine="$machine,accel=$name"
            cpu=host
            ;;
        tcg)
            echo "[vm] running the guest in software (TCG), which is slow" >&2
            # Pointer authentication with QEMU's own cheap algorithm, which TCG
            # runs much faster than the architected one (the Vagrantfile's).
            cpu=max
            [ "$arch" != aarch64 ] || cpu=max,pauth-impdef=on
            ;;
    esac
    for path in "$disk" "$seed" "$FLTH_VM_QMP" "$FLTH_VM_CONSOLE_LOG" "$(engine_qemu_socket mon)" "$(engine_qemu_socket ser)" \
        ${code:+"$code"} ${vars:+"$vars"} "$FLTH_VM_MEM_DIR"; do
        engine_qemu_plain_path "$path" || return 1
    done
    printf '%s\n' "qemu-system-$arch" -machine "$machine"
    [ "$name" != tcg ] || printf '%s\n' -accel "$accel"
    printf '%s\n' -cpu "$cpu" \
        -smp "cpus=$CFG_vm_cpus,sockets=1,cores=$CFG_vm_cpus,threads=1" \
        -m "$CFG_vm_memory" \
        -device "$net,netdev=net0" \
        -netdev "user,id=net0,hostfwd=tcp::$port-:22"
    [ -z "$code" ] || printf '%s\n' \
        -drive "if=pflash,format=raw,unit=0,file=$code,readonly=on" \
        -drive "if=pflash,format=raw,unit=1,file=$vars"
    drive="if=virtio,id=disk0,format=qcow2,file=$disk"
    # discard=unmap lets the overlay shrink (#105), and detect-zeroes=unmap has
    # zeroes the guest writes stored as holes. A kept disk is meant to be kept.
    [ "$disposable" = 0 ] || drive="$drive,discard=unmap,detect-zeroes=unmap"
    printf '%s\n' -drive "$drive"
    if [ "$arch" = aarch64 ]; then
        # The virt machine has no IDE bus for a CD-ROM.
        printf '%s\n' -drive "file=$seed,if=none,id=flth-seed,format=raw,readonly=on" \
            -device virtio-blk-pci,drive=flth-seed
    else
        printf '%s\n' -drive "file=$seed,media=cdrom,format=raw,readonly=on"
    fi
    printf '%s\n' -chardev "socket,id=mon0,path=$(engine_qemu_socket mon),server=on,wait=off" \
        -mon chardev=mon0,mode=readline \
        -chardev "socket,id=ser0,path=$(engine_qemu_socket ser),server=on,wait=off,logfile=$FLTH_VM_CONSOLE_LOG,logappend=off" \
        -serial chardev:ser0 \
        -pidfile "$(engine_qemu_dir)/qemu.pid" \
        -daemonize \
        -parallel null -monitor none -display none -vga none
    # A display only the Debian amd64 box needs to leave GRUB (#70).
    [ "$arch" != x86_64 ] || printf '%s\n' -vga std
    # virtiofsd reaches the guest's memory through a shared backend: a memfd on
    # Linux, a file in FLTH_VM_MEM_DIR on macOS, which has no memfd.
    if [ "$darwin" = 1 ]; then
        printf '%s\n' -object "memory-backend-file,id=flth_mem,size=$CFG_vm_memory,mem-path=$FLTH_VM_MEM_DIR,share=on"
    else
        printf '%s\n' -object "memory-backend-memfd,id=flth_mem,size=$CFG_vm_memory,share=on"
    fi
    printf '%s\n' -numa node,memdev=flth_mem
    for i in $(seq 1 "$FLTH_VM_SLOTS"); do
        addr="$(printf '0x%x.%d' $((0x11 + (i - 1) / 8)) $(((i - 1) % 8)))"
        multifunction=""
        [ $(((i - 1) % 8)) -ne 0 ] || multifunction=",multifunction=on"
        printf '%s\n' -device "pcie-root-port,id=flth_rp$i,bus=pcie.0,chassis=$i,slot=$i,io-reserve=0,addr=$addr$multifunction"
    done
    printf '%s\n' -qmp "unix:$FLTH_VM_QMP,server=on,wait=off"
    # Free pages go back to the host while the guest runs; macOS's QEMU cannot
    # punch holes in the shared file, so only Linux hosts.
    [ "$darwin" = 1 ] || printf '%s\n' -device virtio-balloon-pci,free-page-reporting=on
    # A run profile's kernel, only with its command line, as on Linux under Vagrant.
    kdir="$(engine_vagrant_kernel_dir)"
    if [ -s "$kdir/release" ] && [ -s "$kdir/cmdline" ]; then
        printf '%s\n' -kernel "$kdir/vmlinuz" -initrd "$kdir/initrd.img" \
            -append "$(cat "$kdir/cmdline") systemd.mask=tmp.mount"
    fi
    # The Pi box's own published kernel, initrd and root command line.
    if [ "$(flth_guest_box)" = rpi ]; then
        IFS= read -r published < "$FLTH_MACHINE_DIR/published-base" || return 1
        kdir="${published%/disk.qcow2}"
        for path in "$kdir/vmlinuz" "$kdir/initrd.img" "$kdir/cmdline"; do
            if [ ! -s "$path" ]; then
                echo "vm: the Pi's published boot file $path is missing" >&2
                return 1
            fi
            engine_qemu_plain_path "$path" || return 1
        done
        printf '%s\n' -kernel "$kdir/vmlinuz" -initrd "$kdir/initrd.img" \
            -append "$(cat "$kdir/cmdline") systemd.mask=tmp.mount"
    fi
}

# A machine with no run profile boots its guest's base disk: the box's own disk,
# published by .github/workflows/guest-disks.yml and pinned in
# guest-disks/<guest>-<amd64|arm64>.json (#355, stage 2). It is fetched and
# checked by scripts/published-disk.py exactly as a profile's disk is. An
# unpublished pin, or one whose box no longer matches the Vagrantfile's, selects
# nothing. The macOS guest (rpi-arm64) is published too: its box boots its own
# kernel, initrd and root command line, which the publisher puts beside the
# disk, and this engine loads them under HVF.
engine_qemu_guest_base() {
    local arch guest pin disk published="$FLTH_MACHINE_DIR/published-base"
    if [ "$(flth_guest_box)" = rpi ]; then
        guest=rpi
        arch=aarch64
        pin="$FLTH_HARNESS/guest-disks/rpi-arm64.json"
    else
        [ "$(uname -s)" = Linux ] || return 0
        guest="$CFG_vm_guest"
        arch="$(engine_qemu_guest_arch)" || return 1
        case "$arch" in
            x86_64) pin="$FLTH_HARNESS/guest-disks/$CFG_vm_guest-amd64.json" ;;
            aarch64) pin="$FLTH_HARNESS/guest-disks/$CFG_vm_guest-arm64.json" ;;
            *) return 0 ;;
        esac
    fi
    [ -f "$pin" ] || return 0
    disk="$(python3 -I "$FLTH_HARNESS/scripts/published-disk.py" guest "$pin" "$FLTH_CACHE_DIR" \
        "$guest" "$arch" "$CFG_vm_disk")" || return 1
    [ -n "$disk" ] || return 0
    echo "[vm] using the verified published $guest disk (${disk%/disk.qcow2})" >&2
    printf '%s\n' "$disk" > "$published.new" && mv -f "$published.new" "$published" && return
    rm -f "$published.new"
    return 1
}

# A GUEST'S BASE DISK IS THE BOX'S, UNCHANGED (#355): the disk-backed /tmp and
# the masked tmp.mount are this machine's to prepare, once, on the kept disk every
# later disposable boot chains from. As engine_vagrant_prepare_disk_tmp does for the
# box Vagrant boots: boot it --persist, confirm what it did, then request
# power-off, and only a machine that stopped has a base to boot.
engine_qemu_prepare_disk_tmp() {
    local ready="$FLTH_MACHINE_DIR/disk-tmp-ready" started="$FLTH_MACHINE_DIR/disk-tmp-started" state
    state="$(engine_state)" || return 1
    case "$state" in
        absent) rm -f "$ready" "$started" || return 1 ;;
        stopped) [ ! -f "$ready" ] || return 0 ;;
        *) echo "vm: disk scratch preparation requires a stopped guest (state: $state)" >&2; return 1 ;;
    esac
    [ -f "$started" ] || : > "$started" || return 1
    echo "[vm] preparing disk-backed /tmp on the guest base disk" >&2
    engine_up --persist || return 1
    if ! engine_run 'set -e
test "$(systemctl is-enabled tmp.mount 2>/dev/null || true)" = masked
case "$(findmnt -n -o FSTYPE -T /tmp)" in tmpfs|ramfs|"") exit 1 ;; esac
sync
systemd-run --quiet --on-active=1s /usr/bin/systemctl poweroff' >&2; then
        engine_down --force >&2 || true
        echo "vm: disk scratch preparation could not verify /tmp and request power-off" >&2
        return 1
    fi
    engine_down "" >&2 || return 1
    state="$(engine_state)" || return 1
    if [ "$state" != stopped ]; then
        echo "vm: disk scratch preparation could not confirm shutdown (state: $state)" >&2
        return 1
    fi
    mv -f "$started" "$ready"
}

# shellcheck disable=SC2120
engine_up() {
    local disposable=1 base backing disk port state arch firmware vars="" rc=0
    local -a args=()
    [ "${1:-}" = --persist ] && disposable=0
    rm -f "$(engine_qemu_up_log)"
    # A LAYER IS THE BASE WHEN ONE IS THERE: its chain is box <- layer <- run
    # disk, and the layer is read-only, so a boot cannot change it.
    engine_qemu_apply_layer || return 1
    if [ -n "${FLTH_VM_LAYER:-}" ]; then
        base="$FLTH_VM_LAYER"
    else
        # A MACHINE WITH NO PROFILE, AND A PROFILE PREPARED IN THE GUEST, start
        # from the guest's pinned base disk: that preparation boot runs the
        # guest's own setup (lib/profile.sh's profile_prepare), and its kept disk
        # is the profile.
        if [ ! -s "$FLTH_MACHINE_DIR/published-base" ] &&
            { [ -z "${FLTH_PROFILE_ID:-}" ] || [ "${1:-}" = --persist ]; }; then
            engine_qemu_guest_base || return 1
        fi
        if [ ! -s "$FLTH_MACHINE_DIR/published-base" ]; then
            echo "vm: the qemu engine boots only a published disk (#355), and this machine has none; use FLTH_ENGINE=vagrant." >&2
            return 1
        fi
        IFS= read -r base < "$FLTH_MACHINE_DIR/published-base" || return 1
    fi
    [ -f "$base" ] || { echo "vm: the published disk $base is missing" >&2; return 1; }
    state="$(engine_state)"
    case "$state" in
        running) return 0 ;;
        stopped | absent) ;;
        *) echo "vm: not booting: the VM's state could not be read ($state)." >&2; return 1 ;;
    esac
    # THE BASE IS THE BOX'S, UNCHANGED: the disk scratch and the masked
    # tmp.mount are prepared here once, on the kept disk this boot chains from.
    if [ -z "${FLTH_PROFILE_ID:-}" ] && [ -z "${FLTH_VM_LAYER:-}" ] && [ "${1:-}" != --persist ]; then
        engine_qemu_prepare_disk_tmp || return 1
    fi
    engine_qemu_forget_run_disk
    arch="$(engine_qemu_guest_arch)" || return 1
    if [ "$arch" = aarch64 ] && [ "$(flth_guest_box)" != rpi ]; then
        firmware="$(engine_qemu_firmware)" || return 1
    fi
    mkdir -p "$(engine_qemu_dir)" "$(engine_qemu_kept_dir)" "$(engine_overlay_dir)" "$(dirname "$(engine_qemu_socket mon)")" || return 1
    port="$(engine_vagrant_ssh_port "$CFG_vm_ssh_port")" || {
        echo "vm: no free host port for the SSH forward" >&2
        return 1
    }
    [ "$port" = "$CFG_vm_ssh_port" ] ||
        echo "[vm] SSH port $CFG_vm_ssh_port is held by another socket: forwarding $port" >&2
    export FLTH_VM_SSH_PORT="$port"
    engine_ssh_close
    rm -f "$FLTH_MACHINE_DIR/ssh-config"
    engine_vagrant_seed || return 1
    engine_vagrant_forget_attached
    rm -f "$(engine_console_log)"

    # The base is never written: every boot is on an overlay of it.
    backing="$base"
    [ ! -f "$(engine_qemu_kept_disk)" ] || backing="$(engine_qemu_kept_disk)"
    if [ "$disposable" = 1 ]; then
        disk="$(engine_qemu_run_disk)"
        rm -f "$disk"
    else
        disk="$(engine_qemu_kept_disk)"
        backing="$base"
    fi
    if [ ! -f "$disk" ]; then
        qemu-img create -q -f qcow2 -F qcow2 -b "$backing" "$disk" "$CFG_vm_disk" >&2 || {
            echo "vm: could not create the overlay $disk" >&2
            rm -f "$disk"
            return 1
        }
    fi
    if [ "$arch" = aarch64 ] && [ "$(flth_guest_box)" != rpi ]; then
        vars="$(engine_qemu_make_vars "$disposable" "${firmware#* }")" || {
            echo "vm: could not make the guest's UEFI variables from ${firmware#* }" >&2
            [ "$disposable" = 0 ] || rm -f "$disk"
            return 1
        }
    fi
    while IFS= read -r arg; do args+=("$arg"); done < <(engine_qemu_args "$disk" "$disposable" "$port" "$vars")
    if [ "${#args[@]}" -eq 0 ]; then
        [ "$disposable" = 0 ] || rm -f "$disk" "$(engine_qemu_run_vars)"
        return 1
    fi
    printf '%s\n' "$port" > "$(engine_qemu_dir)/ssh-port"
    : > "$(engine_qemu_dir)/created"
    rm -f "$(engine_qemu_dir)/qemu.pid"
    # QEMU daemonizes once its devices are open. TMPDIR is the harness's, never a
    # RAM-backed /tmp. It is handed nothing of the caller's: no stdin, and no
    # descriptor a lock or a caller's pipe is on.
    TMPDIR="$(engine_overlay_dir)" "${args[@]}" </dev/null >"$(engine_qemu_up_log)" 2>&1 \
        3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- || rc=$?
    if [ "$disposable" = 1 ]; then
        # Open in QEMU, or never opened: either way nothing may keep it.
        rm -f "$disk" "$(engine_qemu_run_vars)"
    fi
    if [ "$rc" -ne 0 ]; then
        sed 's/^/[qemu] /' "$(engine_qemu_up_log)" >&2
        echo "vm: QEMU did not start (exit $rc)" >&2
        return 1
    fi
    engine_ssh_config >/dev/null || return 1
    engine_qemu_provision "$disposable"
}

# Until the guest answers SSH, or QEMU has gone, or the boot timeout.
engine_qemu_wait_ssh() {
    local cfg deadline="$1"
    cfg="$(engine_ssh_config)" || return 1
    echo "[vm] waiting for the guest to answer SSH on port $FLTH_VM_SSH_PORT" >&2
    until perl -e 'alarm shift; exec @ARGV or exit 127' 20 \
        ssh -F "$cfg" -o ControlPath=none -o ConnectTimeout=10 -o BatchMode=yes \
        -T default true </dev/null >/dev/null 2>&1; do
        if ! engine_alive "$(engine_identity)"; then
            echo "vm: QEMU exited before the guest answered SSH" >&2
            return 1
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "vm: the guest did not answer SSH in ${ENGINE_QEMU_BOOT_TIMEOUT}s" >&2
            return 1
        fi
        sleep 2
    done
}

# Cloud-init may restart sshd just after the readiness probe succeeds (#426).
# Its status check is safe to repeat. Keep the original SSH readiness deadline
# and leave the commands that change the guest outside this loop.
engine_qemu_wait_cloud_init() {
    local deadline=$((SECONDS + ENGINE_QEMU_BOOT_TIMEOUT)) rc
    while engine_qemu_wait_ssh "$deadline"; do
        rc=0
        engine_qemu_guest_script cloud-init 'cloud-init status --wait >/dev/null || test "$?" = 2' || rc=$?
        [ "$rc" -ne 0 ] || return 0
        [ "$rc" -eq 255 ] && [ "$SECONDS" -lt "$deadline" ] || return 1
        engine_ssh_close
        echo "[vm] SSH disconnected during cloud-init; waiting to check its status again" >&2
        sleep 2 || return 1
        [ "$SECONDS" -lt "$deadline" ] || return 1
    done
    return 1
}

# What the Vagrantfile's provisioners ran on every boot, in their order, as root.
engine_qemu_provision() {
    local disposable="$1" guest="$FLTH_HARNESS/vagrant/guest" mode=verify deadline
    [ "$disposable" = 1 ] || mode=prepare
    # The Pi box has no cloud-init. Its own Vagrantfile provisioned it without
    # one, so wait only for SSH there.
    if [ "$(flth_guest_box)" = rpi ]; then
        deadline=$((SECONDS + ENGINE_QEMU_BOOT_TIMEOUT))
        engine_qemu_wait_ssh "$deadline" || return 1
    else
        engine_qemu_wait_cloud_init || return 1
    fi
    engine_qemu_guest_script disk-tmp "$(cat "$guest/disk-tmp.sh")" "$mode" || return 1
    engine_qemu_guest_script apt-ready "$(cat "$guest/apt-ready.sh")" || return 1
    if [ "$disposable" = 1 ]; then
        engine_qemu_guest_script online-discard "$(cat "$guest/online-discard.sh")" || return 1
        engine_qemu_guest_script late-writeback "$(cat "$guest/late-writeback.sh")" || return 1
    fi
    engine_qemu_guest_script deadline "$(cat "$guest/deadline.sh")" "$CFG_vm_deadline_minutes"
}

engine_qemu_guest_script() {
    local name="$1" body="$2" rc=0
    shift 2
    echo "[vm] provisioning: $name" >&2
    # No `printf ' %q'` with no arguments: it prints '' once, an empty $1.
    engine_run "$(printf 'set --'; [ "$#" -eq 0 ] || printf ' %q' "$@"; printf '\n%s\n' "$body")" >&2 || rc=$?
    [ "$rc" -eq 0 ] || echo "vm: provisioning step $name failed (exit $rc)" >&2
    return "$rc"
}

# The key the Pi box trusts: Vagrant's published insecure key, the only one its
# authorized_keys carries. The Debian cloud boxes get a fresh seed key through
# cloud-init; the Pi box has none, so it keeps the key Vagrant left there and
# the host's copy is used.
engine_qemu_rpi_key() {
    local dir="${VAGRANT_HOME:-$HOME/.vagrant.d}" key
    for key in "$dir/insecure_private_keys/vagrant.key.rsa" "$dir/insecure_private_key"; do
        if [ -f "$key" ]; then
            printf '%s\n' "$key"
            return 0
        fi
    done
    echo "vm: the Pi box trusts only Vagrant's insecure key, and $dir/insecure_private_key is missing" >&2
    return 1
}

# The SSH settings, written from this engine's own record of the forwarded port.
engine_ssh_config() {
    local cache="$FLTH_MACHINE_DIR/ssh-config" port user=flth identity="$FLTH_MACHINE_DIR/nocloud-seed/ssh-key"
    if [ ! -s "$cache" ] || [ "${1:-}" = "--refresh" ]; then
        port="$(cat "$(engine_qemu_dir)/ssh-port" 2>/dev/null)" || return 1
        case "$port" in '' | *[!0-9]*) return 1 ;; esac
        if [ "$(flth_guest_box)" = rpi ]; then
            user=vagrant
            identity="$(engine_qemu_rpi_key)" || return 1
        fi
        cat > "$cache" <<EOF || return 1
Host default
  HostName 127.0.0.1
  User $user
  Port $port
  UserKnownHostsFile /dev/null
  StrictHostKeyChecking no
  PasswordAuthentication no
  IdentityFile $identity
  IdentitiesOnly yes
  LogLevel FATAL
EOF
    fi
    printf '%s\n' "$cache"
}

# A disposable overlay QEMU never opened, or one left by a QEMU that died before
# it was unlinked. Only when no QEMU of this machine runs.
engine_qemu_forget_run_disk() {
    local rc=0
    engine_alive "$(engine_identity)" || rc=$?
    [ "$rc" -eq 1 ] || return 0
    rm -f "$(engine_qemu_run_disk)" "$(engine_qemu_run_vars)" "$(engine_qemu_dir)/qemu.pid" \
        "$(engine_qemu_socket mon)" "$(engine_qemu_socket ser)"
}

engine_stop_host_daemons() {
    engine_alive "$(engine_identity)" || {
        engine_vagrant_forget_attached
        engine_qemu_forget_run_disk
    }
}

# Ask the guest to power off through QMP, give it ENGINE_QEMU_HALT_WAIT seconds,
# then kill QEMU. --force kills at once. The status is not trusted: callers read
# engine_state.
engine_down() {
    local waited=0 rc=0
    if [ "${1:-}" != --force ] && engine_alive "$(engine_identity)"; then
        engine_vagrant_qmp '{"execute":"system_powerdown"}' >/dev/null 2>&1 || rc=1
        while [ "$rc" -eq 0 ] && engine_alive "$(engine_identity)" && [ "$waited" -lt "$ENGINE_QEMU_HALT_WAIT" ]; do
            sleep 1
            waited=$((waited + 1))
        done
    fi
    engine_alive "$(engine_identity)" && engine_vagrant_kill_qemu
    engine_ssh_close
    # Only once QEMU has gone: a virtiofsd must outlive every guest that can use it.
    engine_stop_host_daemons
    engine_alive "$(engine_identity)" && return 1
    return 0
}

engine_destroy() {
    engine_down --force >&2 || true
    if engine_alive "$(engine_identity)"; then
        echo "vm: QEMU would not stop, so the machine is not deleted" >&2
        return 1
    fi
    rm -f "$FLTH_MACHINE_DIR/ssh-config" "$(engine_qemu_up_log)"
    rm -rf "$(engine_qemu_dir)" "$(engine_qemu_kept_dir)" || return 1
    rm -f "$FLTH_MACHINE_DIR/published-base" "$FLTH_MACHINE_DIR/published-base.new" \
        "$(engine_qemu_layer_record)" &&
        rm -rf "$FLTH_MACHINE_DIR/nocloud-seed" "$FLTH_MACHINE_DIR/nocloud-seed.new" || return 1
    rm -f "$FLTH_MACHINE_DIR/disk-tmp-ready" "$FLTH_MACHINE_DIR/disk-tmp-started" || return 1
    engine_vagrant_forget_attached
    engine_forget_kernel
}
