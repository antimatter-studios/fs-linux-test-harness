#!/usr/bin/env bash
# Exercise runner setup's apt source selection without touching the host.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

mkdir -p "$SANDBOX/bin" "$SANDBOX/harness/scripts" "$SANDBOX/apt/sources.list.d"
export APT_FIXTURE="$SANDBOX/apt" APT_CALLS="$SANDBOX/calls" VAGRANT_INSTALLED="$SANDBOX/vagrant"
export QEMU_INSTALL_ARGS="$SANDBOX/qemu-install-args"
export PATH="$SANDBOX/bin:$PATH" FLTH_APT_ATTEMPTS=1 FLTH_VM_GUEST=debian-12
unset FLTH_APT_SOURCES
# Rewrite the setup's system paths, leaving the apt options and flow intact.
sed "s@/dev/kvm@$SANDBOX/kvm@g; s@/etc/apt@$APT_FIXTURE@g; s@/usr/share/keyrings@$SANDBOX/keyrings@g" \
    "$REPO/scripts/ci-setup-linux.sh" > "$SANDBOX/harness/scripts/ci-setup-linux.sh"
mkdir -p "$SANDBOX/harness/scripts/lib"
sed "s@/etc/apt@$APT_FIXTURE@g" "$REPO/scripts/lib/apt.sh" > "$SANDBOX/harness/scripts/lib/apt.sh"
ln -s "$REPO/vagrant" "$SANDBOX/harness/vagrant"
touch "$SANDBOX/kvm"
printf 'Types: deb\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: noble\nComponents: main\n' > "$APT_FIXTURE/sources.list.d/ubuntu.sources"
printf 'deb https://packages.microsoft.com/ubuntu/24.04/prod noble main\n' > "$APT_FIXTURE/sources.list.d/microsoft.list"

cat > "$SANDBOX/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
list="$APT_FIXTURE/sources.list"
parts="$APT_FIXTURE/sources.list.d"
action=
for arg in "$@"; do
    case "$arg" in
        Dir::Etc::sourcelist=*) list=${arg#*=} ;;
        Dir::Etc::sourceparts=*) parts=${arg#*=} ;;
        update|install) action=$arg ;;
    esac
done
sources=
for file in "$list" "$parts/"*.list "$parts/"*.sources; do
    [ ! -f "$file" ] || sources="$sources $(cat "$file")"
done
hosts=
for host in archive.ubuntu.com apt.releases.hashicorp.com packages.microsoft.com; do
    case "$sources" in *"$host"*) hosts="$hosts $host" ;; esac
done
echo "$action:$hosts" >> "$APT_CALLS"
if [ "$action" = update ]; then
    for host in $hosts; do
        if [ "$host" = "${FAIL_APT_HOST:-}" ] || [ "$host" = packages.microsoft.com ]; then
            echo "E: Failed to fetch https://$host/InRelease  403  Forbidden" >&2
            exit 100
        fi
    done
elif [[ " $* " = *" qemu-system-x86 "* ]]; then
    printf '%s\n' "$@" > "$QEMU_INSTALL_ARGS"
elif [[ " $* " = *" vagrant="* ]]; then
    [[ "$hosts" = *archive.ubuntu.com* && "$hosts" = *apt.releases.hashicorp.com* ]] || exit 100
    touch "$VAGRANT_INSTALLED"
fi
STUB
cat > "$SANDBOX/bin/apt-cache" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in qemu-*|vagrant|ruby) printf '%s:\n  Candidate: 1.0\n' "$arg" ;; esac
done
STUB
cat > "$SANDBOX/bin/vagrant" <<'STUB'
#!/usr/bin/env bash
[ -f "$VAGRANT_INSTALLED" ] || exit 127
case "$1" in --version) echo 'Vagrant 2.4.9' ;; plugin) echo 'vagrant-qemu (0.6.3)' ;; esac
STUB
printf '#!/usr/bin/env bash\nexec env "$@"\n' > "$SANDBOX/bin/sudo"
printf '#!/usr/bin/env bash\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; esac\n' > "$SANDBOX/bin/uname"
printf '#!/usr/bin/env bash\ncat >/dev/null\n' > "$SANDBOX/bin/gpg"
printf '#!/usr/bin/env bash\necho amd64\n' > "$SANDBOX/bin/dpkg"
printf '#!/usr/bin/env bash\n[ -n "${QEMU_INSTALLED:-}" ] || exit 1\nprintf "ii "\n' > "$SANDBOX/bin/dpkg-query"
printf '#!/usr/bin/env bash\necho noble\n' > "$SANDBOX/bin/lsb_release"
for cmd in curl qemu-system-x86_64; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$SANDBOX/bin/$cmd"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$SANDBOX/harness/scripts/host-tools.sh"
chmod +x "$SANDBOX/bin/"* "$SANDBOX/harness/scripts/host-tools.sh"

run_setup() {
    : > "$APT_CALLS"
    rm -f "$VAGRANT_INSTALLED"
    out="$(FAIL_APT_HOST="$1" bash "$SANDBOX/harness/scripts/ci-setup-linux.sh" 2>&1)"
    rc=$?
    calls="$(cat "$APT_CALLS")"
}

run_setup ""
check_eq "$rc" 0 "a preinstalled source that answers 403 cannot block setup"
check_eq "$calls" "update: archive.ubuntu.com
install: archive.ubuntu.com
install: archive.ubuntu.com
install: archive.ubuntu.com
install: archive.ubuntu.com
update: apt.releases.hashicorp.com
install: archive.ubuntu.com apt.releases.hashicorp.com
install: archive.ubuntu.com apt.releases.hashicorp.com" "QEMU uses Ubuntu alone and only Vagrant uses HashiCorp (each install a download, then the install)"

check_contains "$(cat "$QEMU_INSTALL_ARGS")" "--no-install-recommends" \
    "headless QEMU setup installs required dependencies only"

for host in archive.ubuntu.com apt.releases.hashicorp.com; do
    run_setup "$host"
    check_eq "$rc" 100 "a refusal from $host still fails setup"
    check_contains "$out" "Failed to fetch https://$host" "the failure identifies $host"
    check_lacks "$calls" "packages.microsoft.com" "setup never contacts the unrelated package source"
done

export QEMU_INSTALLED=1
run_setup ""
check_eq "$rc" 0 "a runner that already has QEMU is set up"
check_eq "$calls" "update: apt.releases.hashicorp.com
install: archive.ubuntu.com apt.releases.hashicorp.com" "without reading Ubuntu's package index, for which there is nothing to install"
unset QEMU_INSTALLED

rm "$APT_FIXTURE/sources.list.d/ubuntu.sources"
run_setup ""
check_eq "$rc" 1 "Ubuntu package setup fails closed when its source list is missing"
check_contains "$out" "ubuntu.sources" "the missing source list is named"
check_eq "$calls" "" "no apt command runs if the Ubuntu source list is missing"
finish ci-setup-sources
