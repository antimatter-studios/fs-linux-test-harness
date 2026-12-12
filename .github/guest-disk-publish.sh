#!/usr/bin/env bash
# Publish a guest's base disk: the box's own disk, unchanged, or for a raw box
# disk the same bytes as a qcow2 of whole GiB (#355, stage 2).
#
#   key NAME            print the content key and whether the registry has it
#   build NAME DIR      fetch the box, check its pinned SHA-256, and write
#                       DIR/disk.qcow2, DIR/chunks.json and DIR/SOURCES.md
#   push NAME DIR KEY   push DIR as KEY unless the tag exists, read it back, and
#                       write DIR/NAME.json, the pin to check in
#   pin NAME DIR DIGEST write the pin for a tag that already exists
#
# NAME is a file in guest-disks/ (debian-12-amd64, ..., rpi-arm64). The disk is
# checked the same way the ZFS disk is: a pinned OCI manifest digest, a chunk map
# it vouches for, and every chunk's SHA-256 (scripts/published-disk.py).
set -euo pipefail

name="${2:?guest disk name}"
pin_in="guest-disks/$name.json"
if [[ ! "$name" =~ ^(debian-1[23]-(amd64|arm64)|rpi-arm64)$ ]] || [ ! -f "$pin_in" ]; then
    echo "unknown guest disk $name" >&2
    exit 2
fi
repository="$(jq -er .repository "$pin_in")"
image="ghcr.io/$repository"
registry="https://ghcr.io/v2/$repository"
token_url="https://ghcr.io/token?service=ghcr.io&scope=repository:$repository"
media_type=application/vnd.oci.image.manifest.v1+json
artifact_type=application/vnd.antimatter-studios.vm-disk.v1
layers=(
    disk.qcow2:application/vnd.antimatter-studios.qcow2
    chunks.json:application/vnd.antimatter-studios.chunk-map.v1+json
    SOURCES.md:text/markdown
)

sha256() { sha256sum | cut -d' ' -f1; }

content_key() {
    local box recipe
    box="$(jq -er .box_sha256 "$pin_in")"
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
        "$pin_in" > "$out/$name.json"
}

# Read the published disk back the way a job will: anonymously, through the pin.
read_back() {
    mkdir -p "$scratch/harness/guest-disks"
    ln -s "$PWD/scripts" "$PWD/vagrant" "$scratch/harness/"
    cp "$out/$name.json" "$scratch/harness/guest-disks/"
    local guest arch got
    guest="$(jq -er .guest "$pin_in")"
    arch="$(jq -er .architecture "$pin_in")"
    got="$(env -u GHCR_TOKEN python3 -I scripts/published-disk.py guest "$scratch/harness/guest-disks/$name.json" \
        "$scratch/cache" "$guest" "$arch" 1024G)"
    if [ -z "$got" ] || ! cmp "$got" "$out/disk.qcow2"; then
        echo "the published $name disk did not read back anonymously as the built bytes" >&2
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
    url="$(jq -er .box_url "$pin_in")"
    want="$(jq -er .box_sha256 "$pin_in")"
    curl -fsSL --proto =https --proto-redir =https --retry 5 --retry-all-errors \
        --speed-limit 100000 --speed-time 60 -o "$scratch/box" "$url"
    got="$(sha256 < "$scratch/box")"
    [ "$got" = "$want" ] || { echo "box $url is $got, pinned $want" >&2; exit 1; }
    tar -xzf "$scratch/box" -C "$scratch" box.img
    rm -f "$scratch/box"
    # The Debian boxes carry a qcow2 of whole GiB, published as it is. The rpi
    # box carries a raw image of 706 MiB, which published-disk.py cannot take:
    # it becomes a qcow2 of the same bytes, its virtual size rounded up to the
    # next GiB. The added space is past the last partition, so the guest sees
    # the same disk.
    info="$(qemu-img info --output=json "$scratch/box.img")"
    format="$(jq -r .format <<<"$info")"
    size="$(jq -r '."virtual-size"' <<<"$info")"
    if [ "$format" = qcow2 ] && [ $((size % (1 << 30))) -eq 0 ]; then
        mv "$scratch/box.img" "$out/disk.qcow2"
    else
        [ "$format" = qcow2 ] || [ "$format" = raw ] || { echo "box disk is $format, not qcow2 or raw" >&2; exit 1; }
        qemu-img convert -f "$format" -O qcow2 "$scratch/box.img" "$out/disk.qcow2"
        rm -f "$scratch/box.img"
        qemu-img resize -f qcow2 "$out/disk.qcow2" "$(( (size + (1 << 30) - 1) >> 30 ))G" >/dev/null
        converted=", converted to qcow2 and rounded up to whole GiB"
    fi
    python3 -I .github/guest-disk-chunks.py "$out/disk.qcow2" > "$out/chunks.json"
    jq -r --arg name "$name" --arg how "${converted:-, unchanged}" '"# Guest disk \($name)\n\nThe disk of the Vagrant box \(.box_name) \(.box_version)\($how):\n\n- box: \(.box_url)\n- box SHA-256: \(.box_sha256)\n"' \
        "$pin_in" > "$out/SOURCES.md"
    ;;
push | pin)
    out="${3:?directory}"
    key="$(content_key)"
    if [ "$1" = pin ]; then
        token="$(registry_token pull)"
        lookup_key
        [ "$tag_digest" = "${4:?digest}" ] || { echo "$key no longer resolves to $4" >&2; exit 1; }
        curl -fsSL --connect-timeout 10 --max-time 60 -H "Authorization: Bearer $token" \
            "$registry/blobs/$(jq -er '.layers[] | select(.annotations["org.opencontainers.image.title"] == "chunks.json") | .digest' "$scratch/tag.json")" \
            > "$out/chunks.json"
        write_pin "$tag_digest"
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
    read_back
    ;;
*) echo "unknown command $1" >&2; exit 2 ;;
esac
