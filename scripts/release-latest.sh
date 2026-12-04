#!/usr/bin/env bash
# Advance the remote latest tag after the stable release has been published.
set -euo pipefail

die() { echo "latest: $*" >&2; exit 1; }
tag="${1:-}"
stable='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$tag" =~ $stable ]] || die 'expected a stable version tag, vMAJOR.MINOR.PATCH'
commit="$(git rev-parse --verify "refs/tags/$tag^{commit}" 2>/dev/null)" ||
    die "tag $tag does not point at a local commit"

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
    if git push --force-with-lease="refs/tags/latest:$detail" origin "$commit:refs/tags/latest"; then
        echo "latest: moved to $tag ($commit)"
        exit 0
    fi
    previous_lease="$detail"
done
die "could not push latest for $tag after three attempts"
