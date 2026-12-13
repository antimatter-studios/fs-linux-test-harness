#!/usr/bin/env bash
#
# ci-concurrency.sh — every commit on main gets a whole run.
#
# With `cancel-in-progress: true` for every event, a merge cancelled the run
# of the merge before it, and ci-ok went red on jobs that were cancelled, not
# broken: a red mark on a commit nobody finished testing. GitHub also keeps one
# pending run per concurrency group, so a third merge cancels a second one still
# queued even with cancelling off. So a push is a group of its own, keyed by its
# commit, and only a pull request's superseded run is cancelled.
#
# Not a pull request titled "red:" either (agent-core v8). It holds only its
# failing test and its run is the red evidence, so the push that adds the fix
# must not cancel it. Each push to it is a group of its own commit, for the
# same pending-run reason as a push to main, and none is cancelled.
#
# NOT A DRAFT RUN AND THE PROMOTED RUN OF ONE HEAD (#411). A pull request that
# is force-pushed while a draft and marked ready in the same second gets two
# runs for one head: a draft one, whose every job skips, and the promoted one,
# which is what runs the suite. On #407 the draft run was the later one and
# cancelled the promoted run, so the head held a cancelled run and a skipped
# run, neither of which ran a job, and the pull request read CLEAN. So the
# group is keyed by whether the run is a draft's, and the two never meet: the
# draft run cannot cancel the promoted run, and the promoted run cannot cancel
# the draft's. Within one state a superseded run is still cancelled, which is
# what a second push earns.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for wf in ci.yml macos-host.yml; do
    block="$(awk '/^concurrency:/{f=1;next} f&&/^[^ ]/{exit} f{sub(/^[ \t]+/,""); print}' "$REPO/.github/workflows/$wf")"
    check_contains "$block" "cancel-in-progress: \${{ github.event_name == 'pull_request' && !startsWith(github.event.pull_request.title, 'red:') }}" \
        "$wf cancels only a pull request's superseded run, never a red: pull request's"
    check_contains "$block" "github.event.pull_request.number || github.sha" \
        "$wf gives each push a concurrency group of its own"
    check_contains "$block" "startsWith(github.event.pull_request.title, 'red:') && format('-red-{0}', github.event.pull_request.head.sha) || ''" \
        "$wf gives each push to a red: pull request a group of its own commit"
done

# The group and cancel-in-progress fields above are read as the expressions
# they are, for the runs that raced on #407, and asked whether one cancels the
# other. A group keyed by the pull request alone puts a draft run and the
# promoted run of one head together, and the later one takes the earlier one
# down; this is the check that would have failed on #407.
require_tool ruby 'install ruby / brew install ruby' || { finish ci-concurrency; exit 1; }

# The Ruby is a here-document in a function, not inside "$( )": bash 3.2
# (macOS) reads quotes in a here-document within a command substitution, so one
# apostrophe in a Ruby comment there ends the file early.
concurrency_ruby() {
LC_ALL=C LANG=C ruby -E UTF-8:UTF-8 -ryaml -rstrscan - "$REPO/.github" <<'RUBY'
github = ARGV[0]

# The values GitHub calls false in an expression: false, null, 0 and ''.
def truthy?(value)
  value != false && !value.nil? && value != 0 && value != ""
end

# GitHub compares two strings without case, a number to a number as numbers,
# and null to nothing but null; anything of another type is unequal.
def same?(left, right)
  return left.nil? && right.nil? if left.nil? || right.nil?
  return left.to_s.downcase == right.to_s.downcase if left.is_a?(String) || right.is_a?(String)
  left == right
end

def ok(msg) puts "ok\t#{msg}" end
def bad(msg) puts "bad\t#{msg}" end
def check(cond, msg) cond ? ok(msg) : bad(msg) end

TOKEN = /\|\||&&|==|!=|<=|>=|<|>|!|\(|\)|,|'(?:[^']|'')*'|\d+(?:\.\d+)?|[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*/

# A GitHub Actions expression, read far enough for the two concurrency fields:
# ||, &&, ==, !=, <, >, !, parentheses, string and number literals, property
# paths, startsWith() and format(). Anything else is refused by name, never
# guessed.
class GithubExpression
  def initialize(text, context)
    @text = text
    @context = context
    @tokens = tokenize(text)
    @pos = 0
  end

  def value
    result = parse_or
    leftover = @tokens[@pos..]
    raise "#{@text}: unread #{leftover.join(' ')}" unless leftover.empty?
    result
  end

  private

  def tokenize(text)
    scanner = StringScanner.new(text)
    tokens = []
    until scanner.eos?
      next if scanner.skip(/\s+/)
      token = scanner.scan(TOKEN)
      raise "#{text}: cannot read #{scanner.rest}" if token.nil?
      tokens << token
    end
    tokens
  end

  def peek
    @tokens[@pos]
  end

  def take
    token = @tokens[@pos]
    raise "#{@text}: expression ended early" if token.nil?
    @pos += 1
    token
  end

  def parse_or
    left = parse_and
    while peek == "||"
      take
      right = parse_and
      left = truthy?(left) ? left : right
    end
    left
  end

  def parse_and
    left = parse_equality
    while peek == "&&"
      take
      right = parse_equality
      left = truthy?(left) ? right : left
    end
    left
  end

  def parse_equality
    left = parse_comparison
    while %w[== !=].include?(peek)
      operator = take
      right = parse_comparison
      equal = same?(left, right)
      left = operator == "==" ? equal : !equal
    end
    left
  end

  def parse_comparison
    left = parse_not
    while %w[< <= > >=].include?(peek)
      operator = take
      right = parse_not
      order = left.to_f <=> right.to_f
      left = case operator
             when "<" then order.negative?
             when "<=" then order <= 0
             when ">" then order.positive?
             else order >= 0
             end
    end
    left
  end

  def parse_not
    if peek == "!"
      take
      return !truthy?(parse_not)
    end
    parse_primary
  end

  def parse_primary
    token = take
    case token
    when "("
      result = parse_or
      raise "#{@text}: missing )" unless take == ")"
      result
    when /\A'/
      token[1..-2].gsub("''", "'")
    when /\A\d/
      token.include?(".") ? token.to_f : token.to_i
    when "true" then true
    when "false" then false
    when "null" then nil
    when /\A[A-Za-z_]/
      return lookup(token) unless peek == "("
      take
      args = peek == ")" ? [] : parse_arguments
      raise "#{@text}: missing ) after #{token}" unless take == ")"
      call(token, args)
    else
      raise "#{@text}: unexpected #{token.inspect}"
    end
  end

  def parse_arguments
    args = []
    loop do
      args << parse_or
      break unless peek == ","
      take
    end
    args
  end

  def call(name, args)
    case name
    when "startsWith"
      args[0].to_s.start_with?(args[1].to_s)
    when "format"
      # {0} is the first argument after the format string.
      args[0].to_s.gsub(/\{\{|\}\}|\{(\d+)\}/) do |match|
        if match == "{{" then "{"
        elsif match == "}}" then "}"
        else args[match[1..-2].to_i + 1].to_s
        end
      end
    else
      raise "#{@text}: #{name}() is not a function this test reads"
    end
  end

  def lookup(path)
    path.split(".").reduce(@context) do |value, step|
      value.is_a?(Hash) ? value[step] : nil
    end
  end
end

# The two runs #407 held on head 0661a5ea: a force-push while the pull request
# was a draft, and its ready_for_review, in the same second.
HEAD = "0661a5ea0a51a23e40b6241ddc88db29ee82f76c"
LATER = "0c34d9a1b7f2e6c05a8d4e3f19b7c2d6a08e5f41"

def pull_request(workflow, action, head, draft, title = "fix: the guest stops when it is asked")
  { "github" => {
    "workflow" => workflow,
    "event_name" => "pull_request",
    "event" => {
      "action" => action,
      "pull_request" => {
        "number" => 407,
        "draft" => draft,
        "title" => title,
        "head" => { "sha" => head },
      },
    },
    "ref" => "refs/pull/407/merge",
    "ref_type" => "branch",
    "sha" => head,
  } }
end

def push_to_main(workflow, head)
  { "github" => {
    "workflow" => workflow,
    "event_name" => "push",
    "event" => { "before" => LATER, "after" => head },
    "ref" => "refs/heads/main",
    "ref_type" => "branch",
    "sha" => head,
  } }
end

# A group is a string with expressions in it: everything outside ${{ }} is
# literal, and each expression is its value.
def template(text, context)
  text.gsub(/\$\{\{(.*?)\}\}/m) { GithubExpression.new(Regexp.last_match(1), context).value.to_s }
end

# What a run's concurrency entry comes to: the group it joins, and whether it
# asks GitHub to cancel the run already in that group.
def run(concurrency, context)
  cancel = concurrency.fetch("cancel-in-progress")
  if cancel.is_a?(String)
    whole = /\A\s*\$\{\{(.*)\}\}\s*\z/m.match(cancel)
    cancel = whole ? GithubExpression.new(whole[1], context).value : template(cancel, context)
  end
  {
    "group" => template(concurrency.fetch("group").to_s, context),
    "cancel" => truthy?(cancel),
  }
end

# A run cancels the one before it in its group only when it asks to.
def cancels?(newer, older)
  newer["cancel"] && newer["group"] == older["group"]
end

%w[ci.yml macos-host.yml].each do |wf|
  doc = YAML.load_file(File.join(github, "workflows", wf))
  concurrency = doc.fetch("concurrency")
  name = doc["name"] || wf

  # The two runs of one head: the force-push that made it while the pull
  # request was a draft, and the ready_for_review that promoted it.
  draft = run(concurrency, pull_request(name, "synchronize", HEAD, true))
  promoted = run(concurrency, pull_request(name, "ready_for_review", HEAD, false))
  check draft["group"] != promoted["group"],
        "#{wf}: a draft run and the promoted run of one head join different groups (#{draft['group']} and #{promoted['group']})"
  check !cancels?(draft, promoted),
        "#{wf}: the draft run of a head does not cancel its promoted run"
  check !cancels?(promoted, draft),
        "#{wf}: the promoted run of a head does not cancel its draft run"

  # A promoted push of the same head (a force-push that keeps the commit) is
  # not the draft run's neighbour either: the group is keyed by the draft
  # state, not by the event that started the run.
  pushed = run(concurrency, pull_request(name, "synchronize", HEAD, false))
  check draft["group"] != pushed["group"],
        "#{wf}: a promoted push of a head joins no draft run's group"

  # Still cancelled, or every push would leave a run behind: a second push to a
  # promoted pull request cancels the run of the head before it, and so does a
  # second push to a draft one.
  first = run(concurrency, pull_request(name, "synchronize", HEAD, false))
  second = run(concurrency, pull_request(name, "synchronize", LATER, false))
  check cancels?(second, first),
        "#{wf}: a newer push cancels the superseded run of a promoted pull request"
  draft_first = run(concurrency, pull_request(name, "synchronize", HEAD, true))
  draft_second = run(concurrency, pull_request(name, "synchronize", LATER, true))
  check cancels?(draft_second, draft_first),
        "#{wf}: a newer push cancels the superseded run of a draft pull request"

  # What all of this sits on, unchanged: a red: pull request keeps a group of
  # its own commit, and a push to main a group of its own, and neither is
  # cancelled.
  red = "red: the guest stops when it is asked"
  red_first = run(concurrency, pull_request(name, "synchronize", HEAD, false, red))
  red_second = run(concurrency, pull_request(name, "synchronize", LATER, false, red))
  check red_first["group"] != red_second["group"],
        "#{wf}: each push to a red: pull request joins a group of its own commit"
  check !cancels?(red_second, red_first),
        "#{wf}: a push to a red: pull request cancels nothing"
  main_first = run(concurrency, push_to_main(name, HEAD))
  main_second = run(concurrency, push_to_main(name, LATER))
  check main_first["group"] != main_second["group"],
        "#{wf}: each push to main joins a group of its own commit"
  check !cancels?(main_second, main_first),
        "#{wf}: a push to main cancels nothing"
end
RUBY
}

results="$(concurrency_ruby 2>&1)"
while IFS="$(printf '\t')" read -r verdict what; do
    case "$verdict" in
        ok) ok "$what" ;;
        bad) bad "$what" ;;
        *) bad "ruby: $verdict $what" ;;
    esac
done <<<"$results"

finish ci-concurrency
