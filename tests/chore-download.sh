#!/usr/bin/env bash
#
# chore-download.sh — every job gets chore from rust-fs-core's install-chore.
#
# Every way to a chore release ends at GitHub's release storage, and an outage
# of it failed CI jobs before anything under test had run (#212). The family's
# one installer, rust-fs-core's install-chore action, keeps the last tarball it
# verified and installs that in an outage; its tests over there inject the
# outage, a tampered copy and a transient error. What this repository has to
# hold is that nothing here goes around it: no workflow or action downloads a
# chore release itself, no copy of the installer comes back, every use names
# the ref the release moves, and a job that runs `chore` has installed it.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

new_sandbox
core=antimatter-studios/rust-fs-core/.github/actions/install-chore

# problems <github-dir> — what goes around the action, one line each.
problems() {
    ruby -ryaml -e '
        core = ARGV[1]
        files = Dir.glob(ARGV[0] + "/{workflows,actions/*}/*.{yml,yaml}").sort
        files.each do |f|
            name = f.delete_prefix(ARGV[0] + "/")
            puts "#{name} is a copy of the installer" if name.include?("install-chore/")
            doc = YAML.load(File.read(f)) || {}
            lists = (doc["jobs"] || {}).map { |id, job| [id, job["steps"] || []] }
            lists << ["action", (doc["runs"] || {})["steps"] || []]
            lists.each do |id, steps|
                installed = false
                steps.each do |step|
                    uses, run = step["uses"].to_s, step["run"].to_s
                    run = run.lines.reject { |l| l =~ /^\s*#/ }.join
                    if uses.include?("install-chore")
                        installed = true
                        puts "#{name} #{id} uses #{uses}" unless uses == core + "@latest"
                    end
                    puts "#{name} #{id} downloads a chore release itself" if run =~ %r{chore/releases/|antimatter-studios/chore\b}
                    puts "#{name} #{id} runs chore before installing it" if run =~ /^\s*chore\s/ && !installed
                end
            end
        end
    ' "$1" "$core"
}

check_eq "$(problems "$REPO/.github")" "" "every job gets chore from $core@latest"
uses="$(grep -c "uses: $core@latest" "$REPO/.github/workflows/ci.yml")"
check_eq "$((uses >= 6))" 1 "ci.yml installs chore in $uses jobs"

# The check refuses each way around the action, in a workflow of its own.
# refused <case> <what it says> <steps...>
refused() {
    local dir="$SANDBOX/$1/workflows"
    mkdir -p "$dir"
    printf 'jobs:\n  j:\n    steps:\n%s\n' "$3" > "$dir/w.yml"
    check_contains "$(problems "$SANDBOX/$1")" "$2" "$1 is refused"
}
refused raw-download "downloads a chore release itself" \
    '      - run: curl -fsSL https://github.com/antimatter-studios/chore/releases/download/v1/x | tar xz'
refused gh-download "downloads a chore release itself" \
    '      - run: gh release download -R antimatter-studios/chore'
refused pinned-ref "uses $core@v0.7.1" "      - uses: $core@v0.7.1"
refused own-copy "uses ./.github/actions/install-chore" '      - uses: ./.github/actions/install-chore'
refused not-installed "runs chore before installing it" '      - run: chore check'
mkdir -p "$SANDBOX/vendored/actions/install-chore"
printf 'runs: {using: composite, steps: []}\n' > "$SANDBOX/vendored/actions/install-chore/action.yml"
check_contains "$(problems "$SANDBOX/vendored")" "is a copy of the installer" "vendored is refused"

finish chore-download
