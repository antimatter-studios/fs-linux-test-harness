#!/usr/bin/env bash
# Exercise the runner setup's KVM group with stubbed device permissions and udev.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

setup="$SANDBOX/setup"
sed -n '/^    group "KVM access"$/,/^    endgroup$/p' "$REPO/scripts/ci-setup-linux.sh" | sed 's/^    //' > "$setup"

# The stubs below are called by the sourced setup, which shellcheck cannot see.
# This runs inside run_setup's command substitution. It is a function rather than
# the substitution's own body because macOS's bash 3.2 cannot parse a case
# statement inside $( ... ) and reports the file as ending early.
# shellcheck disable=SC2329
fixture_setup() {
        set -e
        # A plain variable: the command substitution is already a subshell, and
        # macOS's bash leaves a local unset inside the stubs.
        attempts=0
        group() { :; }
        endgroup() { :; }
        function [ {
            case "$1 $2" in
                '! -e') return 1 ;;
                '-r /dev/kvm'|'-w /dev/kvm')
                    (( attempts >= ready_after ))
                    ;;
                *) builtin test "${@:1:$#-1}" ;;
            esac
        }
        sleep() { attempts=$((attempts + 1)); }
        ls() { echo 'crw------- root kvm /dev/kvm'; }
        sudo() {
            echo "sudo $*"
            case "$*" in
                'udevadm control --ping') return "$udev_status" ;;
                'tee '*) cat >/dev/null ;;
                'chmod 0666 /dev/kvm') attempts=$ready_after ;;
            esac
        }
        export RUNNER_NAME=fixture-runner
        # shellcheck disable=SC1090
        . "$setup"
}

run_setup() {
    out="$(fixture_setup 2>&1)"
    rc=$?
}

ready_after=0 udev_status=1
run_setup
check_eq "$rc" 0 "read-write device succeeds immediately"
check_lacks "$out" "sudo" "read-write device leaves udev alone"

ready_after=20 udev_status=1
run_setup
check_eq "$rc" 0 "device can become writable on the last retry"
check_lacks "$out" "sudo" "transient permissions leave udev alone"

ready_after=21 udev_status=1
run_setup
check_eq "$rc" 1 "pod fails when permissions stay wrong"
check_contains "$out" "fixture-runner" "failure names the runner"
check_contains "$out" "crw------- root kvm /dev/kvm" "failure shows the device mode"
check_lacks "$out" "--reload-rules" "pod does not reload udev"

ready_after=21 udev_status=0
run_setup
check_eq "$rc" 0 "runner with working udev repairs permissions"
check_contains "$out" "sudo udevadm trigger --name-match=kvm" "repair triggers udev"
check_contains "$out" "sudo chmod 0666 /dev/kvm" "repair applies the mode directly"

finish ci-setup-kvm
