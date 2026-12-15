#!/usr/bin/env bash
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

accel() { bash "$REPO/scripts/qemu-tcg-accel.sh" "$@"; }
evidence="$SANDBOX/evidence"
output="$(accel 2048 2> "$evidence")"
check_eq "$?" 0 "TCG admission accepts an unset host limit"
check_eq "$output" 'tcg,thread=multi,tb-size=128' "TCG emits only the capped QEMU accelerator argument on stdout"
check_contains "$(cat "$evidence")" 'ram_mib=2048 tb_mib=128 overhead_mib=384 total_mib=2560 limit_mib=unset' "TCG evidence itemizes the memory estimate"

output="$(FLTH_TCG_TB_SIZE_MIB=64 FLTH_HOST_MEMORY_LIMIT_MIB=2496 accel 2G 2> "$evidence")"
check_eq "$?" 0 "TCG admission accepts equality with the configured limit"
check_eq "$output" 'tcg,thread=multi,tb-size=64' "a valid environment override reaches QEMU"
check_contains "$(cat "$evidence")" 'ram_mib=2048 tb_mib=64 overhead_mib=384 total_mib=2496 limit_mib=2496' "the override changes the estimate and is reported"

output="$(FLTH_HOST_MEMORY_LIMIT_MIB=2559 accel 2048M 2> "$evidence")"
check_eq "$?" 1 "TCG refuses a limit even one MiB below the estimate"
check_eq "$output" '' "TCG refusal emits no accelerator argument"
check_contains "$(cat "$evidence")" '2560 MiB exceeds FLTH_HOST_MEMORY_LIMIT_MIB=2559' "the TCG refusal names the limit and the estimate"

for invalid in '' 0 064 1G -1 1025; do
    output="$(FLTH_TCG_TB_SIZE_MIB="$invalid" accel 2048 2>&1)"
    check_eq "$?" 1 "invalid TCG cap '$invalid' is refused"
    check_contains "$output" FLTH_TCG_TB_SIZE_MIB "invalid TCG cap '$invalid' names the setting"
done
for invalid in '' 0 02560 2G -1 1000000; do
    output="$(FLTH_HOST_MEMORY_LIMIT_MIB="$invalid" accel 2048 2>&1)"
    check_eq "$?" 1 "invalid host limit '$invalid' is refused"
    check_contains "$output" FLTH_HOST_MEMORY_LIMIT_MIB "invalid host limit '$invalid' names the setting"
done
for invalid in '' 0 02048 2T -1 1000000; do
    output="$(accel "$invalid" 2>&1)"
    check_eq "$?" 1 "invalid guest RAM '$invalid' is refused"
    check_contains "$output" 'guest RAM' "invalid guest RAM '$invalid' names what is wrong"
done
check_contains "$(accel 2048 extra 2>&1)" 'usage:' "the standalone helper refuses extra arguments"

output="$(GITHUB_ACTIONS=true accel 4G 2>&1)"
check_eq "$?" 1 "CI refuses a guest that exceeds its job budget"
check_contains "$output" 'CI QEMU budget of 3072 MiB' "CI refusal names the budget reserved for QEMU"
output="$(GITHUB_ACTIONS=true FLTH_HOST_MEMORY_LIMIT_MIB=8192 accel 4G 2>&1)"
check_eq "$?" 1 "a larger explicit limit cannot bypass the CI budget"
output="$(GITHUB_ACTIONS=true accel 2G 2>&1)"
check_eq "$?" 0 "the CI default guest fits with TCG overhead"

make_stub_harness
consumer="$SANDBOX/consumer"
make_consumer "$consumer" budget
vm() { (cd "$consumer" && "$STUB_HARNESS/scripts/vm.sh" "$@"); }

output="$(FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2047 vm up 2>&1)"
check_eq "$?" 1 "native boot refuses a budget below the guest's RAM"
check_contains "$output" 'ram_mib=2048 tb_mib=0 overhead_mib=0 total_mib=2048 limit_mib=2047' "native boot evidence has neither translation cache nor QEMU overhead"
check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 0 "native refusal never calls the engine boot"
output="$(FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2048 FLTH_TCG_TB_SIZE_MIB=64 vm up 2>&1)"
check_eq "$?" 0 "native boot accepts equality and ignores TCG tuning"
check_contains "$output" 'ram_mib=2048 tb_mib=0 overhead_mib=0 total_mib=2048 limit_mib=2048' "native success emits the admission evidence"
check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 1 "only the admitted native boot reaches the engine"
vm down > "$SANDBOX/down" 2>&1
check_eq "$?" 0 "the admitted native guest stops"

# A CI job's guests share one budget (#314): smoke's second half runs two guests
# at once, and each was admitted as though it were alone.
other="$FLTH_CACHE_DIR/machines/other"
mkdir -p "$other"
echo 1920 > "$other/qemu-memory-mib"
: > "$other/stub.alive"
output="$(GITHUB_ACTIONS=true FLTH_SHARED_MEMORY=1536M vm up 2>&1)"
check_eq "$?" 1 "CI refuses a guest that fits alone but not beside the job's running guest"
check_contains "$output" 'QEMU memory estimate of 1536 MiB, with 1920 MiB for the guests this job already runs, exceeds the CI QEMU budget of 3072 MiB (a 4096 MiB job, 1024 MiB kept for the runner)' \
    "the refusal names both estimates, the budget and the job ceiling"
check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 1 "the refused boot never calls the engine"
echo 1408 > "$other/qemu-memory-mib"
output="$(GITHUB_ACTIONS=true FLTH_SHARED_MEMORY=1G vm up 2>&1)"
check_eq "$?" 0 "smoke's two 1 GiB guests fit the CI budget together"
check_eq "$(cat "$FLTH_CACHE_DIR"/machines/shared-*/qemu-memory-mib 2>/dev/null | head -1)" 1024 \
    "an admitted boot records its estimate for the job's next guest"
vm down > "$SANDBOX/down" 2>&1
echo 1920 > "$other/qemu-memory-mib"
rm -f "$other/stub.alive"
output="$(GITHUB_ACTIONS=true FLTH_SHARED_MEMORY=1536M vm up 2>&1)"
check_eq "$?" 0 "a guest that has stopped no longer counts against the job"
vm down > "$SANDBOX/down" 2>&1
: > "$other/stub.alive"
output="$(GITHUB_ACTIONS='' FLTH_SHARED_MEMORY=1536M vm up 2>&1)"
check_eq "$?" 0 "off CI the job budget does not apply"
vm down > "$SANDBOX/down" 2>&1
rm -f "$other/stub.alive"
check_contains "$(GITHUB_ACTIONS=true accel 4G 2>&1)" '(a 4096 MiB job, 1024 MiB kept for the runner)' \
    "a guest alone over the budget names the job ceiling too"

output="$(FLTH_ACCELERATOR=tcg FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2432 vm up 2>&1)"
check_eq "$?" 1 "TCG guest refuses a budget that only covers native boot"
check_contains "$output" 'ram_mib=2048 tb_mib=128 overhead_mib=384 total_mib=2560 limit_mib=2432' "Vagrant admission uses the same default TCG cache as the standalone helper"
output="$(FLTH_ACCELERATOR=tcg FLTH_VM_MEM=0 FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2432 vm up 2>&1)"
check_eq "$?" 1 "an explicit automatic cache still counts toward admission"
check_contains "$output" 'ram_mib=2048 tb_mib=1024 overhead_mib=384 total_mib=3456 limit_mib=2432' "TCG admission budgets for QEMU's automatic cache when explicitly requested"
output="$(FLTH_ACCELERATOR=tcg FLTH_TCG_TB_SIZE_MIB=64 FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2432 vm up 2>&1)"
check_contains "$output" 'ram_mib=2048 tb_mib=64 overhead_mib=384 total_mib=2496 limit_mib=2432' "the shared cache override reaches Vagrant admission without clamping RAM"
check_contains "$(FLTH_ACCELERATOR=tcg FLTH_TCG_TB_SIZE_MIB=64 vm config)" 'vm.tcg_cache_limit_mib=64' "the shared cache override is also used for the launch"
check_contains "$(FLTH_ACCELERATOR=tcg FLTH_VM_MEM=512 FLTH_TCG_TB_SIZE_MIB=64 vm config)" 'vm.tcg_cache_limit_mib=512' "an explicit Vagrant cache setting keeps precedence"
check_contains "$(FLTH_ACCELERATOR=tcg vm config)" 'machines/shared-debian-12-disk-tmp-tcg' "TCG selects its own shared guest state"
# The guest's architecture is exported to every script vm.sh starts, so naming
# the host's own must not name another machine.
host_arch="$(uname -m)"
case "$host_arch" in arm64) host_arch=aarch64 ;; esac
check_eq "$(FLTH_GUEST_ARCH="$host_arch" vm config)" "$(vm config)" "a guest of the host's own architecture, named or not, is the same machine"
check_eq "$(FLTH_ACCELERATOR=tcg FLTH_GUEST_ARCH="$host_arch" vm config)" "$(FLTH_ACCELERATOR=tcg vm config)" "  and so under TCG"
# The machine's name is the guest's hostname (FLTH_VM_NAME, which the
# Vagrantfile checks), so a guest of either architecture, on any host, has a
# name that is a hostname label: no underscore from x86_64.
hostname_pattern='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
for arch in x86_64 aarch64; do
    name="$(FLTH_ACCELERATOR=tcg FLTH_GUEST_ARCH="$arch" vm config | sed -n 's|^machine=.*/||p')"
    if [[ "$name" =~ $hostname_pattern ]]; then
        ok "a TCG $arch guest's machine name '$name' is a hostname label"
    else
        bad "a TCG $arch guest's machine name '$name' is not a hostname label"
    fi
done

output="$(FLTH_ACCELERATOR=tcg FLTH_VM_MEM=512 FLTH_GUEST_MEM=256 FLTH_HOST_MEMORY_LIMIT_MIB=1151 vm up 2>&1)"
check_eq "$?" 1 "TCG guest refuses a budget below the two selected sizes plus overhead"
check_contains "$output" 'ram_mib=256 tb_mib=512 overhead_mib=384 total_mib=1152 limit_mib=1151' "both new sizes reach preflight"

check_contains "$(FLTH_VM_MEM=129 vm config)" 'vm.memory=96M' "an unset guest size is capped at 75% of the configured cache, rounded down"
check_contains "$(FLTH_VM_MEM=8192 FLTH_RESOURCE_PROFILE=low vm config)" 'vm.memory=2G' "a profile size already below the ceiling is kept"
check_contains "$(FLTH_VM_MEM=1024 FLTH_SHARED_MEMORY=256M vm config)" 'vm.memory=256M' "the legacy size still works as a fallback"
check_contains "$(FLTH_VM_MEM=256 FLTH_GUEST_MEM=192 FLTH_SHARED_MEMORY=2G vm config)" 'vm.memory=192M' "the explicit guest size overrides the legacy size and can equal 75% of the limit"
out="$(FLTH_VM_MEM=256 FLTH_GUEST_MEM=193 vm config 2>&1)"
check_eq "$?" 1 "an explicit guest size over 75% is rejected"
check_contains "$out" 'FLTH_GUEST_MEM=193 exceeds 75% of FLTH_VM_MEM=256 (192 MiB)' "the rejection names both settings and the maximum"
for cap in '' 0; do
    out="$(FLTH_VM_MEM="$cap" FLTH_GUEST_MEM=4096 vm config)"
    check_contains "$out" 'vm.memory=4096M' "cache limit '$cap' leaves guest RAM unrestricted by the ratio"
    check_contains "$out" 'vm.tcg_cache_limit_mib=0' "cache limit '$cap' selects automatic sizing"
done
check_contains "$(FLTH_GUEST_MEM=4096 vm config)" 'vm.memory=4096M' "an unset cap leaves guest RAM unrestricted by the ratio"
for cap in 127 128M -1 4294967296; do
    out="$(FLTH_VM_MEM="$cap" vm config 2>&1)"
    check_eq "$?" 1 "invalid cache limit '$cap' is rejected"
    check_contains "$out" 'FLTH_VM_MEM' "the rejection names the cache setting"
done
for guest in '' 0 2G -1; do
    out="$(FLTH_GUEST_MEM="$guest" vm config 2>&1)"
    check_eq "$?" 1 "invalid explicit guest size '$guest' is rejected"
    check_contains "$out" 'FLTH_GUEST_MEM' "the rejection names the guest setting"
done

# Keep the stand-in lifecycle, but use the direct engine's real accelerator
# probe. FLTH_QEMU_ACCEL alone selects TCG for this engine.
mv "$STUB_HARNESS/scripts/lib/engine.sh" "$STUB_HARNESS/scripts/lib/engine-stub.sh"
cat > "$STUB_HARNESS/scripts/lib/engine.sh" <<'STUB'
. "$FLTH_HARNESS/scripts/lib/engine-qemu.sh"
. "$FLTH_HARNESS/scripts/lib/engine-stub.sh"
STUB
tcg_vm() { FLTH_ENGINE=qemu FLTH_QEMU_ACCEL=tcg FLTH_SHARED_MEMORY=2G vm "$@"; }

for cap in default 64; do
    unset FLTH_TCG_TB_SIZE_MIB
    if [ "$cap" = default ]; then
        limit=2560
    else
        export FLTH_TCG_TB_SIZE_MIB="$cap"
        limit=2496
    fi
    below=$((limit - 1))
    FLTH_HOST_MEMORY_LIMIT_MIB="$below" accel 2G > "$SANDBOX/accel" 2> "$evidence"
    check_eq "$?" 1 "standalone TCG refuses one MiB below the $cap cache estimate"
    : > "$FLTH_TEST_STUB/calls"
    output="$(FLTH_HOST_MEMORY_LIMIT_MIB="$below" tcg_vm up 2>&1)"
    check_eq "$?" 1 "direct QEMU refuses one MiB below the $cap cache estimate"
    check_contains "$output" "$(sed -n '/^\[vm\] qemu-memory /p' "$evidence")" \
        "direct QEMU budgets the same $cap TCG cache as the standalone helper"
    check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 0 "the direct engine is never called after refusal"
    output="$(FLTH_HOST_MEMORY_LIMIT_MIB="$limit" tcg_vm up 2>&1)"
    check_eq "$?" 0 "direct QEMU admits equality at the $cap cache estimate"
    check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 1 "only the admitted direct boot calls the engine"
    tcg_vm down > "$SANDBOX/down" 2>&1
    check_eq "$?" 0 "the admitted direct guest stops"
done

finish qemu-memory
