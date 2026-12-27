#!/usr/bin/env bash
#
# ci-setup-engine.sh — the engine a CI runner boots on (#416). The QEMU engine
# is the only engine (#355), and the setup's "Engine" group makes an unset
# engine qemu for host-tools.sh and, through $GITHUB_ENV, every later step; any
# other engine is refused there, naming itself.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

setup="$SANDBOX/setup"
sed -n '/^group "Engine"$/,/^endgroup$/p' "$REPO/scripts/ci-setup-linux.sh" > "$setup"

# shellcheck disable=SC2329  # called through run_setup
fixture_setup() {
    set -e
    group() { :; }
    endgroup() { :; }
    # shellcheck disable=SC1090
    . "$setup"
    echo "engine=${FLTH_ENGINE:-}"
}

run_setup() {
    : > "$SANDBOX/github-env"
    out="$(fixture_setup 2>&1)"
    rc=$?
    env_file="$(cat "$SANDBOX/github-env")"
}

check_contains "$(cat "$setup")" 'group "Engine"' "ci-setup-linux.sh has an Engine group"

export GITHUB_ENV="$SANDBOX/github-env"

unset FLTH_ENGINE
run_setup
check_eq "$rc" 0 "an unset engine is accepted"
check_contains "$out" "engine=qemu" "an unset engine is the QEMU engine for host-tools.sh"
check_eq "$env_file" "FLTH_ENGINE=qemu" "an unset engine is the QEMU engine for every later step"

FLTH_ENGINE=qemu run_setup
check_eq "$rc" 0 "the QEMU engine is accepted"
check_contains "$out" "engine=qemu" "the QEMU engine stays the QEMU engine"
check_eq "$env_file" "FLTH_ENGINE=qemu" "the QEMU engine is passed on"

FLTH_ENGINE=xen run_setup
check_eq "$rc" 1 "another engine is refused: qemu is the only engine"
check_contains "$out" "FLTH_ENGINE=xen" "the refusal names the engine asked for"
check_contains "$out" "#355" "the refusal names why"
check_eq "$env_file" "" "a refused engine passes nothing on"

unset GITHUB_ENV
unset FLTH_ENGINE
out="$(fixture_setup 2>&1)"
rc=$?
check_eq "$rc" 0 "outside GitHub Actions the setup still decides the engine"
check_contains "$out" "engine=qemu" "outside GitHub Actions an unset engine is the QEMU engine"

finish ci-setup-engine
