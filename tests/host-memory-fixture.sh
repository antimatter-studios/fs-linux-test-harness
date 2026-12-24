#!/usr/bin/env bash
# Consumers can supply a memory fixture without the harness tests' awk shim.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
C="$SANDBOX/consumer"
make_consumer "$C" memory-fixture
export FLTH_CONFIG="$C/fs-linux-test-harness.toml"
mkdir -p "$SANDBOX/probe-bin"
cat > "$SANDBOX/probe-bin/uname" <<'STUB'
#!/bin/sh
case "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) exec /usr/bin/uname "$@" ;; esac
STUB
# Refuse the real memory probe instead of depending on this machine's free RAM.
# Other awk calls still run normally, including actual parsing of the fixture.
cat > "$SANDBOX/probe-bin/awk" <<'STUB'
#!/bin/sh
if [ "$#" = 2 ] && [ "$2" = /proc/meminfo ]; then
    case "$1" in *'^MemAvailable:'*) echo real-probe >> "$FLTH_TEST_STUB/real-probes"; exit 19 ;; esac
fi
exec /usr/bin/awk "$@"
STUB
chmod +x "$SANDBOX/probe-bin/"*
export PATH="$SANDBOX/probe-bin:$PATH"
printf 'MemAvailable: 67108864 kB\n' > "$FLTH_TEST_MEMINFO"
out="$(cd "$C" && "$VM" up 2>&1)"; rc=$?
check_eq "$rc" 0 'a stub consumer boots using its explicit ample-memory fixture'
check_eq "$([ -f "$FLTH_TEST_STUB/real-probes" ] && echo read || echo untouched)" untouched 'admission never consults real host memory with an explicit fixture'
(cd "$C" && "$VM" down) > "$SANDBOX/down.log" 2>&1
for contents in 'MemAvailable: 0 kB' 'MemTotal: 67108864 kB'; do
    printf '%s\n' "$contents" > "$FLTH_TEST_MEMINFO"
    stub_state absent
    : > "$FLTH_TEST_STUB/calls"
    out="$(cd "$C" && "$VM" up 2>&1)"; rc=$?
    check_eq "$rc" 1 'insufficient or malformed fixture memory refuses a boot'
    check_eq "$(grep -c '^up' "$FLTH_TEST_STUB/calls" || true)" 0 'fixture refusal never asks the engine to boot'
    case "$contents" in
        *MemAvailable*)
            check_contains "$out" '0 MiB available' 'the low-memory fixture is measured exactly'
            check_contains "$out" '2048 MiB left for the host' 'a workstation keeps the 2048 MiB reserve' ;;
        *) check_contains "$out" 'free memory could not be measured' 'a missing MemAvailable field refuses safely' ;;
    esac
done
# A cgroup limit caps what counts as free; its inactive file cache does not count as used.
printf 'MemAvailable: 67108864 kB\n' > "$FLTH_TEST_MEMINFO"
export FLTH_TEST_CGROUP="$SANDBOX/cgroup"
mkdir -p "$FLTH_TEST_CGROUP"
echo $((4096 * 1048576)) > "$FLTH_TEST_CGROUP/memory.max"
echo $((4000 * 1048576)) > "$FLTH_TEST_CGROUP/memory.current"
stub_state absent
out="$(cd "$C" && "$VM" up 2>&1)"; rc=$?
check_eq "$rc" 1 'a cgroup limit nearly used up refuses a boot'
check_contains "$out" '96 MiB available' 'the cgroup limit minus its usage is what counts as free'
printf 'active_file %s\ninactive_file %s\n' $((5 * 1048576)) $((1000 * 1048576)) > "$FLTH_TEST_CGROUP/memory.stat"
out="$(cd "$C" && "$VM" up 2>&1)"; rc=$?
check_eq "$rc" 1 'a cgroup still short after its cache is discounted refuses a boot'
check_contains "$out" '1096 MiB available' 'the inactive file cache is not counted as used'
check_contains "$out" '1024 MiB left for the host' 'a cgroup-capped figure keeps the smaller CI reserve'
out="$(cd "$C" && FLTH_HOST_MEMORY_RESERVE_MIB=300 "$VM" up 2>&1)"; rc=$?
check_contains "$out" '300 MiB left for the host' 'FLTH_HOST_MEMORY_RESERVE_MIB overrides the cgroup reserve'
# The CI pod of rust-fs-btrfs run 47459972583: 3890 MiB free under a 4096 MiB
# limit, which the 2048 MiB reserve refused for a 1664 MiB guest.
rm -f "$FLTH_TEST_CGROUP/memory.stat"
echo $((206 * 1048576)) > "$FLTH_TEST_CGROUP/memory.current"
stub_state absent
out="$(cd "$C" && FLTH_SHARED_MEMORY=1664M "$VM" up 2>&1)"; rc=$?
check_eq "$rc" 0 'a 1664 MiB guest boots in a 4096 MiB pod with 3890 MiB free'
(cd "$C" && "$VM" down) > "$SANDBOX/down.log" 2>&1
# The lower of the two figures decides, and the waiting line and the refusal both
# name it (#447). The 30 s between two looks is not slept.
mkdir -p "$SANDBOX/no-wait-bin"
cat > "$SANDBOX/no-wait-bin/sleep" <<'STUB'
#!/bin/sh
[ "$1" = 30 ] || exec /bin/sleep "$@"
STUB
chmod +x "$SANDBOX/no-wait-bin/sleep"
short_of_memory() {
    stub_state absent
    out="$(cd "$C" && PATH="$SANDBOX/no-wait-bin:$PATH" FLTH_HOST_MEMORY_WAIT_SECONDS=30 "$VM" up 2>&1)"; rc=$?
    waiting="$(grep 'waiting for host memory' <<<"$out")"
    refusal="$(grep 'not enough host memory' <<<"$out")"
}
printf 'MemAvailable: %s kB\n' $((500 * 1024)) > "$FLTH_TEST_MEMINFO"
short_of_memory
check_eq "$rc" 1 'a machine short of memory refuses a boot its cgroup has room for'
for line in "$waiting" "$refusal"; do
    check_contains "$line" "500 MiB available (the machine's MemAvailable)" 'a shortage of the machine is named as the machine'
    check_lacks "$line" 'cgroup' 'a shortage of the machine does not blame the cgroup'
done
printf 'MemAvailable: 67108864 kB\n' > "$FLTH_TEST_MEMINFO"
echo $((4000 * 1048576)) > "$FLTH_TEST_CGROUP/memory.current"
short_of_memory
check_eq "$rc" 1 'a cgroup short of memory refuses a boot its machine has room for'
for line in "$waiting" "$refusal"; do
    check_contains "$line" '96 MiB available (the room under the cgroup limit)' 'a shortage under the cgroup limit is named as the cgroup'
    check_lacks "$line" 'MemAvailable' 'a shortage under the cgroup limit does not blame the machine'
done
unset FLTH_TEST_CGROUP
out="$(FLTH_TEST_MEMINFO="$SANDBOX/missing" "$VM" up 2>&1)"; rc=$?
check_eq "$rc" 1 'an unreadable explicit fixture refuses rather than using real RAM'
check_contains "$out" 'free memory could not be measured' 'an unreadable fixture explains the failure'
finish host-memory-fixture
