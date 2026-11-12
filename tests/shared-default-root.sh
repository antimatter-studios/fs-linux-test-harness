#!/usr/bin/env bash
#
# shared-default-root.sh — every consumer uses the shared guest, and nobody has to
# say so (#220). With FLTH_SHARED_ROOT unset the guest sees the directory holding
# the consumer's MAIN checkout, found through git's common directory, so a worktree
# anywhere under that directory joins the guest its main checkout joins. An
# explicit FLTH_SHARED_ROOT still wins, and a tree outside the root is refused.
#
# The oracle for "main checkout" is git itself: the repositories and worktrees
# here are made by git, and the answer is compared with where git put them.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool git "install git" || finish shared-default-root
new_sandbox
make_stub_harness
VM="$STUB_HARNESS/scripts/vm.sh"
BOX="$(cd "$SANDBOX" && pwd -P)"
MACHINE="$FLTH_CACHE_DIR/machines/shared-debian-12"

git_quiet() { git -c user.name=t -c user.email=t@example.invalid "$@" >/dev/null 2>&1; }

# A main checkout under projects/, with a commit for a worktree to start from.
MAIN="$BOX/projects/consumer"
make_consumer "$MAIN" default-root
git_quiet init "$MAIN"
git_quiet -C "$MAIN" add -A
git_quiet -C "$MAIN" commit -m init
# A worktree where an agent puts one: in another directory under projects/.
WORKTREE="$BOX/projects/worktrees/consumer/w1"
git_quiet -C "$MAIN" worktree add "$WORKTREE" -b w1
check_eq "$([ -f "$WORKTREE/fs-linux-test-harness.toml" ] && echo made)" made "git made the worktree"

config_of() { (cd "$1" && "$VM" config 2>&1); }
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

# (a) FLTH_SHARED_ROOT unset: the shared machine, and the derived root.
out="$(config_of "$MAIN")"
check_eq "$(field "$out" machine)" "$MACHINE" "unset, a main checkout uses the shared machine, named for its guest"
check_eq "$(field "$out" shared.root)" "$BOX/projects" "and the guest sees the directory holding the checkout"
check_eq "$(field "$out" shared.root.from)" checkout "which config says was derived from the checkout"
check_eq "$(field "$out" shared.relative)" consumer "and where the tree is in it"
check_eq "$(field "$out" vm.memory)" 8G "with the shared machine's memory, not the consumer's"

# (b) A worktree resolves to its main checkout's root, not to its own parent.
out="$(config_of "$WORKTREE")"
check_eq "$(field "$out" machine)" "$MACHINE" "a worktree uses the same machine"
check_eq "$(field "$out" shared.root)" "$BOX/projects" "and the same root as its main checkout"
check_eq "$(field "$out" shared.relative)" worktrees/consumer/w1 "and its own tree inside it"

# A config in a subdirectory of a checkout: the checkout is what git finds.
mkdir -p "$MAIN/fixtures"
make_consumer "$MAIN/fixtures/inner" inner
out="$(config_of "$MAIN/fixtures/inner")"
check_eq "$(field "$out" shared.root)" "$BOX/projects" "a consumer inside a checkout's subdirectory has that checkout's root"

# A tree git does not track is its own main checkout.
make_consumer "$BOX/loose/consumer" loose
out="$(config_of "$BOX/loose/consumer")"
check_eq "$(field "$out" shared.root)" "$BOX/loose" "a tree git does not track: the directory holding it"
check_eq "$(field "$out" machine)" "$MACHINE" "on the same shared machine"

# An explicit FLTH_SHARED_ROOT overrides the derived one.
out="$(cd "$WORKTREE" && FLTH_SHARED_ROOT="$BOX" "$VM" config 2>&1)"
check_eq "$(field "$out" shared.root)" "$BOX" "an explicit FLTH_SHARED_ROOT overrides it"
check_eq "$(field "$out" shared.root.from)" FLTH_SHARED_ROOT "and config says so"
check_eq "$(field "$out" shared.relative)" projects/worktrees/consumer/w1 "and the tree is found inside it"

# A worktree outside its main checkout's root is refused, loudly, naming both.
OUTSIDE="$BOX/elsewhere/w2"
git_quiet -C "$MAIN" worktree add "$OUTSIDE" -b w2
out="$(config_of "$OUTSIDE")"
check_eq "$?" 1 "a worktree outside its main checkout's directory is refused"
check_contains "$out" "$OUTSIDE is not under the directory holding default-root's main checkout ($BOX/projects)" \
    "naming the tree and the root it is not under"
check_contains "$out" "set FLTH_SHARED_ROOT" "and saying what overrides it"
out="$(cd "$OUTSIDE" && FLTH_SHARED_ROOT="$BOX" "$VM" config 2>&1)"
check_eq "$?" 0 "and accepted with a root that holds it"
out="$(cd "$MAIN" && FLTH_SHARED_ROOT="$BOX/elsewhere" "$VM" config 2>&1)"
check_eq "$?" 1 "an explicit root that does not hold the tree is refused too"
check_contains "$out" "is not under FLTH_SHARED_ROOT" "naming the variable"

# Two worktrees of one consumer run on the one guest at once, each on its own tree.
# A private VM per consumer mounted one of them and refused the other (#112, #220).
# The stub engine runs the guest's side here, with the guest's /repo at guest-repo
# and `mount` logged, so the bind each run makes over /repo names its tree.
TOOLS="$FLTH_TEST_STUB/guest-tools"
GUEST_REPO="$FLTH_TEST_STUB/guest-repo"
mkdir -p "$GUEST_REPO/consumer" "$GUEST_REPO/worktrees/consumer/w1"
(cd "$MAIN" && "$VM" run true) >/dev/null 2>&1
check_eq "$?" 0 "the main checkout's call runs"
check_contains "$(cat "$TOOLS" 2>/dev/null)" "mount --bind $GUEST_REPO/consumer $GUEST_REPO" "on its own tree"
: > "$TOOLS"
(cd "$WORKTREE" && "$VM" run true) >/dev/null 2>"$SANDBOX/w1.err"
check_eq "$?" 0 "and the worktree's, on the guest already up, runs too"
check_contains "$(cat "$TOOLS" 2>/dev/null)" "mount --bind $GUEST_REPO/worktrees/consumer/w1 $GUEST_REPO" "on its own tree"
check_lacks "$(cat "$SANDBOX/w1.err")" "mounted at" "with no refusal naming another worktree"
check_eq "$(stub_calls | grep -c '^up' | tr -d ' ')" 1 "one boot served both"

# The same answer through the consumer-facing task.
if require_chore; then
    cat > "$WORKTREE/chores.yml" <<EOF
version: '3'
includes:
  vm:
    taskfile: $STUB_HARNESS/vm.chores.yml
EOF
    cp "$REPO/vm.chores.yml" "$STUB_HARNESS/vm.chores.yml"
    out="$(cd "$WORKTREE" && chore vm:config 2>&1)"
    check_eq "$(field "$out" machine)" "$MACHINE" "chore vm:config reports the shared machine"
    check_eq "$(field "$out" shared.root)" "$BOX/projects" "and the derived root"
else
    bad "chore vm:config could not be checked"
fi

finish shared-default-root
