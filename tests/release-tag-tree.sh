#!/usr/bin/env bash
# Every release tag names this repository's tree (#365). A stand-in repository
# with tags over this project's tree and over another project's tree proves
# the guard both ways, on any host, without the real tags.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
GUARD="$REPO/scripts/release-tag-tree.sh"
if [ ! -x "$GUARD" ]; then
    bad "scripts/release-tag-tree.sh exists and is executable"
    finish release-tag-tree
    exit 1
fi

TREE="$SANDBOX/repo"
mkdir -p "$TREE"
git -C "$TREE" init -q
git -C "$TREE" config user.name 'Tag test'
git -C "$TREE" config user.email 'tag-test@example.invalid'
commit() { git -C "$TREE" add -A . && git -C "$TREE" commit -qm "$1"; }
run_guard() { (cd "$TREE" && "$GUARD" "$@") > "$SANDBOX/out" 2>&1; RESULT=$?; OUT="$(cat "$SANDBOX/out")"; }

# This project's tree: scripts/vm.sh and its README.
mkdir -p "$TREE/scripts"
printf '#!/bin/sh\n' > "$TREE/scripts/vm.sh"
printf '# fs-linux-test-harness\n\nA harness.\n' > "$TREE/README.md"
commit 'harness tree'
git -C "$TREE" tag v1.0.0
git -C "$TREE" tag -a -m 'annotated' v1.0.1

run_guard
check_eq "$RESULT" 0 "this project's trees pass"
check_contains "$OUT" "ok    v1.0.0" "a lightweight tag is checked"
check_contains "$OUT" "ok    v1.0.1" "an annotated tag is checked through to its commit"

# This project with a Cargo.toml of its own name still passes.
printf '[package]\nname = "fs-linux-test-harness"\n' > "$TREE/Cargo.toml"
commit 'harness with a manifest'
git -C "$TREE" tag v1.1.0
run_guard v1.1.0
check_eq "$RESULT" 0 "a Cargo.toml naming this project passes"

# Another project's tree, as v0.14.x were: rust-fs-xfs's Cargo.toml and README.
home="$(git -C "$TREE" symbolic-ref --short HEAD)"
git -C "$TREE" checkout -q --orphan other
git -C "$TREE" rm -q -r -f .
printf '[package]\nname = "rust-fs-xfs"\nversion = "0.1.0"\n' > "$TREE/Cargo.toml"
printf '# rust-fs-xfs\n' > "$TREE/README.md"
commit 'another project'
git -C "$TREE" tag -a -m 'wrong tree' v1.2.0
git -C "$TREE" checkout -q "$home"

run_guard
check_eq "$RESULT" 1 "a tag over another project's tree fails the check"
check_contains "$OUT" "FAIL  v1.2.0" "the failing tag is named"
check_contains "$OUT" "is rust-fs-xfs's tree" "the failure names the project the tree belongs to"
check_contains "$OUT" "no scripts/vm.sh" "the missing vm.sh is reported"
check_contains "$OUT" "Cargo.toml names rust-fs-xfs" "the wrong package name is reported"
check_contains "$OUT" "ok    v1.1.0" "the good tags are still reported as good"

run_guard v1.0.0 v1.1.0
check_eq "$RESULT" 0 "naming only good tags passes"
run_guard v1.2.0
check_eq "$RESULT" 1 "naming the bad tag fails"

# A tree with vm.sh but a foreign README or manifest is still refused.
git -C "$TREE" checkout -q -b mixed v1.1.0
printf '[package]\nname = "rust-fs-xfs"\n' > "$TREE/Cargo.toml"
commit 'foreign manifest'
git -C "$TREE" tag v1.3.0
run_guard v1.3.0
check_eq "$RESULT" 1 "a Cargo.toml naming another project fails even with vm.sh"
git -C "$TREE" checkout -q v1.0.0
git -C "$TREE" checkout -q -b readme
printf '# rust-fs-xfs\n' > "$TREE/README.md"
commit 'foreign readme'
git -C "$TREE" tag v1.4.0
run_guard v1.4.0
check_eq "$RESULT" 1 "a README of another project fails even with vm.sh"

# Only tags from the floor on are checked by default; an older bad tag is
# history (v0.12.1 is left alone by #365) unless it is named.
git -C "$TREE" tag v0.1.0 other
run_guard v0.1.0
check_eq "$RESULT" 1 "an old bad tag fails when named"
FLTH_RELEASE_TAGS_FROM=v1.0.0 run_guard v1.0.0 v1.1.0
check_eq "$RESULT" 0 "named tags are checked whatever the floor"
(cd "$TREE" && git tag -d v1.2.0 v1.3.0 v1.4.0 >/dev/null && FLTH_RELEASE_TAGS_FROM=v1.0.0 "$GUARD") > "$SANDBOX/out" 2>&1
RESULT=$?; OUT="$(cat "$SANDBOX/out")"
check_eq "$RESULT" 0 "a bad tag below the floor is not checked by default"
check_lacks "$OUT" "v0.1.0" "the tag below the floor is not listed"
check_contains "$OUT" "ok    v1.0.0" "the floor itself is checked"
(cd "$TREE" && FLTH_RELEASE_TAGS_FROM=v0.1.0 "$GUARD") > "$SANDBOX/out" 2>&1
check_eq "$?" 1 "lowering the floor brings the old bad tag back in"
(cd "$TREE" && FLTH_RELEASE_TAGS_FROM=v5.0.0 "$GUARD") > "$SANDBOX/out" 2>&1
check_eq "$?" 2 "a floor above every tag is a usage error, not a pass"

run_guard v9.9.9
check_eq "$RESULT" 1 "a missing tag fails by name"
check_contains "$OUT" "v9.9.9: no such tag" "the missing tag is named"

EMPTY="$SANDBOX/empty"
git init -q "$EMPTY"
(cd "$EMPTY" && "$GUARD") > "$SANDBOX/out" 2>&1
check_eq "$?" 2 "a repository with no v* tags is a usage error, not a pass"

finish release-tag-tree
