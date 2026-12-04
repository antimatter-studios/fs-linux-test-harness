#!/usr/bin/env bash
#
# generic.sh — the contract, checked: the harness contains nothing
# filesystem-specific, and the pieces that must agree do.
#
# Filesystem knowledge belongs to the consumer. The only places in this
# repository allowed to name a filesystem or its tools are the consumer
# fixtures (tests/smoke-consumer, examples/), the tests, and the prose.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PATHS="scripts vagrant vm.chores.yml chores.yml"
FS_WORDS='xfs|btrfs|ext[234]|e2fs|mkfs|mke2fs|fsck|ntfs|erofs|squashfs|zfs|f2fs|exfat|vfat|debugfs|dumpe2fs|fsstress|fstests'
# shellcheck disable=SC2086  # the path list splits into words
hits="$(cd "$REPO" && grep -rniE "(^|[^a-z0-9])($FS_WORDS)([^a-z0-9]|$)" $PATHS 2>/dev/null)"
check_eq "$hits" "" "scripts/, vagrant/ and the chore files name no filesystem or its tooling"

# A LANGUAGE IS AS SPECIFIC AS A FILESYSTEM. `guest-test` runs a
# consumer's suite inside the guest, and the temptation is to teach the
# harness how that consumer builds — a toolchain to install, a build
# directory to set, a package manager to call. It knows none of it: the
# consumer's [setup] script prepares the guest and [test] guest_command
# says what to run.
#
# Ruby's own words are not on the list: Vagrant is written in it, and
# host-tools.sh has to talk about the bundler a Vagrant-from-source
# install uses. That is the ENGINE's language, not a consumer's.
TOOLCHAIN_WORDS='cargo|rustup|rustc|crates\.io|npm|yarn|pnpm|node_modules|pip|pipenv|poetry|virtualenv|gradle|maven|dotnet|golang|go\.mod|composer|meson|cmake'
# shellcheck disable=SC2086
# The harness exports a generic build limit and maps it to Cargo's conventional
# variable for consumers that use Cargo, without invoking a build tool. A host's
# value of that variable is still read, below FLTH_BUILD_JOBS.
hits="$(cd "$REPO" && grep -rniE "(^|[^a-z0-9])($TOOLCHAIN_WORDS)([^a-z0-9]|$)" $PATHS 2>/dev/null |
    grep -vE '^scripts/(vm.sh|lib/profile.sh):[0-9]+:export CARGO_BUILD_JOBS=\$CFG_vm_build_jobs$|^scripts/lib/config.sh:[0-9]+:    CFG_vm_build_jobs="\$\{FLTH_BUILD_JOBS:-\$\{CARGO_BUILD_JOBS:-\$CFG_vm_build_jobs\}\}"$')"
check_eq "$hits" "" "and no language, toolchain or package manager either"

hits="$(cd "$REPO" && grep -rnE 'apt-get|apt |dnf |yum |apk ' vagrant 2>/dev/null)"
check_eq "$hits" "" "the VM definition installs no packages in the guest"

marker_common="$(sed -n 's/^FLTH_GUEST_HOLD_MARKER="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
marker_guest="$(sed -n 's/^HOLD=\(.*\)$/\1/p' "$REPO/vagrant/guest/deadline.sh")"
check_eq "$marker_guest" "$marker_common" "vm.sh hold and the guest deadline agree on the hold marker"
check_eq "$(grep -c "$marker_common" "$REPO/tests/stubs/engine.sh" | tr -d ' ')" 1 "and the stub engine redirects that same marker"

stamp="$(grep -o '/var/lib/fs-linux-test-harness' "$REPO/scripts/vm.sh" | head -1)"
check_eq "$(grep -c "$stamp" "$REPO/tests/stubs/engine.sh" | tr -d ' ')" 1 "the stub engine redirects the guest setup stamp vm.sh writes"

share_guest="$(sed -n 's/^FLTH_SHARE_GUEST="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
check_eq "$(grep -c "mount --bind \"/repo/\$share\" $share_guest\$" "$REPO/scripts/lib/guest-run.sh" | tr -d ' ')" 1 \
    "a run mounts its share where vm.sh says it is"

repo_guest="$(sed -n 's/^FLTH_REPO_GUEST="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
check_eq "$(grep -c "mount -t virtiofs \"\$tag\" $repo_guest 2" "$REPO/scripts/lib/guest-run.sh" | tr -d ' ')" 1 \
    "and mounts its tree where guest-test says it is"
check_eq "$(grep -c "s|$repo_guest|" "$REPO/tests/stubs/engine.sh" | tr -d ' ')" 1 "and the stub engine redirects that mount too"

cache_guest="$(sed -n 's/^FLTH_CACHE_GUEST="\(.*\)"$/\1/p' "$REPO/scripts/lib/common.sh")"
check_eq "$(grep -c "mount --bind \"\$cache\" $cache_guest" "$REPO/scripts/lib/guest-run.sh" | tr -d ' ')" 1 \
    "and mounts a declared cache where vm.sh says it is"
check_eq "$(grep -c "s|$cache_guest" "$REPO/tests/stubs/engine.sh" | tr -d ' ')" 1 "and the stub engine redirects that mount too"

# Every public vm.sh command has a chore task, and every task's script exists.
commands="$(sed -n 's/^#   vm\.sh \([a-z-]*\).*/\1/p' "$REPO/scripts/vm.sh")"
for c in $commands; do
    if grep -q "scripts/vm.sh\" $c\b" "$REPO/vm.chores.yml"; then
        ok "vm.sh $c is exposed as a chore task"
    else
        bad "vm.sh $c has no task in vm.chores.yml"
    fi
done
grep -ho 'scripts/[a-z-]*\.sh\|tests/[a-z-]*\.sh' "$REPO/vm.chores.yml" "$REPO/chores.yml" | sort -u |
    while IFS= read -r s; do
        if [ -x "$REPO/$s" ]; then
            echo "ok    $s, named by a chore task, exists and is executable"
        else
            echo "FAIL  $s is named by a chore task but missing or not executable"
        fi
    done > "$(dirname "$0")/.generic-scripts.out"
while IFS= read -r line; do
    case "$line" in ok*) ok "${line#ok    }" ;; *) bad "${line#FAIL  }" ;; esac
done < "$(dirname "$0")/.generic-scripts.out"
rm -f "$(dirname "$0")/.generic-scripts.out"

# The CI box cache key is derived from the Vagrantfile's pin, so a box
# bump re-keys the cache rather than restoring the old box under a new pin.
# From a directory with no consumer config above it, so the key is the
# default guest's and not whichever repository holds this checkout.
nowhere="$(mktemp -d "${TMPDIR:-/tmp}/flth.XXXXXX")"
pinned() { grep -E "^ *\"$1\" => " "$REPO/vagrant/Vagrantfile" | sed 's/.*", "\([^"]*\)"\].*/\1/'; }
check_eq "$(cd "$nowhere" && "$REPO/scripts/ci-setup-linux.sh" --box-cache-key)" \
    "vagrant-box-cloud-image-debian-12-$(pinned debian-12)-amd64" \
    "ci-setup-linux.sh keys the box cache on the box and version the Vagrantfile pins"
check_eq "$(cd "$nowhere" && FLTH_VM_GUEST=debian-13 "$REPO/scripts/ci-setup-linux.sh" --box-cache-key)" \
    "vagrant-box-cloud-image-debian-13-$(pinned debian-13)-amd64" \
    "  and on the debian-13 box for a consumer whose guest that is"
check_eq "$(cd "$nowhere" && FLTH_GUEST_ARCH=aarch64 "$REPO/scripts/ci-setup-linux.sh" --box-cache-key)" \
    "vagrant-box-cloud-image-debian-12-$(pinned debian-12)-arm64" \
    "  and on the arm64 box for an emulated ARM64 guest"
rmdir "$nowhere"
check_eq "$(grep -c 'run: scripts/ci-setup-linux.sh$' "$REPO/.github/workflows/ci.yml" | tr -d ' ')" 3 \
    "the harness's own native smoke, TCG smoke and guest layer jobs set their runners up with the script consumers use"

# A WORKTREE'S tmp/ IS SCRATCH, NEVER SOURCE. Each worktree points TMPDIR at
# its own tmp/, so the sandboxes these tests make stay off a shared /tmp;
# unignored, one `git add -A` commits them. Asked of git itself, so a
# pattern that looks right but does not match fails here.
for p in tmp/sandbox tmp/logs/unit.log; do
    if git -C "$REPO" check-ignore -q "$p"; then
        ok "git ignores $p"
    else
        bad "git does not ignore $p (add tmp/ to .gitignore)"
    fi
done

finish generic
