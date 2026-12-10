# shellcheck shell=bash
# Resolve the publisher's inputs from the same catalog and profile as the VM.
# shellcheck disable=SC2034  # inputs read by the builder and publisher
disk_inputs() {
    disk_arch="${DISK_ARCH:-amd64}"
    case "$disk_arch" in
        amd64) kernel_arch=x86_64; setup=run-profiles/prepare-zfs.sh ;;
        arm64) kernel_arch=aarch64; setup=run-profiles/prepare-zfs.sh ;;
        *) echo "Unsupported disk architecture: $disk_arch" >&2; return 2 ;;
    esac
    # THE PROFILE HAS TWO HALVES: `prepare` builds the module on the host and
    # `setup` installs it in the guest (run-profiles/zfs.toml). The trial runs
    # both, so both are resolved here; a trial that ran only the guest's half
    # booted a guest that found no /share/zfs-<release>.tar (#374).
    prepare=run-profiles/build-zfs.sh
    profile_dir=run-profiles
    box_version="$(sed -n 's/.*"debian-13" => \["cloud-image\/debian-13", "\([^"]*\)"\].*/\1/p' vagrant/Vagrantfile)" || return
    [ -n "$box_version" ] || return 1
    local provider profile
    provider="$(jq -cer --arg v "$box_version" --arg a "$disk_arch" '
        [.versions[] | select(.version == $v) | .providers[] |
            select(.name == "libvirt" and .architecture == $a and
                   .checksum_type == "sha256" and (.checksum | test("^[0-9a-f]{64}$")))]
        | select(length == 1) | .[0]' vagrant/boxes/debian-13.json)" || return
    box_url="$(jq -er '.url | select(startswith("https://"))' <<<"$provider")" || return
    box_sha256="$(jq -er .checksum <<<"$provider")" || return
    profile="$(ruby scripts/run-profile.rb resolve run-profiles/zfs.toml "$kernel_arch")" || return
    release="$(awk '$1 == "release" {print $2}' <<<"$profile")"
    fingerprint="$(awk '$1 == "fingerprint" {print $2}' <<<"$profile")"
    zfs="$(sed -n 's/^zfs_version=//p' "$setup")"
    [ -n "$release" ] && [ -n "$fingerprint" ] && [ -n "$zfs" ]
}
