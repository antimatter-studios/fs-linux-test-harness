# shellcheck shell=bash
#
# lib/engine-vagrant.sh — the engine interface (lib/engine.sh) on Vagrant
# and its QEMU provider.
#
# The Vagrantfile is the harness's own (vagrant/Vagrantfile) and reads
# only FLTH_* variables, which engine_prepare exports. Machine state goes
# to VAGRANT_DOTFILE_PATH under the consumer's machine directory, so the
# harness checkout is never written to and each consumer has its own
# disk. A boot writes that disk only when engine_up is given --persist;
# every other boot runs on a throwaway overlay (vagrant/Vagrantfile).

# shellcheck source=scripts/lib/engine-common.sh
. "$FLTH_HARNESS/scripts/lib/engine-common.sh"

engine_prepare() {
    export VAGRANT_CWD="$ENGINE_VAGRANT_DIR"
    # Nothing is shared at boot (#222): each run's tree is attached while the guest
    # runs, through QMP, to one of FLTH_VM_SLOTS free root ports (engine_attach_tree).
    export FLTH_VM_QMP
    FLTH_VM_QMP="$(engine_vagrant_qmp_socket)"
    export FLTH_VM_SLOTS="${FLTH_SHARED_SLOTS:-32}"
    export FLTH_VM_MEM_DIR="$FLTH_STATE_DIR/tmp"
    export VAGRANT_DOTFILE_PATH="$FLTH_MACHINE_DIR/vagrant"
    export FLTH_VM_NAME="$FLTH_MACHINE_NAME"
    export FLTH_VM_MEMORY="$CFG_vm_memory"
    export FLTH_VM_TB_MIB="${FLTH_QEMU_TB_LIMIT_MIB:-0}"
    export FLTH_VM_CPUS="$CFG_vm_cpus"
    export FLTH_VM_DISK="$CFG_vm_disk"
    export FLTH_VM_SSH_PORT="$CFG_vm_ssh_port"
    export FLTH_VM_DEADLINE_MINUTES="$CFG_vm_deadline_minutes"
    export FLTH_VM_GUEST="$CFG_vm_guest"
    # Every Vagrant command evaluates the Vagrantfile, which requires it;
    # only `up` acts on it, and engine_up --persist overrides it there.
    export FLTH_VM_DISPOSABLE=1
    export FLTH_VM_CONSOLE_LOG
    FLTH_VM_CONSOLE_LOG="$(engine_console_log)"
    mkdir -p "$FLTH_MACHINE_DIR" "$FLTH_SHARE_HOST" "$(dirname "$(engine_ssh_control)")" \
        "$(dirname "$FLTH_VM_QMP")" "$FLTH_VM_MEM_DIR" "$(engine_vagrant_attached_dir)"

    # UEFI firmware for an arm64 guest on a Linux host. The QEMU provider
    # copies `edk2-aarch64-code.fd` and `edk2-arm-vars.fd` out of its
    # qemu_dir; Homebrew's QEMU ships those names, Linux distributions
    # do not (Debian: /usr/share/AAVMF/AAVMF_{CODE,VARS}.fd). So the
    # names are provided as links, and where they point is host
    # configuration. An x86_64 guest boots SeaBIOS and needs none.
    if [ "$(uname -s)" = Linux ] && [ "$(flth_guest_arch)" = aarch64 ]; then
        local code="${FLTH_FIRMWARE_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}"
        local vars="${FLTH_FIRMWARE_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"
        local dir="$FLTH_CACHE_DIR/firmware"
        mkdir -p "$dir"
        ln -sfn "$code" "$dir/edk2-aarch64-code.fd"
        ln -sfn "$vars" "$dir/edk2-arm-vars.fd"
        export FLTH_QEMU_DIR="$dir"
    fi
}

engine_identity() {
    printf '%s\n' "$FLTH_MACHINE_DIR/vagrant"
}

engine_state() {
    local out state rc=0
    engine_alive "$(engine_identity)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo running
        return 0
    fi
    # A guest the qemu engine booted for this machine (lib/engine-qemu.sh) is
    # not one Vagrant knows of, and must not be booted beside.
    if engine_alive "$(engine_qemu_state_dir)"; then
        echo "vm: a guest the qemu engine booted is running for this machine; stop it with FLTH_ENGINE=qemu first." >&2
        echo unknown
        return 0
    fi
    out="$(engine_vagrant_retrying status --machine-readable || true)"
    state="$(printf '%s\n' "$out" | sed -n 's/^[^,]*,[^,]*,state,//p' | head -1)"
    case "$state" in
        # Vagrant saying `running` while the process table, read
        # successfully, shows no such process is a disagreement, not an
        # answer.
        # A zombie is the one exception: see engine_vagrant_clear_zombie.
        running)
            if [ "$rc" -ne 1 ]; then
                echo running
            elif engine_vagrant_clear_zombie; then
                echo stopped
            else
                echo unknown
            fi
            ;;
        not_created) echo absent ;;
        # Both providers say `stopped`: the macOS fork's driver, in every
        # published version (0.5.0 to 0.6.0), has only running, stopped
        # and not_created, the stock provider's states. `poweroff` was
        # carried over from older copies of this code and never observed;
        # it stays mapped because the cost of dropping it, if some build
        # does say it, is a halted VM read as `unknown`, which nothing stops.
        stopped | poweroff | shutoff) echo stopped ;;
        *) echo unknown ;;
    esac
}

# WHAT VAGRANT SAID WHEN IT COULD NOT FETCH THE BOX (#145). Vagrant's up ends with
# exit status 1, the same as any other failure, so read Vagrant 2.4.9's messages
# from its locale file. A checksum mismatch is terminal and its expected and
# received hashes have already been shown by the log follower. For downloads:
# box_add_short_not_found, for the catalog, and downloader_error and
# box_metadata_download_error, for the box's own URL. Its downloader passes on
# curl's message, which holds the HTTP status when there was one.
#
# A 4xx is an answer, not an outage, and nothing comes of waiting for it, except
# 408, 425 and 429, which ask for a later try. Anything else is an outage: a 5xx, or
# no answer at all from a host that cannot be reached. A wrong guess here costs
# minutes, within the bound boot_engine holds it to.
engine_box_failure() {
    local log what error status
    log="$(engine_vagrant_up_log)"
    [ -f "$log" ] || return 1
    if grep -Fq 'The checksum of the downloaded box did not match the expected' "$log"; then
        return 2
    fi
    if grep -q 'could not be accessed in the remote catalog' "$log"; then
        what="the box catalog $(sed -n 's/^URL: //p' "$log" | head -n 1 | tr -d '[]"')"
        error="$(sed -n 's/^Error: //p' "$log" | head -n 1)"
    elif grep -q -e 'An error occurred while downloading the remote file' \
        -e 'error while downloading the metadata for this box' "$log"; then
        what='the box download'
        # Its message, if any, is what follows the blank line.
        error="$(awk '
            /An error occurred while downloading|error while downloading the metadata/ { found = 1 }
            found && !NF { message = 1; next }
            message && NF { last = $0 }
            END { print last }' "$log")"
    else
        return 1
    fi
    status="$(printf '%s\n' "$error" | sed -n 's/.*returned error: \([0-9][0-9][0-9]\).*/\1/p')"
    case "$status" in
        408 | 425 | 429) ;;
        4??) return 1 ;;
    esac
    if [ -n "$status" ]; then
        echo "$what answered HTTP $status"
    else
        echo "$what failed: ${error:-Vagrant gave no reason}"
    fi
}

# Vagrant seeds the box's own key, which a layer may keep: nothing to take out.
engine_seed_key() { return 1; }

# The disk a layer build kept: the machine's own qcow2 over the box, which the
# provider links beside the machine.
engine_layer_disk() {
    local disk
    for disk in "$VAGRANT_DOTFILE_PATH"/machines/default/qemu/*/linked-box.img; do
        [ -f "$disk" ] && { printf '%s\n' "$disk"; return 0; }
    done
    return 1
}

# shellcheck disable=SC2120
engine_up() {
    if [ -s "$FLTH_MACHINE_DIR/published-base" ]; then
        [ "${1:-}" != --persist ] || return 1
        engine_vagrant_boot
        return
    fi
    engine_vagrant_apply_layer || return
    engine_vagrant_prepare_disk_tmp || return
    engine_vagrant_boot "${1:-}"
}

engine_stop_host_daemons() {
    engine_vagrant_stop_forwarders
    engine_alive "$(engine_identity)" || engine_vagrant_forget_attached
}

engine_down() {
    local halt_rc=0
    if [ "${1:-}" = "--force" ]; then
        # A forced down is for a guest already given up on, and QEMU itself may
        # not quit: one whose run's virtiofsd has stopped answering waits on that
        # daemon as it stops the device, and the Linux provider's halt -f then
        # sits out its own five-minute wait before killing it (#289). So QEMU is
        # killed first; the halt that follows only tidies the provider's state.
        engine_vagrant_kill_qemu
        engine_vagrant halt -f >&2 || halt_rc=$?
    else
        engine_vagrant halt >&2 || halt_rc=$?
    fi
    engine_vagrant_stop_forwarders
    engine_ssh_close
    # Only once QEMU has gone: a virtiofsd must outlive every guest that can use it.
    engine_alive "$(engine_identity)" || engine_vagrant_forget_attached
    return "$halt_rc"
}

engine_destroy() {
    engine_vagrant_stop_forwarders
    engine_ssh_close
    rm -f "$FLTH_MACHINE_DIR/ssh-config"
    engine_vagrant_retrying destroy -f >&2 || return
    rm -f "$FLTH_MACHINE_DIR/published-base" "$FLTH_MACHINE_DIR/published-base.new" &&
        rm -rf "$FLTH_MACHINE_DIR/nocloud-seed" "$FLTH_MACHINE_DIR/nocloud-seed.new" || return 1
    rm -f "$FLTH_MACHINE_DIR/disk-tmp-ready" "$FLTH_MACHINE_DIR/disk-tmp-started" || return
    # The disk that authorized this key has gone; a fresh box starts with its own.
    rm -f "$VAGRANT_DOTFILE_PATH"/machines/*/*/private_key
    engine_vagrant_forget_attached
    rm -f "$(engine_vagrant_layer_record)"
    engine_forget_kernel
}

# Vagrant's ssh settings for the machine, cached beside it. Written after
# every boot (the forwarded port can be auto-corrected) and regenerated
# on demand.
engine_ssh_config() {
    local cache="$FLTH_MACHINE_DIR/ssh-config" out
    if [ ! -s "$cache" ] || [ "${1:-}" = "--refresh" ]; then
        out="$(engine_vagrant_retrying ssh-config)" || return 1
        printf '%s\n' "$out" > "$cache"
    fi
    printf '%s\n' "$cache"
}
