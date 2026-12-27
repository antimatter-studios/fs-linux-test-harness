#!/usr/bin/env bash
# Every job reports what it held: its cgroup's memory peak and the disk it
# read and wrote (#642, #700).
#
# The sampler is a step of its own so it outlives every other step, and the
# report is guarded by !cancelled() so the reading survives a failed job --
# which is the run worth measuring.
#
# EVERY JOB THAT CHECKS THE REPOSITORY OUT, not only the ones that run tests.
# A job's cost is not predicted by its name: `fixtures` writes a 3 GiB image
# and runs no test, and a guest job is not the only one that can hold 4 GiB.
# A job that calls another workflow has no steps of its own, and a gate job
# that only picks a runner has no checkout either, so neither can run the
# scripts -- both are measured once where the work actually runs.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO"

ruby - <<'RB'
# ruby, not python3: this repository already requires ruby (`ruby -c
# scripts/run-profile.rb` in tests/run.sh), and the macOS runner's python3 has
# no yaml module -- `unit (VM-free, macOS arm64)` failed on exactly that in
# run 48444866098.
require 'yaml'

bad = []
checked = 0
Dir.glob('.github/workflows/*.yml').sort.each do |path|
  doc = begin
    YAML.safe_load(File.read(path), aliases: true)
  rescue Psych::Exception, ArgumentError
    nil
  end
  next unless doc.is_a?(Hash)

  (doc['jobs'] || {}).each do |name, job|
    next unless job.is_a?(Hash)
    # A job that calls another workflow has no steps of its own.
    next if job.key?('uses')

    steps = job['steps'] || []
    # The scripts come from the checkout: without one there is nothing to run.
    next unless steps.any? { |step| step.is_a?(Hash) && step['uses'].to_s.start_with?('actions/checkout') }

    checked += 1
    text = steps.map { |step| "#{step['run']} #{step['name']}" }.join(' ')
    bad << "#{path} job #{name}: no \"Sample the memory the job holds\" step" unless text.include?('job-memory.sh start')
    bad << "#{path} job #{name}: no \"Report what the job held\" step" unless text.include?('report-peak-memory.sh')
  end
end

puts bad
# A guard that found no job is a guard that checked nothing: the path it read
# was not this repository's, and every refusal above went unasked.
if checked.zero?
  puts 'no job with a checkout was found in .github/workflows/*.yml'
  exit 1
end
exit(bad.empty? ? 0 : 1)
RB
