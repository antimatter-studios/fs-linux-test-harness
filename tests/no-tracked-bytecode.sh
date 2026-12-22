#!/usr/bin/env bash
#
# no-tracked-bytecode.sh — no compiled Python file is in the repository, and
# git ignores the ones a run writes.
#
# A compiled file goes stale with the next edit of its source, and a run under
# the same Python can rewrite it, which dirties the checkout (#443).
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# A listing that could not be read would hold no compiled file either.
tracked="$(git -C "$REPO" ls-files)"
check_eq "$?" 0 "git lists the tracked files"
check_contains "$tracked" "scripts/published-disk.py" "and the listing holds the sources"
check_eq "$(printf '%s\n' "$tracked" | grep -E '(^|/)__pycache__/|\.py[co]$')" "" \
    "no compiled Python file is tracked"

# The repository's own .gitignore, not one this host's user keeps.
check_eq "$(grep -cFx '__pycache__/' "$REPO/.gitignore")" 1 ".gitignore lists __pycache__/"

finish no-tracked-bytecode
