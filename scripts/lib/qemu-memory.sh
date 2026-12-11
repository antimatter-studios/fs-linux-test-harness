# shellcheck shell=bash

# The owner's ceiling for a CI job, guest memfd, QEMU and host processes together.
FLTH_JOB_MEMORY_MIB=4096
FLTH_JOB_HOST_RESERVE_MIB=1024

flth_qemu_ram_mib() {
    local ram="$1" scale=1

    case "$ram" in
        *G) ram="${ram%G}"; scale=1024 ;;
        *M) ram="${ram%M}" ;;
    esac
    if ! [[ "$ram" =~ ^[1-9][0-9]{0,5}$ ]]; then
        printf 'vm: guest RAM must be a size like 2048, 2048M or 2G (at most six digits), got %s\n' "$1" >&2
        return 1
    fi
    printf '%s\n' "$((ram * scale))"
}

flth_tcg_cache_mib() {
    local cache="${FLTH_TCG_TB_SIZE_MIB-128}"
    if ! [[ "$cache" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$cache" -gt 1024 ]; then
        printf 'vm: FLTH_TCG_TB_SIZE_MIB must be an integer from 1 to 1024, got %s\n' "$cache" >&2
        return 1
    fi
    printf '%s\n' "$cache"
}

flth_resolve_vm_memory() {
    local guest_mib ceiling
    FLTH_QEMU_TB_LIMIT_MIB="${FLTH_VM_MEM:-0}"
    if [ "$FLTH_QEMU_TB_LIMIT_MIB" != 0 ] &&
        ! { [[ "$FLTH_QEMU_TB_LIMIT_MIB" =~ ^[1-9][0-9]{0,9}$ ]] &&
            [ "$FLTH_QEMU_TB_LIMIT_MIB" -ge 128 ] && [ "$FLTH_QEMU_TB_LIMIT_MIB" -le 4294967295 ]; }; then
        printf 'vm: FLTH_VM_MEM must be empty, 0, or an integer from 128 to 4294967295 MiB, got %s\n' "$FLTH_QEMU_TB_LIMIT_MIB" >&2
        return 1
    fi
    if [ "${FLTH_GUEST_MEM+x}" = x ]; then
        if ! [[ "$FLTH_GUEST_MEM" =~ ^[1-9][0-9]{0,5}$ ]]; then
            printf 'vm: FLTH_GUEST_MEM must be a positive integer in MiB (at most six digits), got %s\n' "$FLTH_GUEST_MEM" >&2
            return 1
        fi
        CFG_vm_memory="${FLTH_GUEST_MEM}M"
    fi
    # The shared cache setting controls translations only. The RAM ratio is
    # kept for callers that explicitly opt into the Vagrant-specific limit.
    if [ "${FLTH_ACCELERATOR:-}" = tcg ] && [ -z "${FLTH_VM_MEM+x}" ]; then
        FLTH_QEMU_TB_LIMIT_MIB="$(flth_tcg_cache_mib)" || return
        return 0
    fi
    [ "$FLTH_QEMU_TB_LIMIT_MIB" != 0 ] || return 0

    ceiling=$((FLTH_QEMU_TB_LIMIT_MIB * 3 / 4))
    guest_mib="$(flth_qemu_ram_mib "$CFG_vm_memory")" || return
    [ "$guest_mib" -gt "$ceiling" ] || return 0
    if [ "${FLTH_GUEST_MEM+x}" = x ]; then
        printf 'vm: FLTH_GUEST_MEM=%s exceeds 75%% of FLTH_VM_MEM=%s (%s MiB)\n' "$guest_mib" "$FLTH_QEMU_TB_LIMIT_MIB" "$ceiling" >&2
        return 1
    fi
    CFG_vm_memory="${ceiling}M"
}

flth_qemu_memory_check() {
    local accel="$1" limit="${FLTH_HOST_MEMORY_LIMIT_MIB-unset}"

    FLTH_QEMU_GUEST_MIB="$(flth_qemu_ram_mib "$2")" || return
    FLTH_QEMU_TB_MIB=0
    # QEMU's own overhead is what it spends translating, so only TCG pays it: on
    # KVM and HVF the guest's RAM is mapped and only the guest's pages resident.
    FLTH_QEMU_OVERHEAD_MIB=0
    if [ "$accel" = tcg ]; then
        FLTH_QEMU_OVERHEAD_MIB=384
        if [ "$#" -lt 4 ]; then
            FLTH_QEMU_TB_MIB="$(flth_tcg_cache_mib)" || return
        elif [ "$4" = 0 ]; then
            # QEMU picks its own cache size when tb-size is omitted. Budget
            # for its 1 GiB automatic maximum on supported 64-bit hosts.
            FLTH_QEMU_TB_MIB=1024
        else
            FLTH_QEMU_TB_MIB="$4"
        fi
    fi
    if [ "${FLTH_HOST_MEMORY_LIMIT_MIB+x}" = x ] && ! [[ "$limit" =~ ^[1-9][0-9]{0,5}$ ]]; then
        printf 'vm: FLTH_HOST_MEMORY_LIMIT_MIB must be a positive integer of at most six digits, got %s\n' "$limit" >&2
        return 1
    fi

    FLTH_QEMU_TOTAL_MIB=$((FLTH_QEMU_GUEST_MIB + FLTH_QEMU_TB_MIB + FLTH_QEMU_OVERHEAD_MIB))
    printf '[vm] qemu-memory accelerator=%s ram_mib=%s tb_mib=%s overhead_mib=%s total_mib=%s limit_mib=%s\n' \
        "$accel" "$FLTH_QEMU_GUEST_MIB" "$FLTH_QEMU_TB_MIB" "$FLTH_QEMU_OVERHEAD_MIB" "$FLTH_QEMU_TOTAL_MIB" "$limit" >&2
    # A CI job has 4096 MiB in all (#314): 1024 MiB of it is the runner's and the
    # helpers', and every QEMU the job runs at once shares the rest. The guests
    # already running in this job are $3, their estimates added up (vm.sh,
    # job_guests_mib); the smoke's second half runs two at once.
    local others="${3:-0}" budget=$((FLTH_JOB_MEMORY_MIB - FLTH_JOB_HOST_RESERVE_MIB))
    if [ "${GITHUB_ACTIONS:-}" = true ] && [ $((FLTH_QEMU_TOTAL_MIB + others)) -gt "$budget" ]; then
        if [ "$others" -gt 0 ]; then
            printf 'vm: QEMU memory estimate of %s MiB, with %s MiB for the guests this job already runs, exceeds the CI QEMU budget of %s MiB (a %s MiB job, %s MiB kept for the runner); no guest started\n' \
                "$FLTH_QEMU_TOTAL_MIB" "$others" "$budget" "$FLTH_JOB_MEMORY_MIB" "$FLTH_JOB_HOST_RESERVE_MIB" >&2
        else
            printf 'vm: QEMU memory estimate of %s MiB exceeds the CI QEMU budget of %s MiB (a %s MiB job, %s MiB kept for the runner); no guest started\n' \
                "$FLTH_QEMU_TOTAL_MIB" "$budget" "$FLTH_JOB_MEMORY_MIB" "$FLTH_JOB_HOST_RESERVE_MIB" >&2
        fi
        return 1
    fi
    if [ "$limit" != unset ] && [ "$FLTH_QEMU_TOTAL_MIB" -gt "$limit" ]; then
        printf 'vm: QEMU memory estimate of %s MiB exceeds FLTH_HOST_MEMORY_LIMIT_MIB=%s; no guest started\n' \
            "$FLTH_QEMU_TOTAL_MIB" "$limit" >&2
        return 1
    fi
}
