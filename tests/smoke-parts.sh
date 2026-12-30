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

smoke="${SMOKE_PARTS_SCRIPT:-$REPO/tests/smoke.sh}"  # the override is for showing the check red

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

# The steps only the Debian 12 run on the Debian box has are the ones that boot
# Debian 12 whichever guest the run is for. A step moved in here that boots the run's
# own guest would no longer run on Debian 13, and a fixture given another guest would
# no longer be a repeat. The Pi box replaces the Debian root and boot, so it runs its
# own hostname and kernel-config assertions instead.
only="$(awk '/^if \[ "\$SMOKE_GUEST" = debian-12 \] && \[ "\$SMOKE_BOX" = debian \]; then$/ { here = 1; next }
    /^fi # end of debian-12 only$/ { here = 0 } here' "$smoke")"
check_eq "$(printf '%s\n' "$only" | sed -n -e 's/^step "\([^:]*\):.*/\1/p' -e 's/^\. "\$REPO\/\(.*\)"$/\1/p' | paste -sd, -)" \
    "kernel,tests/smoke-profiles/guest.sh,tests/smoke-profiles/concurrent.sh" \
    "the kernel and run-profile steps, and no others, run for Debian 12 alone"
check_eq "$(printf '%s\n' "$only" | grep -cE '"\$VM"|SMOKE_GUEST' || true)" 0 "none of them boots the guest the run is for"
check_eq "$(grep -cF 'SMOKE_BOX="$(flth_guest_box)"' "$smoke")" 1 \
    "smoke.sh asks the engine for the box it boots"
check_eq "$(grep -cF 'check_eq "$("$VM" run hostname 2>/dev/null)" rpi-dev' "$smoke")" 1 \
    "the rpi box asserts the Pi image's own hostname"
check_eq "$(grep -cF 'check_eq "$("$VM" run hostname 2>/dev/null)" "$smoke_machine"' "$smoke")" 1 \
    "the Debian box still asserts the shared machine's hostname"
check_eq "$(grep -cF '"Linux rpi-dev "' "$smoke")" 1 "the rpi uname check names its hostname"
check_eq "$(grep -cF '"Linux $smoke_machine"' "$smoke")" 1 "the Debian uname check still names the shared machine"
return_check="$(sed -n '/guest_check = (/,/^    )/p' "$REPO/tests/smoke-memory/return.py")"
check_contains "$return_check" 'if [ -r "$config" ]; then' \
    "the memory guest check reads the running kernel's config when present"
check_contains "$return_check" '/sys/module/page_reporting/parameters/page_reporting_order' \
    "and otherwise asks the live kernel for page reporting"
check_contains "$return_check" 'test -d /sys/module/virtio_balloon' \
    "and the bound balloon driver"
check_eq "$(sed -n 's/^guest = //p' "$REPO/tests/smoke-kernel-consumer/fs-linux-test-harness.toml")" "" "the kernel consumer pins no guest, so it boots the default one"
check_eq "$(grep -ho 'guest = "[^"]*"' "$REPO"/tests/smoke-profiles/*.sh | sort -u)" 'guest = "debian-12"' "and every run profile pins Debian 12"

# Nothing the core half sets may be used by the guests half unless that sets it first:
# `guests` runs alone on another runner, where core never ran. A function, a variable
# (also one a `read`, a `for` or `local` sets, or one set on a line after another
# command), or a variable's use inside a function that guests calls, is found by name.
# The files `guests` sources are read as part of it. What is set before `if part core`
# is in both halves, so it is not looked at.
# The script is a here-document outside any $( ): macOS's bash 3.2 cannot read one inside.
orphans_file="$(mktemp "${TMPDIR:-/tmp}/smoke-parts.XXXXXX")"
ruby -E UTF-8:UTF-8 - "$smoke" "$REPO" > "$orphans_file" 2>&1 <<'RUBY'
smoke, repo = ARGV
lines = File.readlines(smoke, chomp: true)
core_open = lines.index("if part core; then")
core_close = lines.index { |l| l.start_with?("fi # end of part core") }
guests_open = lines.index("if part guests; then")
guests_close = lines.index { |l| l.start_with?("fi # end of part guests") }
abort "the halves are not marked" unless core_open && core_close && guests_open && guests_close
inline = lambda do |chunk, base|
  chunk.each_with_index.flat_map do |l, i|
    here = [["#{File.basename(smoke)}:#{base + i + 1}", l]]
    if l =~ /^\. "\$REPO\/(.+)"$/ && File.exist?("#{repo}/#{$1}")
      here + File.readlines("#{repo}/#{$1}", chomp: true).each_with_index.map { |t, n| ["#{$1}:#{n + 1}", t] }
    else
      here
    end
  end
end
pre = inline.call(lines[0...core_open], 0)
core = inline.call(lines[(core_open + 1)...core_close], core_open + 1)
guests = inline.call(lines[(guests_open + 1)...guests_close], guests_open + 1)
ID = /[A-Za-z_][A-Za-z0-9_]*/
KEYWORDS = %w[if then else elif fi do done while until for in case esac function select time]
bare = ->(l) { l.sub(/(^|\s)#.*$/, "") }
defined = lambda do |set|
  names = {}
  set.each do |at, raw|
    l = bare.call(raw)
    l.scan(/^\s*(?:function\s+)?(#{ID})\(\)/) { |(n)| names[n] ||= at }
    l.scan(/(?:^|[;&|(]\s*|\b(?:then|do|else)\s+)\s*(?:(?:export|local|readonly|declare(?:\s+-\w+)?)\s+)?(#{ID})=/) { |(n)| names[n] ||= at }
    l.scan(/\bread\s+(?:-\w+\s+)*(#{ID})/) { |(n)| names[n] ||= at }
    l.scan(/\bfor\s+(#{ID})\s+in\b/) { |(n)| names[n] ||= at }
    l.scan(/\b(?:local|export)\s+((?:#{ID}\s*)+)(?:$|[;&|])/) { |(m)| m.split.each { |n| names[n] ||= at } }
  end
  names
end
used = lambda do |set, functions|
  names = {}
  set.each do |at, raw|
    l = bare.call(raw)
    l.scan(/\$\{?(#{ID})/) { |(n)| names[n] ||= at }
    # A function is also called as a word: at a command, in $( ), or in a check's quoted test.
    functions.each do |f|
      names[f] ||= at if l =~ /(?:^|[;&|(`'"]\s*|\$\(\s*|\s!\s*)#{Regexp.escape(f)}(?=[\s;)'"]|$)/
    end
  end
  names
end
in_pre = defined.call(pre)
in_core = defined.call(core).reject { |n, _| in_pre.key?(n) || KEYWORDS.include?(n) }
in_guests = defined.call(guests)
core_functions = core.map { |_, raw| bare.call(raw)[/^\s*(?:function\s+)?(#{ID})\(\)/, 1] }.compact
reads = used.call(guests, core_functions)
in_core.each do |name, where|
  next unless reads.key?(name)
  # Set by guests before its own first use is fine.
  first_set = in_guests[name]
  next if first_set && guests.index { |at, _| at == first_set } <= guests.index { |at, _| at == reads[name] }
  puts "#{name} (set in core at #{where}, used in guests at #{reads[name]})"
end
RUBY
orphans="$(cat "$orphans_file")"
rm -f "$orphans_file"
check_eq "$orphans" "" "nothing the core half sets is used by the guests half before the guests half sets it"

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
