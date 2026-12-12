#!/usr/bin/env bash
# release-tag-tree.sh — every release tag names this repository's own tree.
#
#   scripts/release-tag-tree.sh            check every v* tag from v0.13.2 on
#   scripts/release-tag-tree.sh TAG...     check only these tags
#
# FLTH_RELEASE_TAGS_FROM sets that floor (default v0.13.2, the first version
# after v0.13.1, the last good tag before the bad ones; issue #365). Older
# tags are history: v0.12.1 is also another project's tree, and the issue
# leaves it out.
#
# A tag passes when its commit has scripts/vm.sh (the file every consumer
# drives this harness through), any README.md opens with this project's
# heading, and any Cargo.toml names this project. v0.12.1 and v0.14.0-2 were
# pushed over another repository's commits (issue #365): a consumer that took
# the newest tag got that project's tree and failed at its first vm.sh call. A tag that
# fails is reported with the project its tree belongs to, when the tree says.
#
# Exit 0 when every tag passes, 1 when any fails, 2 on a usage error.
set -uo pipefail

PROJECT=fs-linux-test-harness

die() { echo "release-tag-tree: $*" >&2; exit 2; }
git rev-parse --git-dir >/dev/null 2>&1 || die 'not inside a git repository'

if [ "$#" -gt 0 ]; then
    tags=("$@")
else
    from="${FLTH_RELEASE_TAGS_FROM:-v0.13.2}"
    tags=()
    while IFS= read -r t; do
        # At or above the floor: the floor sorts first (or equal) beside it.
        [ "$(printf '%s\n%s\n' "${from#v}" "${t#v}" | sort -V | head -1)" = "${from#v}" ] &&
            tags+=("$t")
    done < <(git tag -l 'v*' --sort=v:refname)
    [ "${#tags[@]}" -gt 0 ] || die "no v* tags from $from on to check"
fi

# The project a tree says it is, from its Cargo.toml or README heading.
tree_owner() {
    local commit="$1" name
    name="$(git show "$commit:Cargo.toml" 2>/dev/null |
        sed -n 's/^name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
    [ -n "$name" ] || name="$(git show "$commit:README.md" 2>/dev/null |
        sed -n 's/^#[[:space:]]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' | head -1)"
    printf '%s' "${name:-an unknown project}"
}

failed=0
for tag in "${tags[@]}"; do
    commit="$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}")" ||
        { echo "FAIL  $tag: no such tag"; failed=1; continue; }
    short="$(git rev-parse --short "$commit")"
    why=()
    git cat-file -e "$commit:scripts/vm.sh" 2>/dev/null || why+=('no scripts/vm.sh')
    if git cat-file -e "$commit:Cargo.toml" 2>/dev/null; then
        name="$(git show "$commit:Cargo.toml" |
            sed -n 's/^name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
        [ "$name" = "$PROJECT" ] || why+=("Cargo.toml names ${name:-no package}")
    fi
    if git cat-file -e "$commit:README.md" 2>/dev/null; then
        heading="$(git show "$commit:README.md" | sed -n '/^#/{p;q;}')"
        [ "$heading" = "# $PROJECT" ] || why+=("README.md opens with '${heading:-no heading}'")
    fi
    if [ "${#why[@]}" -eq 0 ]; then
        echo "ok    $tag ($short) is $PROJECT's tree"
    else
        reasons="$(printf '%s; ' "${why[@]}")"
        echo "FAIL  $tag ($short) is $(tree_owner "$commit")'s tree, not $PROJECT's: ${reasons%; }"
        failed=1
    fi
done
exit "$failed"
