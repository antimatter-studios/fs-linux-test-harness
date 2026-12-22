#!/usr/bin/env bash
#
# run-pipeline-gate.sh — a draft runs CI only with the label
# `run-pipeline:true`, and its ci-ok fails without it (#438).
#
# In every workflow an open pull request starts, one job, `run-pipeline`,
# decides whether the run does the work, and every other job follows its
# answer. GitHub counts a skipped required check as passing, so ci-ok is never
# skipped: it runs on a draft that was held back, and fails.
#
# The workflows are read as data, and the decide step is run for each event,
# so it is judged by what it answers. scripts/ci-ok.sh's half, the verdict, is
# in tests/ci-ok.sh; the shape of the jobs' runner gates is in
# tests/ci-gates.sh.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool ruby 'install ruby / brew install ruby' || { finish run-pipeline-gate; exit 1; }

new_sandbox
sb="$SANDBOX"

# The Ruby is a here-document in a function, not inside "$( )": see
# tests/ci-gates.sh. It prints one "ok"/"bad" line per check, and writes each
# workflow's decide step to <sandbox>/<workflow>.decide.
gate_ruby() {
LC_ALL=C LANG=C ruby -E UTF-8:UTF-8 -ryaml - "$REPO/.github/workflows" "$sb" <<'RUBY'
dir, out = ARGV
LABEL = "run-pipeline:true"
RUN = "needs.run-pipeline.outputs.run == 'true'"
TYPES = %w[opened synchronize reopened ready_for_review converted_to_draft labeled unlabeled]
# What the decide step reads, and nothing else: the event, the draft flag and
# the label. The cases below hand it values under these names.
ENVIRONMENT = {
  "EVENT" => "${{ github.event_name }}",
  "DRAFT" => "${{ github.event.pull_request.draft }}",
  "LABELLED" => "${{ contains(github.event.pull_request.labels.*.name, '#{LABEL}') }}",
}

def check(cond, msg) puts "#{cond ? 'ok' : 'bad'}\t#{msg}" end
def needs(job) Array(job["needs"]) end

gated = []
Dir[File.join(dir, "*.yml")].sort.each do |path|
  wf = File.basename(path)
  doc = YAML.load(File.read(path))
  on = doc.key?("on") ? doc["on"] : doc[true]
  starts = on.is_a?(Hash) ? on.key?("pull_request") : Array(on).include?("pull_request")
  next unless starts
  types = Array(((on.is_a?(Hash) && on["pull_request"]) || {})["types"])
  # A workflow that runs only once a pull request is closed has no draft.
  next if types == %w[closed]
  gated << wf
  jobs = doc["jobs"]
  check (TYPES - types).empty?, "#{wf}: a push, a label and a change of draft state each start it (missing: #{(TYPES - types).join(' ')})"

  gate = jobs["run-pipeline"]
  check !gate.nil?, "#{wf}: one job, run-pipeline, decides whether the run does the work"
  gate ||= {}
  check !gate.empty? && !gate.key?("if") && needs(gate).empty?, "#{wf}: run-pipeline runs on every event, whatever else happens"
  check gate["runs-on"] == "ubuntu-latest", "#{wf}: run-pipeline takes none of our runners"
  steps = gate["steps"] || []
  decide = steps.size == 1 && steps[0]["id"] == "decide" ? steps[0] : {}
  check gate["outputs"] == { "run" => "${{ steps.decide.outputs.run }}" }, "#{wf}: run-pipeline outputs its decide step's answer"
  check decide["env"] == ENVIRONMENT, "#{wf}: the decide step reads the event, the draft flag and the #{LABEL} label"
  File.write(File.join(out, "#{wf}.decide"), decide["run"].to_s)

  jobs.each do |id, job|
    next if id == "run-pipeline"
    cond = job["if"].to_s.strip
    check cond !~ /pull_request/, "#{wf}: #{id} leaves the draft decision to run-pipeline"
    next if id == "ci-ok"
    # A job whose needs were skipped is skipped with them, so the answer has
    # to be read by each job that waits for no other, and by each whose
    # condition overrides that.
    overrides = cond =~ /\b(always|cancelled|failure|success)\s*\(/
    next unless (needs(job) - ["run-pipeline"]).empty? || overrides
    check needs(job).include?("run-pipeline") && (cond == RUN || cond.start_with?("(#{RUN}) && ")),
          "#{wf}: #{id} runs only when run-pipeline said so"
  end
end
check gated == %w[ci.yml macos-host.yml], "the workflows an open pull request starts are ci.yml and macos-host.yml (#{gated.join(' ')})"

ok = YAML.load(File.read(File.join(dir, "ci.yml")))["jobs"]["ci-ok"]
check ok["if"] == "always()", "ci-ok runs whatever happened, so it is never skipped (#{ok['if'].inspect})"
check needs(ok).include?("run-pipeline"), "ci-ok needs run-pipeline"
verdict = ok["steps"].find { |step| step["run"].to_s.include?("scripts/ci-ok.sh") } || {}
check (verdict["env"] || {})["RUN"] == "${{ needs.run-pipeline.outputs.run }}", "ci-ok hands run-pipeline's answer to scripts/ci-ok.sh"
RUBY
}
results="$(gate_ruby 2>&1)"
while IFS="$(printf '\t')" read -r verdict what; do
    case "$verdict" in
        ok) ok "$what" ;;
        bad) bad "$what" ;;
        *) bad "ruby: $verdict $what" ;;
    esac
done <<<"$results"

# decided <workflow> <event> <draft> <labelled> — what its decide step answers.
# On an event that is no pull request, GitHub hands it an empty draft flag.
decided() {
    : >"$sb/output"
    EVENT="$2" DRAFT="$3" LABELLED="$4" GITHUB_OUTPUT="$sb/output" GITHUB_STEP_SUMMARY="$sb/summary" \
        bash -e "$sb/$1.decide" >/dev/null 2>&1 || { echo "the step failed"; return; }
    cat "$sb/output"
}
for wf in ci.yml macos-host.yml; do
    check_eq "$(decided "$wf" pull_request true false)" run=false "$wf: a draft without the label is held back"
    check_eq "$(decided "$wf" pull_request true true)" run=true "$wf: a draft with the label runs"
    check_eq "$(decided "$wf" pull_request false false)" run=true "$wf: a ready pull request runs"
    check_eq "$(decided "$wf" pull_request false true)" run=true "$wf: a ready pull request that kept the label runs"
    for event in merge_group push workflow_dispatch; do
        check_eq "$(decided "$wf" "$event" '' false)" run=true "$wf: a $event run is never held back"
    done
done

finish run-pipeline-gate
