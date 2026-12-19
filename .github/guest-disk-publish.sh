#!/usr/bin/env bash
# Publish a guest's base disk: the box's own disk, unchanged (#355, stage 2).
#
#   key NAME            print the content key and whether the registry has it
#   build NAME DIR      fetch the box, check its pinned SHA-256, and write
#                       DIR/disk.qcow2, DIR/chunks.json and DIR/SOURCES.md
#   push NAME DIR KEY   push DIR as KEY unless the tag exists, read it back, and
#                       write DIR/NAME.json, the pin to check in
#   pin NAME DIR DIGEST verify and write a new pin for a tag that already exists
#
# NAME identifies a guest disk. Use its pin in guest-disks/ or, before the
# first pin is checked in, its source in .github/guest-disk-sources/.
# The disk is checked the same way the ZFS disk is: a pinned OCI manifest digest,
# a chunk map it vouches for, and every chunk's SHA-256 (scripts/published-disk.py).
set -euo pipefail

name="${2:?guest disk name}"
if [[ ! "$name" =~ ^(debian-11-amd64|debian-1[23]-(amd64|arm64)|rpi-arm64)$ ]]; then
    echo "unknown guest disk $name" >&2
    exit 2
fi
source_in="guest-disks/$name.json"
if [ ! -f "$source_in" ]; then
    source_in=".github/guest-disk-sources/$name.json"
fi
if [ ! -f "$source_in" ]; then
    echo "unknown guest disk $name" >&2
    exit 2
fi
repository="$(jq -er .repository "$source_in")"
image="ghcr.io/$repository"
registry="https://ghcr.io/v2/$repository"
token_url="https://ghcr.io/token?service=ghcr.io&scope=repository:$repository"
media_type=application/vnd.oci.image.manifest.v1+json
artifact_type=application/vnd.antimatter-studios.vm-disk.v1
layers=(
    disk.qcow2:application/vnd.antimatter-studios.qcow2
    chunks.json:application/vnd.antimatter-studios.chunk-map.v1+json
)
if [ "$name" = rpi-arm64 ]; then
    layers+=(
        vmlinuz:application/vnd.antimatter-studios.kernel.v1
        initrd.img:application/vnd.antimatter-studios.initrd.v1
        cmdline:application/vnd.antimatter-studios.cmdline.v1
    )
fi
layers+=(SOURCES.md:text/markdown)

sha256() { sha256sum | cut -d' ' -f1; }

content_key() {
    local box recipe
    box="$(jq -er .box_sha256 "$source_in")"
    recipe="$(cat .github/guest-disk-publish.sh .github/guest-disk-chunks.py | sha256 | cut -c1-16)"
    printf '%s-box%s-r%s\n' "$name" "${box:0:16}" "$recipe"
}

registry_token() {
    curl -fsS --connect-timeout 10 --max-time 30 -u "$GITHUB_ACTOR:$GHCR_TOKEN" \
        "$token_url:$1" | jq -er '.token | strings | select(length > 0)'
}

lookup_key() {
    local status
    status="$(curl -sS --connect-timeout 10 --max-time 30 -o "$scratch/tag.json" -w '%{http_code}' \
        -H "Authorization: Bearer $token" -H "Accept: $media_type" "$registry/manifests/$key")"
    tag_digest=
    case "$status" in
        200) tag_digest="sha256:$(sha256 < "$scratch/tag.json")" ;;
        404)
            jq -e '[.errors[].code] | . == ["MANIFEST_UNKNOWN"] or . == ["NAME_UNKNOWN"]' "$scratch/tag.json" >/dev/null ||
                { echo "registry did not confirm that $key is absent" >&2; exit 1; }
            ;;
        *) echo "registry lookup for $key failed (HTTP $status)" >&2; exit 1 ;;
    esac
}

write_pin() {
    local digest="$1" size
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
    size="$(jq -er .virtual_size_gib "$out/chunks.json")"
    jq --arg digest "$digest" --arg key "$key" --argjson size "$size" \
        '.manifest_digest = $digest | .virtual_size_gib = $size | .publisher_content_key = $key' \
        "$source_in" > "$scratch/$name.json"
}

# Read the published disk back the way a job will: anonymously, through the pin.
read_back() {
    mkdir -p "$scratch/harness/guest-disks"
    ln -s "$PWD/scripts" "$PWD/vagrant" "$scratch/harness/"
    cp "$scratch/$name.json" "$scratch/harness/guest-disks/"
    local guest arch got
    guest="$(jq -er .guest "$source_in")"
    arch="$(jq -er .architecture "$source_in")"
    got="$(env -u GHCR_TOKEN python3 -I scripts/published-disk.py guest "$scratch/harness/guest-disks/$name.json" \
        "$scratch/cache" "$guest" "$arch" 1024G)"
    if [ -z "$got" ]; then
        echo "the published $name disk did not read back anonymously through its pin" >&2
        exit 1
    fi
    if [ "$#" -gt 0 ] && ! cmp "$got" "$1"; then
        echo "the published $name disk did not match the built bytes" >&2
        exit 1
    fi
}

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
case "$1" in
key)
    key="$(content_key)"
    token="$(registry_token pull)"
    lookup_key
    if [ -n "$tag_digest" ]; then
        echo "existing $image:$key ($tag_digest)"
        printf 'exists=true\ndigest=%s\n' "$tag_digest" >> "$GITHUB_OUTPUT"
    else
        echo "exists=false" >> "$GITHUB_OUTPUT"
    fi
    echo "key=$key" >> "$GITHUB_OUTPUT"
    ;;
build)
    out="${3:?directory}"
    mkdir -p "$out"
    url="$(jq -er .box_url "$source_in")"
    want="$(jq -er .box_sha256 "$source_in")"
    curl -fsSL --proto =https --proto-redir =https --retry 5 --retry-all-errors \
        --speed-limit 100000 --speed-time 60 -o "$scratch/box" "$url"
    got="$(sha256 < "$scratch/box")"
    [ "$got" = "$want" ] || { echo "box $url is $got, pinned $want" >&2; exit 1; }
    if [ "$name" = rpi-arm64 ]; then
        # The Pi box boots from the kernel, initrd and root command line
        # shipped inside the box, not its own bootloader. Publish them beside
        # the disk so the QEMU engine boots the published disk directly.
        tar -xzf "$scratch/box" -C "$scratch" box.img vmlinuz initrd.img Vagrantfile
        cp "$scratch/vmlinuz" "$out/vmlinuz" || exit 1
        cp "$scratch/initrd.img" "$out/initrd.img" || exit 1
        sed -n 's/.*"-append", "\([^"]*\)".*/\1/p' "$scratch/Vagrantfile" > "$out/cmdline"
        [ -s "$out/cmdline" ] || { echo "the rpi box names no boot command line" >&2; exit 1; }
    else
        tar -xzf "$scratch/box" -C "$scratch" box.img
    fi
    mv "$scratch/box.img" "$out/disk.qcow2"
    rm -f "$scratch/box"
    # The chunk map takes a whole number of GiB. A box whose disk is not one (the
    # Pi's is 2.57 GiB) is rounded up: only the virtual size in the header grows,
    # no data byte of the box changes, and the guest grows its root on first boot.
    bytes="$(qemu-img info -f qcow2 --output=json "$out/disk.qcow2" | jq -er '.["virtual-size"]')"
    if [ $((bytes % (1 << 30))) -ne 0 ]; then
        qemu-img resize -f qcow2 "$out/disk.qcow2" "$(( (bytes >> 30) + 1 ))G"
    fi
    python3 -I .github/guest-disk-chunks.py "$out/disk.qcow2" > "$out/chunks.json"
    jq -r --arg name "$name" '"# Guest disk \($name)\n\nThe disk of the Vagrant box \(.box_name) \(.box_version), unchanged:\n\n- box: \(.box_url)\n- box SHA-256: \(.box_sha256)\n\(if $name == "rpi-arm64" then "\nIts boot files are published beside it: vmlinuz, initrd.img and cmdline, from the box.\n" else "" end)"' \
        "$source_in" > "$out/SOURCES.md"
    ;;
push | pin)
    out="${3:?directory}"
    # A failed retry must not leave the previous run's pin as its output.
    # Keep the source if the caller is updating a checked-in pin in place.
    if ! [[ "$out/$name.json" -ef "$source_in" ]]; then
        rm -f -- "$out/$name.json"
    fi
    key="$(content_key)"
    if [ "$1" = pin ]; then
        token="$(registry_token pull)"
        lookup_key
        [ "$tag_digest" = "${4:?digest}" ] || { echo "$key no longer resolves to $4" >&2; exit 1; }
        curl -fsSL --connect-timeout 10 --max-time 60 -H "Authorization: Bearer $token" \
            "$registry/blobs/$(jq -er '.layers[] | select(.annotations["org.opencontainers.image.title"] == "chunks.json") | .digest' "$scratch/tag.json")" \
            > "$out/chunks.json"
        write_pin "$tag_digest"
        # A previous run may have created the tag and stopped before read-back.
        # Download again when the tag would introduce a new consumer digest.
        if [ "$tag_digest" != "$(jq -r '.manifest_digest // empty' "$source_in")" ]; then
            read_back
        fi
        mv "$scratch/$name.json" "$out/$name.json"
        exit
    fi
    [ "${4:?content key}" = "$key" ] || { echo "content key changed: $4 != $key" >&2; exit 1; }
    # The chunk map must still describe the bytes that are about to go out.
    python3 -I .github/guest-disk-chunks.py "$out/disk.qcow2" | cmp - "$out/chunks.json"
    token="$(registry_token pull,push)"
    lookup_key
    if [ -z "$tag_digest" ]; then
        export DOCKER_CONFIG="$scratch"
        printf '%s' "$GHCR_TOKEN" | oras login ghcr.io -u "$GITHUB_ACTOR" --password-stdin
        (cd "$out" && oras push --export-manifest "$scratch/staged.json" "$image" \
            --artifact-type "$artifact_type" \
            --annotation "org.opencontainers.image.source=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" \
            --annotation "org.opencontainers.image.revision=$GITHUB_SHA" \
            --annotation "org.opencontainers.image.description=$name test VM base disk: the Vagrant box's disk, unchanged. Sources: SOURCES.md." \
            "${layers[@]}")
        digest="sha256:$(sha256 < "$scratch/staged.json")"
        status="$(curl -sS --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' \
            -X PUT -H "Authorization: Bearer $token" -H "Content-Type: $media_type" \
            -H 'If-None-Match: *' --data-binary "@$scratch/staged.json" "$registry/manifests/$key")"
        [ "$status" = 201 ] || { echo "tag creation failed (HTTP $status)" >&2; exit 1; }
        lookup_key
        [ "$tag_digest" = "$digest" ] ||
            { echo "published tag $key does not resolve to $digest" >&2; exit 1; }
        echo "published $image:$key ($digest)"
    else
        echo "existing $image:$key ($tag_digest)"
    fi
    write_pin "$tag_digest"
    read_back "$out/disk.qcow2"
    mv "$scratch/$name.json" "$out/$name.json"
    ;;
*) echo "unknown command $1" >&2; exit 2 ;;
esac
