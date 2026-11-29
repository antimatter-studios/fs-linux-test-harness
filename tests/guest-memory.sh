#!/usr/bin/env bash
# Guest memory is the kernel's total minus available, in MiB.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
measure() { bash "$REPO/scripts/lib/guest-memory.sh" measure "$SANDBOX/meminfo"; }
printf 'MemTotal: 4096000 kB\nMemAvailable: 2048000 kB\n' > "$SANDBOX/meminfo"
check_eq "$(measure)" 2000 'guest used memory comes from total less available'
printf 'MemTotal: 4096000 kB\nMemAvailable: 0 kB\n' > "$SANDBOX/meminfo"
check_eq "$(measure)" 4000 'zero available memory is a valid measurement'
printf 'MemTotal: 4096000 kB\n' > "$SANDBOX/meminfo"
check_eq "$(measure)" unknown 'a missing available field is unknown'
printf 'MemTotal: 1024 kB\nMemAvailable: 2048 kB\n' > "$SANDBOX/meminfo"
check_eq "$(measure)" unknown 'available above total is unknown'
rm "$SANDBOX/meminfo"
check_eq "$(measure)" unknown 'an unreadable meminfo is unknown'
finish guest-memory
