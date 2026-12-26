#!/usr/bin/env bash
#
# ci-ok.sh — the verdict of the required check, scripts/ci-ok.sh (#369).
#
# A job cancelled before any runner took it (no step, no runner) is named as
# such, with its labels and its wait, and ci-ok still fails. A job stopped
# while it ran, and every other verdict, reads as before.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool jq 'apt-get install jq / brew install jq' || { finish ci-ok; exit 1; }

new_sandbox
sb="$SANDBOX"

# verdict <needs-json> <code> [jobs-file] [run] — prints the output, then
# "status=N". run is run-pipeline's answer, true unless given.
verdict() {
    local out st
    out="$(NEEDS="$1" CODE="$2" CI_OK_JOBS_FILE="${3:-}" RUN="${4-true}" GITHUB_TOKEN='' bash "$REPO/scripts/ci-ok.sh" 2>&1)"
    st=$?
    printf '%s\nstatus=%s\n' "$out" "$st"
}

green='{"unit-linux":{"result":"success"},"unit-macos":{"result":"success"}}'
out="$(verdict "$green" true)"
check_contains "$out" "status=0" "every job succeeded: ci-ok passes"
check_contains "$out" "all required jobs succeeded" "a green run says so"

docs='{"unit-linux":{"result":"success"},"smoke-x86_64":{"result":"skipped"}}'
check_contains "$(verdict "$docs" false)" "status=0" "a skip passes for a change to documentation alone"
out="$(verdict "$docs" true)"
check_contains "$out" "status=1" "a skip fails for a change to code"
check_contains "$out" "not green: smoke-x86_64" "the skipped job is named"

# A draft without the label run-pipeline:true is held back (#438): every job
# skips, no job says whether code changed, and ci-ok fails, because GitHub
# counts a skipped required check as passing.
held='{"run-pipeline":{"result":"success"},"changes":{"result":"skipped"},"unit-linux":{"result":"skipped"}}'
out="$(verdict "$held" '' '' false)"
check_contains "$out" "status=1" "a draft that was held back fails ci-ok"
check_contains "$out" "run-pipeline:true" "and it names the label that runs the pipeline"
check_contains "$(verdict "$held" false '' false)" "status=1" "a held-back draft fails even when its change is documentation alone"
check_contains "$(verdict "$green" true '' false)" "status=1" "a run that was held back fails whatever its jobs say"
check_contains "$(verdict "$green" true '' '')" "status=1" "no answer from run-pipeline fails, and is never read as a run"

# The shape of job 148612098558 (run 48390212945): unit-macos queued on
# macos-15 and cancelled 45 minutes later, with no runner and no step.
cancelled='{"unit-linux":{"result":"success"},"unit-macos":{"result":"cancelled"}}'
cat >"$sb/no-runner.json" <<'JSON'
{"total_count": 2, "jobs": [
 {"id": 148612098001, "name": "unit (VM-free, Linux x86_64)", "conclusion": "success",
  "runner_name": "vps-linux-x64-runner-a", "labels": ["vps-linux-x64"],
  "created_at": "2026-12-09T19:49:00Z", "completed_at": "2026-12-09T20:05:00Z", "steps": [{"name": "Set up job"}]},
 {"id": 148612098558, "name": "unit (VM-free, macOS arm64)", "conclusion": "cancelled",
  "runner_name": "", "labels": ["macos-15"],
  "created_at": "2026-12-09T19:49:00Z", "completed_at": "2026-12-09T20:34:20Z", "steps": []}
]}
JSON
out="$(verdict "$cancelled" true "$sb/no-runner.json")"
check_contains "$out" "status=1" "a job cancelled before a runner was assigned still fails ci-ok"
check_contains "$out" "::error::cancelled before a runner was assigned: unit (VM-free, macOS arm64)" "it is named as cancelled before a runner was assigned"
check_contains "$out" "job 148612098558, labels macos-15, queued 45 min" "with its id, the label it waited for and how long"
check_contains "$out" 'steps: [], runner_name: ""' "and the evidence the jobs API gave"
check_contains "$out" "not green: unit-macos" "the verdict line still names the job"
check_lacks "$out" "Linux x86_64)" "a job that ran is not named"

# A job stopped while it ran (a runner, a step) is not called unassigned.
cat >"$sb/ran.json" <<'JSON'
{"jobs": [
 {"id": 7, "name": "unit (VM-free, macOS arm64)", "conclusion": "cancelled",
  "runner_name": "GitHub Actions 1", "labels": ["macos-15"],
  "created_at": "2026-12-09T19:49:00Z", "completed_at": "2026-12-09T20:00:00Z", "steps": [{"name": "Set up job"}]}
]}
JSON
out="$(verdict "$cancelled" true "$sb/ran.json")"
check_contains "$out" "status=1" "a job cancelled while it ran fails ci-ok"
check_lacks "$out" "before a runner was assigned" "and is not named as never assigned"

# Without the run's jobs, ci-ok says it could not tell, and still fails.
out="$(verdict "$cancelled" true)"
check_contains "$out" "status=1" "a cancelled job fails ci-ok when the jobs cannot be read"
check_contains "$out" "could not read this run's jobs" "and it says what it could not tell"

# The workflow runs this script, with the permission to read the run's jobs.
wf="$(cat "$REPO/.github/workflows/ci.yml")"
check_contains "$wf" "run: bash scripts/ci-ok.sh" "ci.yml's ci-ok runs scripts/ci-ok.sh"
check_contains "$wf" "      actions: read" "ci.yml grants ci-ok actions: read for the jobs API"

finish ci-ok
