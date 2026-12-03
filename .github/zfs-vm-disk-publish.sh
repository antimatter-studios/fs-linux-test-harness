#!/usr/bin/env bash
# Publish the sealed, checked disk once per content key, and read it back.
#
#   key DIR      print the content key and whether the registry already has it
#   push DIR KEY MANIFEST_SHA256
#                verify and push the handoff; never replace an existing tag
set -euo pipefail

repository=antimatter-studios/fs-linux-test-harness-zfs-disk
image="ghcr.io/$repository"
out="${2:?directory}"

content_key() {
    local release zfs recipe box
    release="$(ruby scripts/run-profile.rb resolve run-profiles/zfs.toml x86_64 | awk '$1 == "release" {print $2}')"
    zfs="$(sed -n 's/^zfs_version=//p' run-profiles/prepare-zfs.sh)"
    box="${BOX_SHA256:?}"
    [ -n "$release" ] && [ -n "$zfs" ]
    # The recipe is everything the disk's contents come from.
    recipe="$(cat run-profiles/prepare-zfs.sh run-profiles/zfs.toml vagrant/guest/disk-tmp.sh \
        vagrant/guest/apt-ready.sh .github/zfs-vm-disk-trial.sh .github/zfs-vm-disk-inspect.py |
        sha256sum | cut -c1-16)"
    printf 'amd64-box%s-k%s-zfs%s-r%s\n' "${box:0:16}" "${release//+/_}" "${zfs//+/_}" "$recipe"
}

registry="https://ghcr.io/v2/$repository"
token_url="https://ghcr.io/token?service=ghcr.io&scope=repository:$repository"
media_type=application/vnd.oci.image.manifest.v1+json
artifact_type=application/vnd.antimatter-studios.vm-disk.v1
layers=(
    disk.qcow2:application/vnd.antimatter-studios.qcow2
    chunks.json:application/vnd.antimatter-studios.chunk-map.v1+json
    SOURCES.md:text/markdown PACKAGES.tsv:text/tab-separated-values
    LICENSE.openzfs.txt:text/plain LICENSE.linux.txt:text/plain LICENSE.GPL-2.txt:text/plain
    SCRUB.txt:text/plain
)

sha256() { sha256sum | cut -d' ' -f1; }

registry_token() {
    curl -fsS --connect-timeout 10 --max-time 30 -u "$GITHUB_ACTOR:$GHCR_TOKEN" \
        "$token_url:$1" | jq -er '.token | strings | select(length > 0)'
}

manifest_status() {
    curl -sS --connect-timeout 10 --max-time 30 -o "$2" -w '%{http_code}' \
        -H "Authorization: Bearer $token" -H "Accept: $media_type" "$registry/manifests/$1"
}

lookup_key() {
    local status
    status="$(manifest_status "$key" "$scratch/tag.json")"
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

fetch_blob() {
    curl -fsSL --connect-timeout 10 --max-time 300 \
        -H "Authorization: Bearer $token" "$registry/blobs/$1"
}

verify_manifest() {
    local expected="$1" status actual refs blob got chunks disk
    status="$(manifest_status "$expected" "$scratch/manifest.json")"
    [ "$status" = 200 ]
    [ "sha256:$(sha256 < "$scratch/manifest.json")" = "$expected" ]
    jq -e --arg s "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" --arg a "$artifact_type" '
        .schemaVersion == 2 and .artifactType == $a and
        .annotations["org.opencontainers.image.source"] == $s and
        ([.config, .layers[]] | all(.digest | test("^sha256:[0-9a-f]{64}$")))
    ' "$scratch/manifest.json" >/dev/null
    actual="$(jq -er '.layers[] | .annotations["org.opencontainers.image.title"] + ":" + .mediaType' \
        "$scratch/manifest.json" | LC_ALL=C sort)"
    [ "$actual" = "$(printf '%s\n' "${layers[@]}" | LC_ALL=C sort)" ]
    if [ "$#" = 2 ]; then
        jq -e --slurpfile checked "$2" '
            ([.layers[] | {key: .annotations["org.opencontainers.image.title"],
                           value: {sha256: (.digest | sub("^sha256:"; "")), size}}]
             | from_entries) == $checked[0]
        ' "$scratch/manifest.json" >/dev/null
    fi
    chunks="$(jq -er '.layers[] | select(.annotations["org.opencontainers.image.title"] == "chunks.json") | .digest' "$scratch/manifest.json")"
    disk="$(jq -er '.layers[] | select(.annotations["org.opencontainers.image.title"] == "disk.qcow2") | .digest' "$scratch/manifest.json")"
    refs="$(jq -er '.config.digest, .layers[].digest' "$scratch/manifest.json")"
    for blob in $refs; do
        if [ "$blob" = "$chunks" ]; then
            fetch_blob "$blob" > "$scratch/chunks.json"
            got="$(sha256 < "$scratch/chunks.json")"
        else
            got="$(fetch_blob "$blob" | sha256)"
        fi
        [ "sha256:$got" = "$blob" ] ||
            { echo "blob $blob failed digest verification" >&2; exit 1; }
    done
    jq -e --arg digest "${disk#sha256:}" '.disk_sha256 == $digest' "$scratch/chunks.json" >/dev/null
}

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
case "$1" in
key)
    key="$(content_key)"
    token="$(registry_token pull)"
    lookup_key
    if [ -n "$tag_digest" ]; then
        verify_manifest "$tag_digest"
        echo "verified existing $image:$key ($tag_digest)"
        echo "exists=true" >> "$GITHUB_OUTPUT"
    else
        echo "exists=false" >> "$GITHUB_OUTPUT"
    fi
    echo "key=$key" >> "$GITHUB_OUTPUT"
    ;;
push)
    key="${3:?content key}"
    [[ "$key" =~ ^amd64-box[0-9a-f]{16}-k[A-Za-z0-9._-]+-zfs[A-Za-z0-9._-]+-r[0-9a-f]{16}$ ]]
    env -u GHCR_TOKEN python3 -I .github/zfs-vm-disk-bundle.py verify "$out" "${4:?manifest digest}"
    token="$(registry_token pull)"
    lookup_key
    if [ -n "$tag_digest" ]; then
        verify_manifest "$tag_digest"
        echo "verified existing $image:$key ($tag_digest)"
        exit
    fi

    export DOCKER_CONFIG="$scratch"
    printf '%s' "$GHCR_TOKEN" | oras login ghcr.io -u "$GITHUB_ACTOR" --password-stdin
    cd "$out"
    # ORAS pushes by digest when the destination has no tag.
    oras push --export-manifest "$scratch/staged.json" "$image" \
        --artifact-type "$artifact_type" \
        --annotation "org.opencontainers.image.source=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" \
        --annotation "org.opencontainers.image.revision=$GITHUB_SHA" \
        --annotation "org.opencontainers.image.description=Debian 13 amd64 test VM disk with OpenZFS. Licences and exact sources: SOURCES.md, PACKAGES.tsv and LICENSE files in this artifact." \
        --annotation "org.opencontainers.image.licenses=GPL-2.0-only AND CDDL-1.0" \
        "${layers[@]}"
    digest="sha256:$(sha256 < "$scratch/staged.json")"
    token="$(registry_token pull,push)"
    verify_manifest "$digest" layers.json

    lookup_key
    if [ -n "$tag_digest" ]; then
        verify_manifest "$tag_digest"
        echo "verified existing $image:$key ($tag_digest)"
        exit
    fi
    status="$(curl -sS --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' \
        -X PUT -H "Authorization: Bearer $token" -H "Content-Type: $media_type" \
        -H 'If-None-Match: *' --data-binary "@$scratch/manifest.json" "$registry/manifests/$key")"
    [ "$status" = 201 ] || { echo "tag creation failed (HTTP $status)" >&2; exit 1; }
    lookup_key
    [ "$tag_digest" = "$digest" ] ||
        { echo "published tag $key does not resolve to the verified digest $digest" >&2; exit 1; }
    {
        echo "published $image:$key"
        echo "manifest $digest"
        jq -r '.layers[] | "layer \(.digest) \(.size) \(.annotations["org.opencontainers.image.title"])"' "$scratch/manifest.json"
        # This probe is informational after publication.
        anonymous="$(curl -fsS --connect-timeout 10 --max-time 30 "$token_url:pull" | jq -r '.token // empty')" || anonymous=
        echo "anonymous manifest $(curl -sS --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' -I \
            ${anonymous:+-H "Authorization: Bearer $anonymous"} \
            -H "Accept: $media_type" "$registry/manifests/$digest" || true)"
    } | tee "$RUNNER_TEMP/zfs-vm-disk-published.txt"
    ;;
*) echo "unknown command $1" >&2; exit 2 ;;
esac
