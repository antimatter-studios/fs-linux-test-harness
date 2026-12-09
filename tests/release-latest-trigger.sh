#!/usr/bin/env bash
#
# release-latest-trigger.sh — a version tag push advances `latest`.
#
# Every consumer follows `latest` (LINUX_HARNESS_REF, the drivers'
# install-virtiofsd@latest), so the tag is how it learns a newer harness
# exists without an upgrade pull request. tests/release-latest.sh proves
# scripts/release-latest.sh picks the right version; this proves CI runs it
# on a tag at all, and to the pushed tag's commit. A trigger dropped from
# ci.yml, or a release job that stopped naming the pushed tag, would leave
# every consumer on the release it already has with nothing failing -- the
# silent pin the tag exists to avoid.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CI="$REPO/.github/workflows/ci.yml"

# The top-level `on:` block, with its indentation removed.
on_block="$(awk '/^on:/{f=1;next} f&&/^[^ ]/{exit} f{sub(/^[ \t]+/,""); print}' "$CI")"
check_contains "$on_block" "tags: ['v*']" "a version tag push runs ci.yml"

# The release job, from its key to the next job.
job_block="$(awk '/^  release:$/{f=1;next} f&&/^  [A-Za-z]/ {exit} f{print}' "$CI")"
check_contains "$job_block" "startsWith(github.ref, 'refs/tags/v')" \
    "release runs on a version tag, and never on a branch push"
check_contains "$job_block" 'RELEASE_TAG: ${{ inputs.latest_release || github.ref_name }}' \
    "release advances latest to the pushed tag's commit"
check_contains "$job_block" 'scripts/release-latest.sh "$RELEASE_TAG"' \
    "release calls the one script that moves latest"
check_contains "$job_block" "contents: write" "release can push the tag"
check_contains "$job_block" "group: update-latest-tag" "two releases never move latest at once"

finish release-latest-trigger
