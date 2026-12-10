#!/usr/bin/env bash
# The ZFS disk trial runs the profile's host half before it boots the guest
# (#374). The guest's prepare-zfs.sh installs /share/zfs-<release>.tar, and
# run-profiles/build-zfs.sh is what builds it -- exactly as
# scripts/lib/profile.sh's profile_host_prepare does for a run. A trial with
# only the guest's half boots a guest that finds no tar and fails, which is how
# run 48574099443 died: "prepare-zfs: /share/zfs-6.12.107+deb13-amd64.tar is
# not there".
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

# The inputs the trial resolves, as the inputs script itself prints them.
inputs_for() {
    ( set -euo pipefail
      cd "$REPO" || exit 1
      # shellcheck source=.github/zfs-vm-disk-inputs.sh
      . "$1"
      DISK_ARCH="$2" disk_inputs || exit 1
      printf '%s|%s|%s|%s\n' "$kernel_arch" "$setup" "$prepare" "$release" ) 2>/dev/null
}

# order <file> <first> <second>: the first pattern's line comes before the second's.
order() {
    local first second
    first="$(grep -n "$2" "$1" | head -1 | cut -d: -f1)"
    second="$(grep -n "$3" "$1" | head -1 | cut -d: -f1)"
    [ -n "$first" ] && [ -n "$second" ] && [ "$first" -lt "$second" ]
}

# Each answer is yes or no, so a refusal reads as one either way.
runs_host_half() { if grep -q '^host_prepare$' "$1"; then echo yes; else echo no; fi; }
host_half_first() { if order "$1" '^host_prepare$' 'measure current\.boot boot'; then echo yes; else echo no; fi; }
share_first() { if order "$1" 'guest tee "/share/' 'bash -s < "\$setup"'; then echo yes; else echo no; fi; }
named() { inputs_for "$1" "$2" | sed -n "${3}p"; }

trial="$REPO/.github/zfs-vm-disk-trial.sh"
inputs="$REPO/.github/zfs-vm-disk-inputs.sh"

amd="$(inputs_for "$inputs" amd64)"; rc=$?
check_eq "$rc" 0 'the amd64 inputs resolve'
IFS='|' read -r arch_amd setup_amd prepare_amd release_amd <<<"$amd"
check_eq "$arch_amd" x86_64 'amd64 is the x86_64 guest'
check_eq "$setup_amd" run-profiles/prepare-zfs.sh 'amd64 names the profile guest half'
check_eq "$prepare_amd" run-profiles/build-zfs.sh 'amd64 names the profile host half'
check_eq "$release_amd" 6.12.107+deb13-amd64 'amd64 names its kernel release'

arm="$(inputs_for "$inputs" arm64)"; rc=$?
check_eq "$rc" 0 'the arm64 inputs resolve'
IFS='|' read -r arch_arm setup_arm prepare_arm release_arm <<<"$arm"
check_eq "$arch_arm" aarch64 'arm64 is the aarch64 guest'
check_eq "$setup_arm" run-profiles/prepare-zfs.sh 'arm64 names the profile guest half'
check_eq "$prepare_arm" run-profiles/build-zfs.sh 'arm64 names the profile host half'
check_eq "$release_arm" 6.12.107+deb13-arm64 'arm64 names its kernel release'

for f in "$setup_amd" "$prepare_amd" "$setup_arm" "$prepare_arm"; do
    [ -f "$REPO/$f" ] && found=yes || found=no
    check_eq "$found" yes "the inputs' $f exists"
done

# The profile names the same two halves, so the inputs and the profile agree.
toml="$(sed -n 's/^prepare = "\(.*\)"$/prepare \1/p;s/^setup = "\(.*\)"$/setup \1/p' "$REPO/run-profiles/zfs.toml")"
check_contains "$toml" 'prepare build-zfs.sh' 'the profile names the host half'
check_contains "$toml" 'setup prepare-zfs.sh' 'the profile names the guest half'

check_eq "$(runs_host_half "$trial")" yes 'the trial runs the profile host half'
check_eq "$(host_half_first "$trial")" yes 'and it runs before the build boot'
check_eq "$(share_first "$trial")" yes 'the artifact reaches /share before the recipe runs'

# The refusals, against copies of what main had: a trial without the host
# half, a trial that never puts the artifact in the guest, and inputs that
# name no host half at all.
sed '/^host_prepare$/d' "$trial" > "$SANDBOX/trial-no-host-half.sh"
check_eq "$(runs_host_half "$SANDBOX/trial-no-host-half.sh")" no 'a trial with no host half is refused'
check_eq "$(host_half_first "$SANDBOX/trial-no-host-half.sh")" no 'a host half after the boot is refused'

sed '/guest tee "\/share/d' "$trial" > "$SANDBOX/trial-no-share.sh"
check_eq "$(share_first "$SANDBOX/trial-no-share.sh")" no 'an artifact that never reaches the guest is refused'

sed '/^    prepare=/d' "$inputs" > "$SANDBOX/inputs-no-prepare.sh"
check_eq "$(named "$SANDBOX/inputs-no-prepare.sh" amd64 3)" "" 'inputs with no host half are refused'

finish zfs-trial-host-half
