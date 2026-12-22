#!/usr/bin/env bash
#
# ci-gates.sh — every workflow job takes its runner from a gate job.
#
# A job that may run on our hardware has a gate job, `<job>-gate`, just
# before it, on the `antimatter-vps-gate` runner, whose one step,
# `runner-gate pick <class>`, answers the runner label the job then runs on.
# The gate accepts no other name than `gate` or `<job>-gate`, and no other
# shape. A gate has its job's `needs` and `if`, so it never picks a runner for
# a job that will not run; a job that runs whatever became of the jobs before
# it (`always()`) falls back to GitHub's runner when its gate answered
# nothing. A matrix job shares one gate across its legs. CI also runs the
# ZFS profile on an explicit hosted leg to cover both runner classes. A job that only calls a reusable workflow (`uses:`) has no
# runner of its own and no gate.
#
# The class is the job's: a job that boots a VM needs KVM, unless it sets
# FLTH_ACCELERATOR=tcg for software emulation. Our runner's image
# carries less than GitHub's, so a Linux job installs on it what it calls.
# The per-run picker (scripts/pick-ci-runner.sh) and its reservation are gone.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool ruby 'install ruby / brew install ruby' || { finish ci-gates; exit 1; }

# The checks read the workflows with Ruby's YAML (no aliases, so Ruby 2.6 and
# 3.x read them alike) and print one "ok"/"bad" line each.
# Our runner may have no locale (LANG unset), where Ruby reads files as
# US-ASCII; the test runs under that locale on every host, and reads the
# workflows as UTF-8 whatever the locale.
# The Ruby is a here-document in a function, not inside "$( )": bash 3.2
# (macOS) reads quotes in a here-document within a command substitution,
# so one apostrophe in a Ruby comment there ends the file early.
gates_ruby() {
LC_ALL=C LANG=C ruby -E UTF-8:UTF-8 -ryaml - "$REPO/.github" <<'RUBY'
github = ARGV[0]
GATE_LABEL = "antimatter-vps-gate"
OUTPUT = "${{ steps.pick.outputs.runner }}"
FALLBACK = "ubuntu-latest"
CLASSES = %w[linux-x64 linux-x64-kvm linux-arm64 macos-arm64 windows-x64 windows-arm64]
# The class each job asks for. A job added, renamed or moved to another class
# is added here, on purpose.
DISK_BUILDER = "${{ inputs.architecture == 'arm64' && 'linux-arm64' || 'linux-x64-kvm' }}"
EXPECTED = {
  "ci.yml" => { "changes" => "linux-x64", "unit-linux" => "linux-x64", "unit-macos" => "macos-arm64",
                "smoke-x86_64" => "linux-x64-kvm", "layer-x86_64" => "linux-x64-kvm", "smoke-tcg" => "linux-x64", "ci-ok" => "linux-x64", "release" => "linux-x64" },
  "kvm-probe.yml" => { "probe-arm64" => "linux-arm64", "probe-x64" => "linux-x64-kvm",
                       "debian-13-boot" => "linux-x64-kvm", "virtiofs-hotplug" => "linux-x64-kvm" },
  "macos-host.yml" => { "host" => "macos-arm64" },
  "branch-reap.yml" => {},
  "zfs-vm-disk-trial.yml" => { "trial" => DISK_BUILDER, "publish" => "linux-x64" },
  "keep-chore.yml" => {},
  "guest-disks.yml" => { "publish" => "linux-x64" },
}
# Jobs on GitHub's default hosted runners, with the exact label they use and
# no self-hosted gate (#355 owner direction 2026-12-28). The arm64 smoke legs
# run on GitHub-hosted arm64 images; each is held to its exact default label.
HOSTED = {
  "ci.yml" => { "smoke-rpi-arm64" => "ubuntu-24.04-arm",
                "smoke-macos-arm64" => "macos-15" },
}
# What a job's own steps call that our runner's image may not carry.
TOOLS = { "ci.yml" => { "unit-linux" => %w[jq ruby shellcheck], "smoke-tcg" => %w[ruby perl jq lsb-release],
                        "ci-ok" => %w[jq curl], "release" => %w[gh jq] } }
KVM = /ci-setup-linux\.sh|accel=kvm/

def ok(msg) puts "ok\t#{msg}" end
def bad(msg) puts "bad\t#{msg}" end
def check(cond, msg) cond ? ok(msg) : bad(msg) end
def needs(job) Array(job["needs"]) end
def gate?(job) job["runs-on"] == GATE_LABEL end

lint = File.join(github, "actionlint.yaml")
labels = File.exist?(lint) ? ((YAML.load_file(lint)["self-hosted-runner"] || {})["labels"] || []) : []
check labels.include?(GATE_LABEL), "actionlint.yaml declares the #{GATE_LABEL} label"

files = Dir[File.join(github, "workflows", "*.yml")].map { |f| File.basename(f) }.sort
check files == EXPECTED.keys.sort, "every workflow is listed here (#{files.join(' ')})"

files.each do |wf|
  text = File.read(File.join(github, "workflows", wf))
  jobs = YAML.load(text)["jobs"]
  order = jobs.keys
  expected = EXPECTED[wf] || {}
  check text !~ /pick-ci-runner|runner-gate\.antimatter-studios\.com|linux_runner/, "#{wf}: no old per-run picker remains"

  jobs.each do |id, job|
    if gate?(job)
      check id == "gate" || (id.end_with?("-gate") && jobs.key?(id.sub(/-gate\z/, "")) && !gate?(jobs[id.sub(/-gate\z/, "")])),
            "#{wf}: #{id} is named for the job it gates"
      next
    end
    check !(id == "gate" || id.end_with?("-gate")), "#{wf}: #{id} is not named as a gate"
    if job.key?("uses")
      check !jobs.key?("#{id}-gate"), "#{wf}: #{id} only calls a reusable workflow, and has no gate"
      next
    end
    if (HOSTED[wf] || {}).key?(id)
      label = HOSTED[wf][id]
      check !jobs.key?("#{id}-gate"), "#{wf}: #{id} runs on GitHub's default #{label} runner and has no gate"
      check job["runs-on"] == label, "#{wf}: #{id} runs on GitHub's default #{label} runner (#{job["runs-on"].inspect})"
      check job.dig("env", "FLTH_ENGINE") == "qemu", "#{wf}: #{id} boots on the QEMU engine"
      check job.dig("env", "FLTH_GUEST_BOX") == "rpi", "#{wf}: #{id} boots the Pi box"
      check job.dig("env", "FLTH_ACCELERATOR") == "tcg", "#{wf}: #{id} uses TCG (hosted arm64 runners expose no KVM/HVF)"
      next
    end
    g = jobs["#{id}-gate"]
    unless g
      bad "#{wf}: #{id} has a #{id}-gate"
      next
    end
    check order.index("#{id}-gate") + 1 == order.index(id), "#{wf}: #{id}-gate sits just before #{id}"
    check (g.keys - %w[needs if runs-on timeout-minutes outputs steps]).empty?, "#{wf}: #{id}-gate has only the keys the gate accepts"
    check g["timeout-minutes"] == 1, "#{wf}: #{id}-gate has one minute"
    check g["outputs"] == { "runner" => OUTPUT }, "#{wf}: #{id}-gate outputs the pick as runner"
    steps = g["steps"] || []
    run = steps.size == 1 && steps[0].keys.sort == %w[id run] && steps[0]["id"] == "pick" ? steps[0]["run"].to_s : ""
    asked = run[/\Arunner-gate pick (.+)\z/, 1]
    check CLASSES.include?(asked) || (wf == "zfs-vm-disk-trial.yml" && id == "trial" && asked == DISK_BUILDER), "#{wf}: #{id}-gate's one step is `runner-gate pick <class>` (#{run.inspect})"
    check asked == expected[id], "#{wf}: #{id}-gate asks for #{expected[id].inspect} (#{asked.inspect})"
    check g.to_s !~ /secrets\.|github\.token|_TOKEN/, "#{wf}: #{id}-gate is handed no secret"
    check needs(g) + ["#{id}-gate"] == needs(job), "#{wf}: #{id} needs what #{id}-gate needs, then #{id}-gate"
    check g["if"] == job["if"], "#{wf}: #{id}-gate runs when #{id} would"
    answer = "needs.#{id}-gate.outputs.runner"
    covers_hosted_kvm = wf == "ci.yml" && id == "smoke-x86_64"
    if job["if"].to_s.include?("always()")
      check job["runs-on"] == "${{ #{answer} || '#{FALLBACK}' }}", "#{wf}: #{id} runs where its gate answered, or on #{FALLBACK}"
    elsif covers_hosted_kvm
      check job["runs-on"] == "${{ matrix.hosted && 'ubuntu-24.04' || #{answer} }}",
            "#{wf}: #{id} also proves the profile on GitHub-hosted KVM"
      legs = job.dig("strategy", "matrix", "include") || []
      check legs.select { |leg| leg["hosted"] }.map { |leg| leg["suite"] } == ["zfs-hosted"],
            "#{wf}: only the hosted ZFS smoke leg overrides the gate"
      check legs.select { |leg| leg["zfs"] }.map { |leg| leg["suite"] }.sort == %w[zfs-gated zfs-hosted],
            "#{wf}: the ZFS profile runs on both KVM paths"
      check job.dig("env", "FLTH_ENGINE") == "qemu",
            "#{wf}: #{id} boots every leg on the QEMU engine"
      check legs.none? { |leg| leg.key?("engine") },
            "#{wf}: no leg names an engine of its own"
    else
      check job["runs-on"] == "${{ #{answer} }}", "#{wf}: #{id} runs where its gate answered"
    end
    if job.key?("strategy")
      check !g.key?("strategy") && (covers_hosted_kvm || job["runs-on"].to_s !~ /matrix/),
            "#{wf}: #{id} uses one gate without a strategy"
    end
    body = (job["steps"] || []).map { |s| s["run"].to_s }.join("\n")
    # A job that boots its VM with software emulation needs no KVM.
    tcg = (job["env"] || {})["FLTH_ACCELERATOR"] == "tcg"
    check asked == "linux-x64-kvm", "#{wf}: #{id} boots a VM, so its gate asks for KVM" if body =~ KVM && !tcg
    check body !~ /accel=kvm/, "#{wf}: #{id} boots with TCG, so it asks for no KVM" if tcg
    ((TOOLS[wf] || {})[id] || []).each do |tool|
      ours = (job["steps"] || []).select { |s| s["if"].to_s.include?("runner.environment == 'self-hosted'") }
      check ours.any? { |s| s["run"].to_s =~ /apt-get install[^\n]*\b#{tool}\b/ }, "#{wf}: #{id} installs #{tool} on our runner"
    end
  end
  check (expected.keys - jobs.keys).empty?, "#{wf}: every job listed here exists (#{(expected.keys - jobs.keys).join(' ')})"
  check ((HOSTED[wf] || {}).keys - jobs.keys).empty?, "#{wf}: every hosted job listed here exists (#{((HOSTED[wf] || {}).keys - jobs.keys).join(' ')})"
end

# The draft switch (the rollout of rust-fs-ext4#723): a draft pull request
# takes no runner, and marking it ready for review starts its full pipeline.
# GitHub's default pull_request types leave out ready_for_review, so a draft
# turned ready would start nothing. Every job that could take a runner on its
# own (no needs, or a condition that overrides success()) is false for a draft
# and true on every other event, so push, merge_group and dispatch runs, and
# ci-ok, are unchanged. A workflow that runs only on close is left alone.
READY_PR = "github.event_name != 'pull_request' || !github.event.pull_request.draft"
files.each do |wf|
  doc = YAML.load(File.read(File.join(github, "workflows", wf)))
  on = doc.key?("on") ? doc["on"] : doc[true]
  pr = on.is_a?(Hash) ? (on.key?("pull_request") ? (on["pull_request"] || {}) : nil) :
       (Array(on).include?("pull_request") ? {} : nil)
  next if pr.nil?
  types = Array(pr["types"])
  next if !types.empty? && (types - %w[closed]).empty?
  check (%w[opened synchronize reopened ready_for_review] - types).empty?,
        "#{wf}: pull requests start it when opened, pushed, reopened and marked ready (#{types.inspect})"
  doc["jobs"].each do |id, job|
    cond = job["if"].to_s.strip
    next unless needs(job).empty? || cond.gsub(/\s/, "") =~ /always\(\)|cancelled\(\)|failure\(\)|success\(\)/
    check cond == READY_PR || cond.start_with?("(#{READY_PR}) && "), "#{wf}: #{id} takes no runner for a draft"
  end
end

guest_disks = YAML.load_file(File.join(github, "workflows", "guest-disks.yml"))
disks = guest_disks.dig("jobs", "publish", "strategy", "matrix", "disk")
check Array(disks).include?("debian-11-amd64"), "guest-disks.yml: the publisher builds debian-11-amd64"

ci = YAML.load_file(File.join(github, "workflows", "ci.yml"))
jobs = ci["jobs"]
%w[smoke-x86_64 layer-x86_64 smoke-tcg].each do |id|
  peak = jobs.fetch(id).fetch("steps").find { |step| step["run"].to_s.include?("flth_report_ci_job_memory") }
  check peak && peak["if"] == "always()" && peak.fetch("env", {}).fetch("FLTH_REQUIRE_JOB_PEAK", "").include?("runner.environment == 'self-hosted'"),
        "ci.yml: #{id} always reports measured job memory and enforces 4 GiB on runner pods"
end
judged = jobs.keys.reject { |id| %w[ci-ok ci-ok-gate].include?(id) || needs(jobs[id]).include?("ci-ok") || needs(jobs[id]).include?("ci-ok-gate") }
check (judged - needs(jobs["ci-ok"])).empty?, "ci-ok judges every job before it (#{(judged - needs(jobs['ci-ok'])).join(' ')})"
check jobs["ci-ok"]["if"] == "(#{READY_PR}) && always()", "ci-ok runs whatever became of the jobs before it, but not for a draft"
check File.read(File.join(github, "workflows", "ci.yml")) =~ /^  merge_group:$/, "ci.yml runs for the merge queue"
RUBY
}
results="$(gates_ruby 2>&1)"
while IFS="$(printf '\t')" read -r verdict what; do
    case "$verdict" in
        ok) ok "$what" ;;
        bad) bad "$what" ;;
        *) bad "ruby: $verdict $what" ;;
    esac
done <<<"$results"

if [ -e "$REPO/scripts/pick-ci-runner.sh" ]; then
    bad 'scripts/pick-ci-runner.sh is gone'
else
    ok 'scripts/pick-ci-runner.sh is gone'
fi

finish ci-gates
