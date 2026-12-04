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

output="$(FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2431 vm up 2>&1)"
check_eq "$?" 1 "native boot refuses a budget below RAM plus overhead"
check_contains "$output" 'ram_mib=2048 tb_mib=0 overhead_mib=384 total_mib=2432 limit_mib=2431' "native boot evidence has no translation cache"
check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 0 "native refusal never calls the engine boot"
output="$(FLTH_SHARED_MEMORY=2G FLTH_HOST_MEMORY_LIMIT_MIB=2432 FLTH_TCG_TB_SIZE_MIB=64 vm up 2>&1)"
check_eq "$?" 0 "native boot accepts equality and ignores TCG tuning"
check_contains "$output" 'ram_mib=2048 tb_mib=0 overhead_mib=384 total_mib=2432 limit_mib=2432' "native success emits the admission evidence"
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
check_contains "$output" 'QEMU memory estimate of 1920 MiB, with 1920 MiB for the guests this job already runs, exceeds the CI QEMU budget of 3072 MiB (a 4096 MiB job, 1024 MiB kept for the runner)' \
    "the refusal names both estimates, the budget and the job ceiling"
check_eq "$(grep -c '^up$' "$FLTH_TEST_STUB/calls")" 1 "the refused boot never calls the engine"
echo 1408 > "$other/qemu-memory-mib"
output="$(GITHUB_ACTIONS=true FLTH_SHARED_MEMORY=1G vm up 2>&1)"
check_eq "$?" 0 "smoke's two 1 GiB guests fit the CI budget together"
check_eq "$(cat "$FLTH_CACHE_DIR"/machines/shared-*/qemu-memory-mib 2>/dev/null | head -1)" 1408 \
    "an admitted boot records its estimate for the job's next guest"
vm down > "$SANDBOX/down" 2>&1
echo 1920 > "$other/qemu-memory-mib"
rm -f "$other/stub.alive"
output="$(GITHUB_ACTIONS=true FLTH_SHARED_MEMORY=1536M vm up 2>&1)"
check_eq "$?" 0 "a guest that has stopped no longer counts against the job"
vm down > "$SANDBOX/down" 2>&1
: > "$other/stub.alive"
output="$(GITHUB_ACTIONS= FLTH_SHARED_MEMORY=1536M vm up 2>&1)"
check_eq "$?" 0 "off CI the job budget does not apply"
vm down > "$SANDBOX/down" 2>&1
check_contains "$(GITHUB_ACTIONS=true accel 4G 2>&1)" '(a 4096 MiB job, 1024 MiB kept for the runner)' \
    "a guest alone over the budget names the job ceiling too"

finish qemu-memory
