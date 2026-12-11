#!/usr/bin/env bash
#
# box-cache.sh — the Vagrant box cache is saved from main, where every merge
# queue run and pull request can restore it.
#
# GitHub scopes a cache to the ref that saved it and that ref's base branch. A
# merge queue run saves under its own gh-readonly-queue ref, which no other
# queue run can read, so when main holds no entry every queue run downloads the
# box again from the catalog, and fails when the catalog is down (#148). The
# save therefore lives in a workflow that runs on main, on every push and on a
# schedule (an entry nothing reads for seven days is evicted), and the smoke
# jobs only restore, so queue refs stop filling the cache with entries that
# nothing else can read.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

save="$REPO/.github/workflows/box-cache.yml"
ci="$REPO/.github/workflows/ci.yml"

if [ -f "$save" ]; then
    ok "the box cache has a workflow of its own"
    wf="$(cat "$save")"
else
    bad "no ${save#"$REPO"/} saves the box cache from main"
    wf=""
fi

check_contains "$wf" "branches: [main]" "the save runs on pushes to main"
check_contains "$wf" "schedule:" "the save also runs on a schedule, so the entry is read before eviction"
check_contains "$wf" "uses: actions/cache/restore@v4" "the save first looks for the entry it would write"
check_contains "$wf" "lookup-only: true" "a cache hit does not download the box"
check_contains "$wf" "uses: actions/cache/save@v4" "the save writes the entry with actions/cache/save"
check_contains "$wf" "if: steps.restore.outputs.cache-hit != 'true'" "the save fetches and writes only on a miss"
check_contains "$wf" "github.ref == 'refs/heads/main'" "the save writes only from main"
check_contains "$wf" "path: ~/.vagrant.d/boxes" "the save caches the directory the smoke jobs restore"
check_contains "$wf" "key: \${{ steps.vm-host.outputs.box-cache-key }}" \
    "the save uses the key ci-setup-linux.sh derives from the Vagrantfile's pin"
check_contains "$wf" "scripts/ci-setup-linux.sh" "the save installs Vagrant the way every consumer does"
check_lacks "$wf" "--box-version 2" "the box version is read from the Vagrantfile, not written into the workflow"

# The guests the smoke jobs boot are the guests whose boxes are saved.
matrix_guests() {
    ruby -ryaml -e '
        matrix = YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("strategy").fetch("matrix")
        guests = matrix.fetch("guest", []) + matrix.fetch("include", []).map { |leg| leg.fetch("guest") }
        abort "no guests in #{ARGV[1]} matrix" if guests.empty?
        puts guests.uniq.sort.join(", ")
    ' "$1" "$2"
}
smoke_guests="$(matrix_guests "$ci" smoke-x86_64)" || smoke_guests="unreadable smoke matrix"
save_guests="$(matrix_guests "$save" save)" || save_guests="unreadable save matrix"
check_eq "$save_guests" "$smoke_guests" "the save covers every guest the smoke jobs boot"

# The smoke jobs restore and never save, so a queue ref adds no entry.
smoke="$(awk '/^  smoke-x86_64:/ { on = 1; print; next } on && /^  [a-z]/ { on = 0 } on' "$ci")"
# smoke_uses <text> <what> — the smoke job holds the line, without reciting the job.
smoke_uses() { if grep -qF -- "$1" <<<"$smoke"; then ok "$2"; else bad "$2 (no '$1' in smoke-x86_64)"; fi; }
smoke_uses "uses: actions/cache/restore@v4" "the smoke jobs restore the box cache"
check_eq "$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0])["jobs"]["smoke-x86_64"]["steps"].find { |s| s["name"] == "Restore the Vagrant box" }["if"]' "$ci")" \
    "!matrix.zfs && matrix.engine != 'qemu'" "the ZFS and qemu legs, which boot a published disk, do not restore a box"
if grep -qF "uses: actions/cache@v4" <<<"$smoke"; then
    bad "the smoke jobs save a box cache under their own ref (actions/cache@v4 in smoke-x86_64)"
else
    ok "the smoke jobs do not save a box cache under their own ref"
fi

# Cold boots and CI prefetch must use the same release metadata and cache identity.
new_sandbox
mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/vagrant" <<'STUB'
#!/usr/bin/env bash
case "${PREFETCH_RESULT:-}" in
    installed)
        if [ "$FLTH_VM_GUEST" = debian-12 ]; then
            cat >&2 <<'DETAIL'
The box you're attempting to add already exists. Remove it before
adding it again or add it with the `--force` flag.

Name: cloud-image/debian-12
Provider: libvirt
Version: 20260909.2596.0
DETAIL
            exit 1
        fi
        ;;
    unavailable)
        echo 'The requested URL returned error: 503' >&2
        exit 1
        ;;
esac
printf '%s\n' "$@"
STUB
chmod +x "$SANDBOX/bin/vagrant"
probe="$(cat "$REPO/.github/workflows/kvm-probe.yml")"
check_contains "$wf" 'scripts/ci-setup-linux.sh --add-box' "the cache uses the local catalog"
check_contains "$probe" 'scripts/ci-setup-linux.sh --add-box' "the KVM probe uses the same catalog"
for guest in debian-12 debian-13; do
    case "$guest" in
        debian-12) version=20260909.2596.0 ;;
        debian-13) version=20260914.2601.0 ;;
    esac
    catalog="$REPO/vagrant/boxes/$guest.json"
    expected="$(printf '%s\n' box add --box-version "$version" --provider libvirt --architecture amd64 "$catalog")"
    actual="$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" FLTH_VM_GUEST="$guest" \
        "$REPO/scripts/ci-setup-linux.sh" --add-box)"
    check_eq "$actual" "$expected" "$guest prefetch preserves its version, provider and architecture"
    check_eq "$(ruby -rjson -e '
      catalog, guest, version = ARGV
      box = JSON.parse(File.read(catalog))
      abort unless box.fetch("name") == "cloud-image/#{guest}"
      entry, extra = box.fetch("versions")
      abort if extra || entry.fetch("version") != version
      base = "https://github.com/antimatter-studios/fs-linux-test-harness/releases/download/debian-vm-disks-20260914"
      architectures = entry.fetch("providers").map do |provider|
        arch = provider.fetch("architecture")
        abort unless provider.fetch("name") == "libvirt"
        abort unless provider.fetch("checksum_type") == "sha256" && provider.fetch("checksum").match?(/\A[0-9a-f]{64}\z/)
        abort unless provider.fetch("url") == "#{base}/#{guest}-#{version}-libvirt-#{arch}.box"
        arch
      end
      puts architectures.sort.join(",")
    ' "$catalog" "$guest" "$version" 2>/dev/null)" amd64,arm64 "$guest catalog pins both Linux release assets with SHA-256"
done

out="$(
    set -e
    cd "$SANDBOX"
    export PREFETCH_RESULT=installed
    for guest in debian-12 debian-13; do
        PATH="$SANDBOX/bin:$PATH" FLTH_VM_GUEST="$guest" "$REPO/scripts/ci-setup-linux.sh" --add-box
    done
)" 2>"$SANDBOX/prefetch-error"
check_eq "$?" 0 "the probe can prefetch when the first exact box is already installed"
check_contains "$out" "$REPO/vagrant/boxes/debian-13.json" "the probe still prefetches its second box"
out="$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" PREFETCH_RESULT=unavailable \
    FLTH_VM_GUEST=debian-12 "$REPO/scripts/ci-setup-linux.sh" --add-box 2>&1)"
check_eq "$?" 1 "a real download failure still fails prefetch"
check_contains "$out" "The requested URL returned error: 503" "Vagrant's failure is reported"

finish box-cache
