#!/usr/bin/env bash
# Drive the tag update against a sandboxed Git remote.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
set -e
at_exit 'set +e; cd "$REPO"'

git init -q --bare "$SANDBOX/remote"
git init -q "$SANDBOX/local"
cd "$SANDBOX/local"
git config user.name "Release Test"
git config user.email "release@example.invalid"
git remote add origin "$SANDBOX/remote"
for version in v0.9.1 v0.10.0 v0.12.3 v0.13.0 v0.14.0-rc1; do
    git commit -qm "$version" --allow-empty
    git tag -am "$version" "$version"
done
git push -q origin --tags

latest_is() {
    check_eq "$(git --git-dir="$SANDBOX/remote" rev-parse --verify 'refs/tags/latest^{commit}' 2>/dev/null)" \
        "$(git rev-parse "$1^{commit}")" "$2"
}

advance() {
    local output
    if ! output="$(bash "$REPO/scripts/release-latest.sh" "$1" 2>&1)"; then
        bad "updating $1 failed: $output"
    fi
}

advance v0.9.1
latest_is v0.9.1 'the first release initializes latest'
advance v0.10.0
latest_is v0.10.0 'v0.10.0 sorts numerically above v0.9.1'
advance v0.13.0
latest_is v0.13.0 'a newer minor advances latest'
advance v0.13.0
latest_is v0.13.0 'rerunning the same release keeps latest'
advance v0.12.3
latest_is v0.13.0 'an older hotfix leaves latest on v0.13.0'

if bash "$REPO/scripts/release-latest.sh" v0.14.0-rc1 > "$SANDBOX/decision" 2>&1; then
    bad 'a prerelease candidate is refused'
else
    check_contains "$(cat "$SANDBOX/decision")" 'expected a stable version tag' 'a prerelease candidate is refused'
fi
latest_is v0.13.0 'a prerelease leaves latest on the stable version'

# A prerelease tag on the current commit must not raise the comparison floor.
git tag -am 'candidate' v9.0.0-rc1 'v0.13.0^{commit}'
git push -q origin refs/tags/v9.0.0-rc1
git tag -am 'new stable' v0.13.1 'v0.14.0-rc1^{commit}'
git push -q origin refs/tags/v0.13.1
advance v0.13.1
latest_is v0.13.1 'a prerelease alias does not block a newer stable patch'

# Move the remote ref after the client reads it but before the push lands.
# The stale push must fail, then the update must re-read the newer version.
for version in v0.13.2 v0.13.3; do
    git commit -qm "$version" --allow-empty
    git tag "$version"
done
git push -q origin refs/tags/v0.13.2 refs/tags/v0.13.3
cat > .git/hooks/pre-push <<'HOOK'
#!/usr/bin/env bash
commit="$(git rev-parse refs/tags/v0.13.3)"
git --git-dir="$2" update-ref refs/tags/latest "$commit"
HOOK
chmod +x .git/hooks/pre-push
advance v0.13.2
latest_is v0.13.3 'a competing newer update wins a stale push'

# GitHub can refuse a tag update across workflow changes. A delete and a
# create at main must work when the server refuses only the in-place update.
rm .git/hooks/pre-push
mkdir -p .github/workflows
printf 'name: Changed CI\n' > .github/workflows/ci.yml
git add .github/workflows/ci.yml
git commit -qm 'change CI'
git tag v0.13.4
git push -q origin refs/tags/v0.13.4 "v0.13.3:refs/heads/main"
cat > "$SANDBOX/remote/hooks/pre-receive" <<'HOOK'
#!/bin/sh
empty=0000000000000000000000000000000000000000
while read -r old new ref; do
    if [ "$ref" = refs/tags/latest ] && [ "$old" != "$empty" ] && [ "$new" != "$empty" ]; then
        echo 'refusing to update workflow without `workflows` permission' >&2
        exit 1
    fi
done
HOOK
chmod +x "$SANDBOX/remote/hooks/pre-receive"
if bash "$REPO/scripts/release-latest.sh" v0.13.4 > "$SANDBOX/decision" 2>&1; then
    bad 'a refused update to workflows that differ from main fails'
else
    check_contains "$(cat "$SANDBOX/decision")" 'workflows differ from main' 'a refused update to workflows that differ from main fails'
fi
latest_is v0.13.3 'a refused update to different workflows leaves latest intact'

git push -q origin HEAD:refs/heads/main
advance v0.13.4
latest_is v0.13.4 'workflow permission refusal recreates latest at main'

finish release-latest
