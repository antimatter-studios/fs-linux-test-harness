#!/usr/bin/env bash
#
# smoke-parts.sh — the smoke's two halves together run every step, and CI runs both.
#
# tests/smoke.sh runs in two halves (FLTH_SMOKE_PART=core|guests), which CI runs as
# two jobs per guest so that neither is near its 60-minute limit. A half that lost a
# step, or a CI leg that lost a half, would pass with fewer checks and say nothing:
# so here every `step` is in `core`, in `guests`, or is one both halves run on purpose
# (the host check and the clean start; the sourced files of tests/smoke-profiles and tests/smoke-shared run whole in guests), and CI names both halves for
# every guest it boots.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

smoke="$REPO/tests/smoke.sh"

# Where each step is: the part whose `if part X; then` ... `fi` holds it, or "both".
placed="$(awk '
    /^if part core; then$/ { here = "core"; next }
    /^if part guests; then$/ { here = "guests"; next }
    /^fi # end of part / { here = ""; next }
    /^step "/ { name = $0; sub(/^step "/, "", name); sub(/".*/, "", name); print (here == "" ? "both" : here) "|" name }
' "$smoke")"

both="$(printf '%s\n' "$placed" | sed -n 's/^both|//p' | paste -sd, -)"
check_eq "$both" "host tools,clean start" \
    "only the host check and the clean start run in both halves"
core_steps="$(printf '%s\n' "$placed" | grep -c '^core|')"
guest_steps="$(printf '%s\n' "$placed" | grep -c '^guests|')"
check_eq "$([ "$core_steps" -ge 30 ] && echo enough)" enough "the core half holds the shared guest's steps ($core_steps)"
check_eq "$([ "$guest_steps" -ge 3 ] && echo enough)" enough "the guests half holds the watchdog and kernel steps that boot a guest of their own ($guest_steps)"
check_eq "$(printf '%s\n' "$placed" | cut -d'|' -f2 | sort | uniq -d | paste -sd, -)" "" \
    "no step is run by both halves under one name"

# An unknown part is refused before anything starts.
out="$(FLTH_SMOKE_PART=everything FLTH_SMOKE_GUEST=debian-12 bash "$smoke" 2>&1)"
rc=$?
check_eq "$rc" 2 "an unknown FLTH_SMOKE_PART exits 2"
check_contains "$out" "FLTH_SMOKE_PART must be all, core or guests" "and says what it takes"

# CI boots both halves of every guest, and no leg runs the same half twice.
legs="$(ruby -E UTF-8:UTF-8 -ryaml -e '
    ci = YAML.load_file(ARGV[0])
    ci["jobs"]["smoke-x86_64"]["strategy"]["matrix"]["include"].each do |leg|
      puts "#{leg["guest"]}|#{leg["suite"]}|#{leg["part"]}"
    end' "$REPO/.github/workflows/ci.yml" 2>&1)"
for guest in debian-12 debian-13; do
    for part in core guests; do
        check_contains "$legs" "$guest||$part" "CI runs the $part half on $guest"
    done
done
check_eq "$(printf '%s\n' "$legs" | grep -v '|zfs-' | sort | uniq -d | paste -sd, -)" "" \
    "no two legs of CI's smoke are the same guest and half"
check_contains "$(grep -n 'FLTH_SMOKE_PART' "$REPO/.github/workflows/ci.yml")" 'matrix.part' \
    "the leg's half reaches smoke.sh"

finish smoke-parts
