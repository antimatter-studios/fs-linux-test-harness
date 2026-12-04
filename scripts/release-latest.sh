#!/usr/bin/env bash
# Advance the remote latest tag after the stable release has been published.
set -euo pipefail

die() { echo "latest: $*" >&2; exit 1; }
tag="${1:-}"
stable='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$tag" =~ $stable ]] || die 'expected a stable version tag, vMAJOR.MINOR.PATCH'
commit="$(git rev-parse --verify "refs/tags/$tag^{commit}" 2>/dev/null)" ||
    die "tag $tag does not point at a local commit"

latest_ref=refs/tags/latest

push_latest() {
    git push --force-with-lease="$latest_ref:$1" origin "$2"
}

recreate_latest() {
    # A fresh ref to the workflows already on main needs no workflow permission.
    # Preserve latest when the target would publish different workflows.
    git fetch --quiet --no-tags origin refs/heads/main || die "could not fetch main"
    local changes
    changes="$(git diff --name-only FETCH_HEAD "$commit" -- .github/workflows)" || die "could not compare release workflows to main"
    [ -z "$changes" ] || die 'release workflows differ from main. Latest was not deleted'

    push_latest "$1" ":$latest_ref" || return 1
    push_latest "" "$commit:$latest_ref" && return 0
    local current
    current="$(git ls-remote --refs origin "$latest_ref")" || die "could not check latest after deletion"
    [ -n "$current" ] || die 'latest is absent after deletion. Rerun the release workflow to recreate it'
    return 1
}

# Use the remote snapshot for both the version comparison and the push lease.
# Git sorts the stable tags by numeric version. Peel annotated tags, and when
# several stable tags name the current commit, use the highest one.
previous_lease=
for attempt in 1 2 3; do
    refs="$(git ls-remote --tags --sort=-version:refname origin)"
    decision="$(awk -v stable="$stable" -v candidate="$tag" -v commit="$commit" '
        {
            name = substr($2, length("refs/tags/") + 1)
            if (sub(/\^\{\}$/, "", name)) {
                peeled[name] = $1
            } else {
                raw[name] = $1
                if (name ~ stable) version[++count] = name
            }
        }
        function target(name) { return name in peeled ? peeled[name] : raw[name] }
        END {
            if (target(candidate) != commit) {
                print "mismatch"
                exit
            }
            if (!("latest" in raw)) {
                print "move"
                exit
            }
            for (i = 1; i <= count; i++) {
                if (version[i] == candidate) candidate_rank = i
                if (!current_rank && target(version[i]) == target("latest")) current_rank = i
            }
            if (!current_rank) print "unknown"
            else if (candidate_rank > current_rank) print "older", version[current_rank]
            else if (commit == target("latest")) print "same"
            else print "move", raw["latest"]
        }
    ' <<<"$refs")"
    read -r action detail <<<"$decision"
    case "$action" in
        mismatch) die "remote tag $tag does not match the local release commit" ;;
        unknown) die 'remote latest does not point at a stable version tag' ;;
        older) echo "latest: keeping $detail because $tag is older"; exit 0 ;;
        same) echo "latest: already points at $tag"; exit 0 ;;
    esac

    if [ "$attempt" != 1 ] && [ "$detail" = "$previous_lease" ]; then
        die "could not push latest for $tag"
    fi
    if output="$(push_latest "$detail" "$commit:$latest_ref" 2>&1)"; then
        printf '%s\n' "$output"
        echo "latest: moved to $tag ($commit)"
        exit 0
    fi
    printf '%s\n' "$output"
    if [ -n "$detail" ] && [[ "$output" == *'without `workflows` permission'* ]] && recreate_latest "$detail"; then
        echo "latest: moved to $tag ($commit)"
        exit 0
    fi
    previous_lease="$detail"
done
die "could not push latest for $tag after three attempts"
