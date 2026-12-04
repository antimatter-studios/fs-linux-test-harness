# shellcheck shell=bash
#
# lib/engine-qemu.sh — the engine interface (lib/engine.sh) on QEMU itself, with
# no Vagrant (#355, stage 1). Chosen with FLTH_ENGINE=qemu; Vagrant stays the
# default until both have run side by side for a release.
#
# WHAT IT BOOTS. Only a run profile's published disk (scripts/published-disk.py,
# which lib/profile.sh records in the machine directory as `published-base`). That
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
# NO ARCHITECTURE IS WRITTEN IN. The binary is qemu-system-$(uname -m), and the
# accelerator is KVM when /dev/kvm can be opened, TCG otherwise
# (scripts/qemu-tcg-accel.sh sizes its translation cache). Stage 1 knows the
# machine for an x86_64 host only; any other host is refused, naming that.

# shellcheck source=scripts/lib/engine-vagrant.sh
. "$FLTH_HARNESS/scripts/lib/engine-vagrant.sh"

# A cold boot takes time; the Vagrantfile's boot_timeout. Then a graceful halt is
# given this long before QEMU is killed.
ENGINE_QEMU_BOOT_TIMEOUT="${FLTH_QEMU_BOOT_TIMEOUT:-600}"
ENGINE_QEMU_HALT_WAIT="${FLTH_QEMU_HALT_WAIT:-60}"

# The directory whose path names a running QEMU on its command line (its pidfile
# is in it), and which holds this engine's record of the machine.
engine_identity() { printf '%s/qemu\n' "$FLTH_MACHINE_DIR"; }

engine_qemu_dir() { engine_identity; }
engine_qemu_kept_disk() { printf '%s/disk.qcow2\n' "$(engine_qemu_dir)"; }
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
    if [ -f "$(engine_qemu_dir)/created" ]; then
        echo stopped
    else
        echo absent
    fi
}

# No box is fetched here: the published disk was fetched and verified before the
# boot (lib/profile.sh), so a failed boot is never a download that may come back.
engine_box_failure() { return 1; }

# The accelerator: KVM, or TCG when /dev/kvm cannot be opened. FLTH_QEMU_ACCEL
# (kvm or tcg) chooses for a host where the probe is wrong.
engine_qemu_accel() {
    local accel="${FLTH_QEMU_ACCEL:-}"
    if [ -z "$accel" ]; then
        if [ "$(uname -s)" = Linux ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
            accel=kvm
        else
            accel=tcg
        fi
    fi
    case "$accel" in
        kvm) echo kvm ;;
        tcg) "$FLTH_HARNESS/scripts/qemu-tcg-accel.sh" "$CFG_vm_memory" ;;
        *) echo "vm: FLTH_QEMU_ACCEL must be kvm or tcg, got '$accel'" >&2; return 1 ;;
    esac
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
engine_qemu_args() {
    local disk="$1" disposable="$2" port="$3" arch accel machine cpu i addr multifunction
    local seed="$FLTH_MACHINE_DIR/nocloud-seed/seed.iso" kdir drive path
    arch="$(uname -m)"
    case "$arch" in
        x86_64) machine=q35 ;;
        *)
            echo "vm: the qemu engine does not boot a $arch host yet (#355, stage 2); use FLTH_ENGINE=vagrant." >&2
            return 1
            ;;
    esac
    accel="$(engine_qemu_accel)" || return 1
    if [ "$accel" = kvm ]; then
        machine="$machine,accel=kvm"
        cpu=host
    else
        echo "[vm] /dev/kvm cannot be opened: running the guest in software (TCG), which is slow" >&2
        cpu=max
    fi
    for path in "$disk" "$seed" "$FLTH_VM_QMP" "$FLTH_VM_CONSOLE_LOG" "$(engine_qemu_socket mon)" "$(engine_qemu_socket ser)"; do
        engine_qemu_plain_path "$path" || return 1
    done
    printf '%s\n' "qemu-system-$arch" -machine "$machine"
    [ "$accel" = kvm ] || printf '%s\n' -accel "$accel"
    printf '%s\n' -cpu "$cpu" \
        -smp "cpus=$CFG_vm_cpus,sockets=1,cores=$CFG_vm_cpus,threads=1" \
        -m "$CFG_vm_memory" \
        -device virtio-net-pci,netdev=net0 \
        -netdev "user,id=net0,hostfwd=tcp::$port-:22"
    drive="if=virtio,id=disk0,format=qcow2,file=$disk"
    # discard=unmap lets the overlay shrink (#105), and detect-zeroes=unmap has
    # zeroes the guest writes stored as holes. A kept disk is meant to be kept.
    [ "$disposable" = 0 ] || drive="$drive,discard=unmap,detect-zeroes=unmap"
    printf '%s\n' -drive "$drive" \
        -drive "file=$seed,media=cdrom,format=raw,readonly=on" \
        -chardev "socket,id=mon0,path=$(engine_qemu_socket mon),server=on,wait=off" \
        -mon chardev=mon0,mode=readline \
        -chardev "socket,id=ser0,path=$(engine_qemu_socket ser),server=on,wait=off,logfile=$FLTH_VM_CONSOLE_LOG,logappend=off" \
        -serial chardev:ser0 \
        -pidfile "$(engine_qemu_dir)/qemu.pid" \
        -daemonize \
        -parallel null -monitor none -display none -vga none \
        -vga std \
        -object "memory-backend-memfd,id=flth_mem,size=$CFG_vm_memory,share=on" \
        -numa node,memdev=flth_mem
    for i in $(seq 1 "$FLTH_VM_SLOTS"); do
        addr="$(printf '0x%x.%d' $((0x11 + (i - 1) / 8)) $(((i - 1) % 8)))"
        multifunction=""
        [ $(((i - 1) % 8)) -ne 0 ] || multifunction=",multifunction=on"
        printf '%s\n' -device "pcie-root-port,id=flth_rp$i,bus=pcie.0,chassis=$i,slot=$i,io-reserve=0,addr=$addr$multifunction"
    done
    printf '%s\n' -qmp "unix:$FLTH_VM_QMP,server=on,wait=off"
    # A run profile's kernel, only with its command line, as on Linux under Vagrant.
    kdir="$(engine_vagrant_kernel_dir)"
    if [ -s "$kdir/release" ] && [ -s "$kdir/cmdline" ]; then
        printf '%s\n' -kernel "$kdir/vmlinuz" -initrd "$kdir/initrd.img" \
            -append "$(cat "$kdir/cmdline") systemd.mask=tmp.mount"
    fi
}

# shellcheck disable=SC2120
engine_up() {
    local disposable=1 base backing disk port state rc=0
    local -a args=()
    [ "${1:-}" = --persist ] && disposable=0
    rm -f "$(engine_qemu_up_log)"
    if [ ! -s "$FLTH_MACHINE_DIR/published-base" ]; then
        echo "vm: the qemu engine boots only a run profile's published disk (#355, stage 1), and this machine has none; use FLTH_ENGINE=vagrant." >&2
        return 1
    fi
    IFS= read -r base < "$FLTH_MACHINE_DIR/published-base" || return 1
    [ -f "$base" ] || { echo "vm: the published disk $base is missing" >&2; return 1; }
    state="$(engine_state)"
    case "$state" in
        running) return 0 ;;
        stopped | absent) ;;
        *) echo "vm: not booting: the VM's state could not be read ($state)." >&2; return 1 ;;
    esac
    engine_qemu_forget_run_disk
    mkdir -p "$(engine_qemu_dir)" "$(engine_overlay_dir)" "$(dirname "$(engine_qemu_socket mon)")" || return 1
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
    while IFS= read -r arg; do args+=("$arg"); done < <(engine_qemu_args "$disk" "$disposable" "$port")
    if [ "${#args[@]}" -eq 0 ]; then
        [ "$disposable" = 0 ] || rm -f "$disk"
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
        rm -f "$disk"
    fi
    if [ "$rc" -ne 0 ]; then
        sed 's/^/[qemu] /' "$(engine_qemu_up_log)" >&2
        echo "vm: QEMU did not start (exit $rc)" >&2
        return 1
    fi
    engine_ssh_config >/dev/null || return 1
    engine_qemu_wait_ssh || return 1
    engine_qemu_provision "$disposable"
}

# Until the guest answers SSH, or QEMU has gone, or the boot timeout.
engine_qemu_wait_ssh() {
    local cfg deadline=$((SECONDS + ENGINE_QEMU_BOOT_TIMEOUT))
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

# What the Vagrantfile's provisioners ran on every boot, in their order, as root.
engine_qemu_provision() {
    local disposable="$1" guest="$FLTH_HARNESS/vagrant/guest" mode=verify
    [ "$disposable" = 1 ] || mode=prepare
    engine_qemu_guest_script "cloud-init" 'cloud-init status --wait >/dev/null || test "$?" = 2' || return 1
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

# The SSH settings, written from this engine's own record of the forwarded port.
engine_ssh_config() {
    local cache="$FLTH_MACHINE_DIR/ssh-config" port
    if [ ! -s "$cache" ] || [ "${1:-}" = "--refresh" ]; then
        port="$(cat "$(engine_qemu_dir)/ssh-port" 2>/dev/null)" || return 1
        case "$port" in '' | *[!0-9]*) return 1 ;; esac
        cat > "$cache" <<EOF || return 1
Host default
  HostName 127.0.0.1
  User flth
  Port $port
  UserKnownHostsFile /dev/null
  StrictHostKeyChecking no
  PasswordAuthentication no
  IdentityFile $FLTH_MACHINE_DIR/nocloud-seed/ssh-key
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
    rm -f "$(engine_qemu_run_disk)" "$(engine_qemu_dir)/qemu.pid" \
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
    rm -rf "$(engine_qemu_dir)" || return 1
    rm -f "$FLTH_MACHINE_DIR/published-base" "$FLTH_MACHINE_DIR/published-base.new" &&
        rm -rf "$FLTH_MACHINE_DIR/nocloud-seed" "$FLTH_MACHINE_DIR/nocloud-seed.new" || return 1
    rm -f "$FLTH_MACHINE_DIR/disk-tmp-ready" "$FLTH_MACHINE_DIR/disk-tmp-started" || return 1
    engine_vagrant_forget_attached
    engine_forget_kernel
}
