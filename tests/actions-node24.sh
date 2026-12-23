#!/usr/bin/env bash
#
# actions-node24.sh — nothing under .github runs an action that targets a
# Node.js older than 24 (#449).
#
# GitHub has deprecated Node.js 20. An action whose action.yml says
# `using: node20` works only while the runner forces it onto Node.js 24, and
# every job that runs one is annotated, a consumer's job that calls one of our
# composite actions included.
#
# The version an action targets is in its own repository, and this test reads
# no network, so the answer is the table below: for each action used here, the
# first release whose action.yml says node24. An action the table does not name
# FAILS: read its action.yml, then add its row. A pin to a commit is judged by
# the version comment beside it, and fails without one.
#
# It cannot see the steps inside another repository's reusable workflow: those
# are that repository's to keep current.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_tool ruby 'install ruby / brew install ruby' || finish actions-node24

# scan <tree> — a line for each violation in the tree's .github, then the
# number of `uses:` read. Parsed as YAML: a `run:` block can hold text that
# looks like a `uses:` key. A function, not a here-document inside "$( )",
# which bash 3.2 misreads; the locale as in tests/ci-gates.sh.
scan() {
LC_ALL=C LANG=C ruby -E UTF-8:UTF-8 -ryaml - "$1" <<'RUBY'
root = ARGV[0]
# Read from each action.yml on 2026-12-23. nil: it has no Node.js of its own.
NODE24_SINCE = {
  "actions/cache" => [5, 0, 0],
  "actions/checkout" => [5, 0, 0],
  "actions/download-artifact" => [7, 0, 0],
  "actions/upload-artifact" => [6, 0, 0],
  "antimatter-studios/rust-fs-core" => nil,
  "oras-project/setup-oras" => [2, 0, 0],
}

def problem(uses, text, root)
  if uses.start_with?("./")
    # A local action is read as a file of its own, when it is where we look.
    dir = File.join(root, uses)
    found = uses.start_with?("./.github/") &&
            [dir, "#{dir}/action.yml", "#{dir}/action.yaml"].any? { |f| File.file?(f) }
    return found ? nil : "is a local action this test does not read"
  end
  path, ref = uses.split("@", 2)
  action = path.split("/").first(2).join("/")
  return "is not in this test's table: read its action.yml and add it" unless NODE24_SINCE.key?(action)
  since = NODE24_SINCE[action]
  return nil if since.nil?
  version = ref.to_s
  if version =~ /\A\h{40}\z/
    # YAML drops comments, so the raw text answers this one.
    lines = text.lines.select { |l| l =~ /^\s*(?:-\s+)?uses:/ && l.include?(uses) }
    named = lines.map { |l| l[/#\s*(v\d+(?:\.\d+)*)\s*$/, 1] }.uniq
    return "is pinned to a commit with no one version named beside it" if named.size != 1 || named[0].nil?
    version = named[0]
  end
  parts = version.match(/\Av(\d+)(?:\.(\d+))?(?:\.(\d+))?\z/)
  return "names no version, so its Node.js is unknown" unless parts
  # A part the tag leaves out is the newest there is.
  have = parts.captures.map { |p| p ? p.to_i : Float::INFINITY }
  return nil if (have <=> since) >= 0
  "targets a deprecated Node.js: v#{since.join('.')} is the first on Node.js 24"
end

seen = 0
Dir.glob(File.join(root, ".github", "**", "*.{yml,yaml}")).sort.each do |file|
  text = File.read(file)
  doc = YAML.load(text)
  next unless doc.is_a?(Hash)
  where = file[(root.length + 1)..-1]
  runs = doc["runs"].is_a?(Hash) ? doc["runs"] : {}
  node = runs["using"].to_s[/\Anode(\d+)\z/, 1]
  puts "#{where}: runs on node#{node}" if node && node.to_i < 24
  jobs = doc["jobs"].is_a?(Hash) ? doc["jobs"].values : []
  refs = (jobs + (jobs + [runs]).flat_map { |j| j["steps"] || [] }).map { |s| s["uses"] }.compact
  seen += refs.size
  refs.uniq.sort.each do |uses|
    why = problem(uses, text, root)
    puts "#{where}: #{uses} (used #{refs.count(uses)}x) #{why}" if why
  end
end
puts "read #{seen}"
RUBY
}

# --- The scan refuses what it exists to refuse ----------------------------
new_sandbox
bad_tree="$SANDBOX/bad"
good_tree="$SANDBOX/good"
mkdir -p "$bad_tree/.github/workflows" "$bad_tree/.github/actions/local" "$bad_tree/.github/actions/js" \
    "$good_tree/.github/workflows" "$good_tree/.github/actions/local" "$SANDBOX/empty/.github"
cat > "$bad_tree/.github/workflows/w.yaml" <<'YML'
jobs:
  call:
    uses: never/called/.github/workflows/w.yml@v1
  build:
    steps:
      - uses: actions/checkout@v4
      - uses: actions/checkout@v4
      - uses: actions/upload-artifact@v5
      - uses: actions/download-artifact@v6.0.0
      - uses: actions/cache@main
      - uses: actions/cache@0057852bfaa89a56745cba8c7296529d2fc39830 # v4.3.0
      - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09
      - uses: never/seen@v9
      - uses: ./elsewhere
YML
printf 'runs:\n  using: composite\n  steps:\n    - uses: actions/cache/restore@v4\n' \
    > "$bad_tree/.github/actions/local/action.yml"
printf 'runs:\n  using: node20\n  main: index.js\n' > "$bad_tree/.github/actions/js/action.yml"
cat > "$good_tree/.github/workflows/w.yml" <<'YML'
jobs:
  call:
    uses: antimatter-studios/rust-fs-core/.github/workflows/branch-reap.yml@main
  build:
    steps:
      - uses: actions/checkout@v5
      - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0
      - uses: actions/upload-artifact@v6.0.0
      - uses: actions/cache/save@v10
      - uses: ./.github/actions/local
      - run: |
          - uses: actions/checkout@v4
YML
printf 'runs:\n  using: composite\n  steps:\n    - run: "true"\n' > "$good_tree/.github/actions/local/action.yml"

found="$(scan "$bad_tree")"
check_eq "$?" 0 "the scan reads the tree of refused actions"
old="targets a deprecated Node.js"
w=".github/workflows/w.yaml:"
check_contains "$found" "$w actions/checkout@v4 (used 2x) $old" "an old major is refused, with its count"
check_contains "$found" "$w actions/upload-artifact@v5 (used 1x) $old" "a major that still ran on Node.js 20 is refused"
check_contains "$found" "$w actions/download-artifact@v6.0.0 (used 1x) $old" "an old full version is refused"
check_contains "$found" "$w actions/cache@main (used 1x) names no version" "a branch is refused"
check_contains "$found" "$w actions/cache@0057852bfaa89a56745cba8c7296529d2fc39830 (used 1x) $old" "a commit is judged by its comment"
check_contains "$found" "$w actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 (used 1x) is pinned" "a commit with no version is refused"
check_contains "$found" "$w never/seen@v9 (used 1x) is not in this test's table" "an unknown action is refused"
check_contains "$found" "$w never/called/.github/workflows/w.yml@v1 (used 1x) is not in" "an unknown reusable workflow is refused"
check_contains "$found" "$w ./elsewhere (used 1x) is a local action" "a local action outside .github is refused"
check_contains "$found" "local/action.yml: actions/cache/restore@v4 (used 1x) $old" "a composite action's steps are read"
check_contains "$found" "js/action.yml: runs on node20" "an action of our own on Node.js 20 is refused"
check_eq "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" 12 "and nothing else is reported"
check_eq "$(scan "$good_tree")" "read 6" "actions on Node.js 24 pass, and a run block is not read"
check_eq "$(scan "$SANDBOX/empty")" "read 0" "a tree with nothing in it says so"

# --- This repository ------------------------------------------------------
found="$(scan "$REPO")"
check_eq "$?" 0 "every file under .github parses"
count="$(printf '%s\n' "$found" | sed -n 's/^read //p')"
if [ "${count:-0}" -gt 0 ]; then ok "it read $count uses under .github"; else bad "it found no uses under .github, so it checked nothing"; fi
while IFS= read -r line; do
    case "$line" in '' | 'read '*) ;; *) bad "$line" ;; esac
done <<<"$found"

finish actions-node24
