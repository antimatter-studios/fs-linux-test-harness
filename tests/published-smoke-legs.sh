#!/usr/bin/env bash
#
# published-smoke-legs.sh — every published guest disk has a CI smoke leg that
# boots it on the QEMU engine and fails unless the engine said it used the
# verified published disk (#355).
#
# The pins in guest-disks/ are what scripts/published-disk.py verifies by
# checksum. A guest with a pin but no smoke leg, or a leg that boots a guest
# without checking the engine's verified-published line, would leave that guest's
# disk unproven in CI while every test still passed.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool ruby 'install ruby / brew install ruby' || finish published-smoke-legs
new_sandbox

report="$SANDBOX/legs"
ruby -E UTF-8:UTF-8 -ryaml -rjson - "$REPO" > "$report" 2>&1 <<'RUBY'
repo = ARGV[0]
ci = YAML.load_file(File.join(repo, ".github/workflows/ci.yml"))
legs = []

job = ci["jobs"]["smoke-x86_64"]
job["strategy"]["matrix"]["include"].each do |leg|
  next if leg["zfs"]
  script = leg["published_boot"] ? "tests/smoke-debian-11/run.sh" : "tests/smoke.sh"
  text = File.read(File.join(repo, script))
  legs << [leg["guest"], "x86_64", "ci.yml smoke-x86_64 #{leg["part"] || leg["suite"]} (#{script})", text]
end

ci["jobs"].each do |name, job|
  next unless job.is_a?(Hash) && job["env"].is_a?(Hash)
  if job.dig("strategy", "matrix", "boot")
    steps = job["steps"].map { |s| s["run"].to_s }.join("\n")
    job["strategy"]["matrix"]["boot"].each do |boot|
      job["strategy"]["matrix"].fetch("arch", []).each do |arch|
        legs << [boot["guest"], arch, "ci.yml #{name} #{boot["guest"]} #{arch}", steps]
      end
    end
  elsif job["env"]["FLTH_GUEST_BOX"] == "rpi"
    steps = job["steps"].map { |s| s["run"].to_s }.join("\n")
    next unless steps.include?("tests/smoke-rpi/run.sh")
    text = File.read(File.join(repo, "tests/smoke-rpi/run.sh"))
    legs << ["rpi", "aarch64", "ci.yml #{name} (tests/smoke-rpi/run.sh)", text]
  end
end

pins = Dir[File.join(repo, "guest-disks", "*.json")].sort.map do |path|
  pin = JSON.parse(File.read(path))
  [pin["guest"], pin["architecture"], File.basename(path), path]
end

pins.each do |guest, arch, name, _|
  found = legs.select { |lg| lg[0] == guest && lg[1] == arch }
  if found.empty?
    puts "bad\t#{name}: no CI smoke leg boots #{guest} #{arch}"
  elsif found.none? { |lg| lg[3].include?("using the verified published") }
    puts "bad\t#{name}: its CI smoke leg does not check the verified published disk line"
  else
    puts "ok\t#{name}: a CI smoke leg boots #{guest} #{arch} and checks the verified published disk line"
  end
end
RUBY
while IFS="$(printf '\t')" read -r verdict what; do
    case "$verdict" in
        ok) ok "$what" ;;
        bad) bad "$what" ;;
        *) bad "ruby: $verdict $what" ;;
    esac
done < "$report"

finish published-smoke-legs
