#!/usr/bin/env bash
#
# ci-ok.sh — the verdict of ci-ok, the single required check (ci.yml).
#
# Green only when every job it needs succeeded; a skipped job is accepted
# when, and only when, the change is documentation alone (CODE=false).
#
# A draft pull request without the label run-pipeline:true runs no pipeline
# (#438). That fails here, whatever the jobs say: GitHub counts a skipped
# required check as passing, so ci-ok is never skipped.
#
# A job that GitHub cancelled before any runner took it has no step and no
# runner (`steps: []`, `runner_name: ""` on the jobs API), and `needs` reports
# it only as "cancelled", the same word as a job a person or a newer push
# stopped. Three macOS jobs were cancelled that way after ~40 minutes queued
# on 2026-12-09, and one ejected a pull request from the merge queue (#369).
# So this reads the run's jobs too, and names each job that was cancelled
# before a runner was assigned, with its labels and how long it waited. It
# still fails: a job that never ran proved nothing.
#
# Reads:
#   NEEDS              toJSON(needs) of the ci-ok job
#   CODE               needs.changes.outputs.code ("false": docs only)
#   RUN                needs.run-pipeline.outputs.run; anything but "true"
#                      means the pipeline did not run
#   CI_OK_JOBS_FILE    the run attempt's jobs, as the jobs API answers them
#                      (tests); otherwise they are fetched with GITHUB_TOKEN
#                      from GITHUB_API_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID
#                      and GITHUB_RUN_ATTEMPT.
set -euo pipefail

: "${NEEDS:?NEEDS is toJSON(needs) of the ci-ok job}"
CODE="${CODE:-}"

if [ "${RUN:-}" != true ]; then
    echo "::error::the pipeline did not run (a draft without the run-pipeline:true label); add the label to run it, or mark the pull request ready for review"
    exit 1
fi

echo "$NEEDS" | jq -r 'to_entries[] | "\(.key): \(.value.result)"'
echo "code changed: $CODE"
bad="$(echo "$NEEDS" | jq -r --arg code "$CODE" '[to_entries[] | select(.value.result != "success" and ($code != "false" or .value.result != "skipped")) | .key] | join(", ")')"
if [ -z "$bad" ]; then
    echo "all required jobs succeeded"
    exit 0
fi

cancelled="$(echo "$NEEDS" | jq -r '[to_entries[] | select(.value.result == "cancelled")] | length')"

# fetch_jobs — print the attempt's jobs as one JSON array, or fail.
fetch_jobs() {
    if [ -n "${CI_OK_JOBS_FILE:-}" ]; then
        jq -c '.jobs // []' "$CI_OK_JOBS_FILE"
        return
    fi
    [ -n "${GITHUB_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ] || return 1
    local url page=1 all='[]' got
    url="${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs"
    while :; do
        got="$(curl -fsS --max-time 30 -H "Authorization: Bearer $GITHUB_TOKEN" \
            -H 'Accept: application/vnd.github+json' "$url?per_page=100&page=$page")" || return 1
        all="$(jq -c --argjson all "$all" '$all + (.jobs // [])' <<<"$got")"
        [ "$(jq '.jobs // [] | length' <<<"$got")" -lt 100 ] && break
        page=$((page + 1))
    done
    echo "$all"
}

if [ "$cancelled" -gt 0 ]; then
    if jobs="$(fetch_jobs)"; then
        # A cancelled job that no runner ever took: no step, no runner.
        echo "$jobs" | jq -r '
            def mins(a; b): if a and b then (((b | fromdateiso8601) - (a | fromdateiso8601)) / 60 | floor | tostring) + " min" else "unknown time" end;
            .[] | select(.conclusion == "cancelled" and ((.steps // []) | length) == 0 and ((.runner_name // "") == ""))
            | "::error::cancelled before a runner was assigned: \(.name) (job \(.id), labels \((.labels // []) | join(",")), queued \(mins(.created_at; .completed_at)); steps: [], runner_name: \"\")"'
    else
        echo "::warning::could not read this run's jobs, so it cannot say whether a cancelled job ever had a runner"
    fi
fi

echo "::error::not green: $bad (failed, cancelled or skipped)"
exit 1
