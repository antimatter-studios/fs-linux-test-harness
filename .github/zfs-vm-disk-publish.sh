#!/usr/bin/env bash
# Publish the sealed, checked disk once per content key, and read it back.
#
#   key DIR      print the content key and whether the registry already has it
#   push DIR     push DIR's files under the key; never replace an existing tag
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
        vagrant/guest/apt-ready.sh .github/zfs-vm-disk-trial.sh | sha256sum | cut -c1-16)"
    printf 'amd64-box%s-k%s-zfs%s-r%s\n' "${box:0:16}" "${release//+/_}" "${zfs//+/_}" "$recipe"
}

# HTTP status of the tag's manifest. Only a clear 404 means it is free.
tag_status() {
    local token
    token="$(curl -fsS -u "$GITHUB_ACTOR:$GHCR_TOKEN" \
        "https://ghcr.io/token?service=ghcr.io&scope=repository:$repository:pull" | jq -er .token)" ||
        { echo unreadable; return; }
    curl -sS -o /dev/null -w '%{http_code}' -I \
        -H "Authorization: Bearer $token" -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
        "https://ghcr.io/v2/$repository/manifests/$1"
}

case "$1" in
key)
    key="$(content_key)"
    status="$(tag_status "$key")"
    echo "key=$key" >> "$GITHUB_OUTPUT"
    echo "content key $key: registry answered $status"
    case "$status" in
        404) echo "exists=false" >> "$GITHUB_OUTPUT" ;;
        200) echo "exists=true" >> "$GITHUB_OUTPUT" ;;
        # GHCR answers a token request or manifest for a package that does not
        # exist yet with a refusal; the push below still checks the tag again.
        401 | 403 | unreadable) echo "exists=false" >> "$GITHUB_OUTPUT" ;;
        *) echo "could not tell whether $key exists" >&2; exit 1 ;;
    esac
    ;;
push)
    key="$(content_key)"
    export DOCKER_CONFIG
    DOCKER_CONFIG="$(mktemp -d)"
    trap 'rm -rf "$DOCKER_CONFIG"' EXIT
    printf '%s' "$GHCR_TOKEN" | oras login ghcr.io -u "$GITHUB_ACTOR" --password-stdin
    cd "$out"
    if digest="$(oras resolve "$image:$key" 2>/dev/null)"; then
        echo "refusing to replace $image:$key ($digest)" >&2
        exit 1
    fi
    oras push "$image:$key" \
        --artifact-type application/vnd.antimatter-studios.vm-disk.v1 \
        --annotation "org.opencontainers.image.source=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" \
        --annotation "org.opencontainers.image.revision=$GITHUB_SHA" \
        --annotation "org.opencontainers.image.description=Debian 13 amd64 test VM disk with OpenZFS. Licences and exact sources: SOURCES.md, PACKAGES.tsv and LICENSE files in this artifact." \
        --annotation "org.opencontainers.image.licenses=GPL-2.0-only AND CDDL-1.0" \
        disk.qcow2:application/vnd.antimatter-studios.qcow2 \
        chunks.json:application/vnd.antimatter-studios.chunk-map.v1+json \
        SOURCES.md:text/markdown PACKAGES.tsv:text/tab-separated-values \
        LICENSE.openzfs.txt:text/plain LICENSE.linux.txt:text/plain LICENSE.GPL-2.txt:text/plain \
        SCRUB.txt:text/plain
    digest="$(oras resolve "$image:$key")"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
    # Read it back by digest: the manifest, then the disk as a stream.
    oras manifest fetch --output manifest.json "$image@$digest"
    [ "sha256:$(sha256sum < manifest.json | cut -d' ' -f1)" = "$digest" ]
    jq -e --arg s "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" \
        '.annotations["org.opencontainers.image.source"] == $s' manifest.json >/dev/null
    layer="$(jq -er '.layers[] | select(.mediaType == "application/vnd.antimatter-studios.qcow2") | .digest' manifest.json)"
    [ "$layer" = "sha256:$(jq -er .disk_sha256 chunks.json)" ]
    for layer in $(jq -er '.layers[].digest' manifest.json); do
        got="sha256:$(oras blob fetch --output - "$image@$layer" | sha256sum | cut -d' ' -f1)"
        [ "$got" = "$layer" ] || { echo "$layer read back as $got" >&2; exit 1; }
    done
    {
        echo "published $image:$key"
        echo "manifest $digest"
        jq -r '.layers[] | "layer \(.digest) \(.size) \(.annotations["org.opencontainers.image.title"])"' manifest.json
        # An anonymous reader is what the harness is, so say whether one can.
        anonymous="$(curl -sS "https://ghcr.io/token?service=ghcr.io&scope=repository:$repository:pull" | jq -r '.token // empty')"
        echo "anonymous manifest $(curl -sS -o /dev/null -w '%{http_code}' -I ${anonymous:+-H "Authorization: Bearer $anonymous"} \
            -H 'Accept: application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/$repository/manifests/$digest")"
    } | tee "$RUNNER_TEMP/zfs-vm-disk-published.txt"
    ;;
*) echo "unknown command $1" >&2; exit 2 ;;
esac
