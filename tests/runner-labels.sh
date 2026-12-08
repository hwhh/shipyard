#!/usr/bin/env bash
set -euo pipefail

# Every self-hosted runs-on must name a lane label, or it can land on any runner registered to the
# repo (e.g. a fresh review slot with no Docker). ci-fresh stays confined to the files that own it.
# A lint against mistakes in this repo's own files, not a security boundary: a PR can edit this test,
# and pr-ready already requires owner approval for workflow changes. Anything it cannot read fails closed.

root="${RUNNER_LABELS_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
lanes='ci-fresh|onprem|mac-notify|macos'
fresh_owners='.github/workflows/pr-ci.yml|.github/workflows/pr-review.yml|.github/workflows/prepare-build-source.yml'

# Parsed with Psych, not matched as text: YAML has too many equivalent spellings of a label list.
# Usage: ruby -e "$check_ruby" LANES NAME < FILE (stdin: CI's ruby runs in a container that cannot see the checkout);
# prints one line per unscoped self-hosted runs-on.
IFS= read -r -d '' check_ruby <<'RB' || true
require "json"
require "psych"
lanes, name, fresh_ok = ARGV
lane_list = lanes.split("|")
begin
  doc = Psych.parse($stdin.read, filename: name)
rescue Psych::SyntaxError => e
  warn "#{name}: YAML parse failed: #{e.message}"
  exit 1
end
root = doc.root
exit 0 unless root.is_a?(Psych::Nodes::Mapping)
begin
  data = doc.to_ruby
rescue Psych::Exception => e
  warn "#{name}: unsupported YAML: #{e.message}"
  exit 1
end
on = data.is_a?(Hash) ? (data["on"] || data[true]) : nil
# Each event that declares an input supplies its own default: check every one, never a merged view.
defaults = Hash.new { |h, k| h[k] = [] }
%w[workflow_call workflow_dispatch].each do |ev|
  found = on.is_a?(Hash) && on[ev].is_a?(Hash) ? on[ev]["inputs"] : nil
  next unless found.is_a?(Hash)
  found.each { |input, spec| defaults[input] << (spec.is_a?(Hash) ? spec["default"] : nil) }
end

# The only runs-on expression shapes this guard resolves; any other expression fails closed.
SINGLE = /\A\$\{\{\s*fromJSON\(\s*inputs\.([\w-]+)\s*\)\s*\}\}\z/i
FALLBACK = /\A\$\{\{\s*fromJSON\(\s*inputs\.([\w-]+)\s*!=\s*''\s*&&\s*inputs\.\1\s*\|\|\s*inputs\.([\w-]+)\s*\)\s*\}\}\z/i
LITERAL = /\A\$\{\{\s*fromJSON\('([^']*)'\)\s*\}\}\z/i
# A list made only of these can still match a self-hosted runner, so it needs a lane label too.
SELF_HOSTED_DEFAULTS = %w[self-hosted linux windows macos x64 arm arm64 ci]

def pairs(node)
  return [] unless node.is_a?(Psych::Nodes::Mapping)
  node.children.each_slice(2).to_a
end

# Any key other than a plain scalar (an alias, a complex key) hides what it names: fail closed.
def bad_key(node)
  pairs(node).map(&:first).find { |k| !k.is_a?(Psych::Nodes::Scalar) }
end

status = 0
# ci-fresh-vm is reserved for consumer gates; Shipyard's own CI runs on GitHub-hosted runners, so its own
# workflows and templates may not name it.
if JSON.generate(data).downcase.include?("ci-fresh-vm")
  puts "#{name}: ci-fresh-vm is reserved for consumer gates"
  status = 1
end
# Plain labels only: an expression or non-string inside a list or labels: cannot be checked statically.
def plain?(v)
  v.is_a?(String) && !v.include?("${{")
end

# A runs-on value the guard can check: a plain label, a non-empty list of them, or {labels: <those>}.
def shape(v)
  return [v] if plain?(v)
  return v if v.is_a?(Array) && !v.empty? && v.all? { |l| plain?(l) }
  return shape(v["labels"]) if v.is_a?(Hash) && v.keys == ["labels"] && !v["labels"].is_a?(Hash)
  nil
end

if (k = bad_key(root))
  puts "#{name}:#{k.start_line + 1}: top-level keys must be plain scalars (no alias)"
  status = 1
end
pairs(root).each do |k, jobs|
  next unless k.respond_to?(:value) && k.value == "jobs"
  if (bk = bad_key(jobs))
    puts "#{name}:#{bk.start_line + 1}: job keys must be plain scalars (no alias)"
    status = 1
  end
  unless jobs.is_a?(Psych::Nodes::Mapping)
    puts "#{name}:#{k.start_line + 1}: jobs must be a plain mapping (no alias or tag)"
    status = 1
    next
  end
  pairs(jobs).each do |job_key, job|
    unless job.is_a?(Psych::Nodes::Mapping)
      puts "#{name}:#{job_key.start_line + 1}: job #{job_key.respond_to?(:value) ? job_key.value : "?"} must be a plain mapping (no alias or tag)"
      status = 1
      next
    end
    if (bk = bad_key(job))
      puts "#{name}:#{bk.start_line + 1}: job keys must be plain scalars (no alias)"
      status = 1
    end
    pairs(job).each do |key, node|
      next unless key.respond_to?(:value) && key.value == "runs-on"
      line = key.start_line + 1
      problems = []
      lists = []
      begin
        value = node.to_ruby
      rescue Psych::Exception => e
        puts "#{name}:#{line}: runs-on the guard cannot read (#{e.class}): fix the YAML or write the labels inline"
        status = 1
        next
      end
      add_defaults = lambda do |input, blank_selects_other|
        problems << "runs-on input #{input} is not declared" if defaults[input].empty?
        defaults[input].each do |d|
          if d.nil?
            problems << "runs-on input #{input} has no default"
          elsif d.to_s.strip.empty?
            problems << "runs-on input #{input} has a blank default" unless blank_selects_other
          elsif d.to_s.include?("${{")
            problems << "runs-on input #{input} default is an expression the guard cannot check"
          elsif (s = shape(begin JSON.parse(d.to_s) rescue d.to_s end))
            lists << s
          else
            problems << "runs-on input #{input} default is not a label list: #{d}"
          end
        end
      end
      if !(value.is_a?(String) && value.include?("${{"))
        if (s = shape(value))
          lists << s
        else
          problems << "unsupported runs-on form (use a plain label list, {labels: [...]}, or an allowed fromJSON expression): #{value.inspect}"
        end
      elsif (m = value.match(FALLBACK))
        add_defaults.call(m[1], true)
        add_defaults.call(m[2], false)
      elsif (m = value.match(SINGLE))
        add_defaults.call(m[1], false)
      elsif (m = value.match(LITERAL))
        s = begin shape(JSON.parse(m[1])) rescue nil end
        s ? lists << s : problems << "runs-on literal is not a JSON label list: #{m[1]}"
      else
        problems << "unsupported runs-on expression (use fromJSON(inputs.X), fromJSON(inputs.A != '' && inputs.A || inputs.B) or a literal fromJSON('[...]')): #{value}"
      end
      lists.each do |v|
        list = v.map(&:to_s)
        self_hosted = list.any? { |l| l.casecmp?("self-hosted") } ||
          (!list.empty? && list.all? { |l| SELF_HOSTED_DEFAULTS.include?(l.downcase) })
        problems << "ci-fresh is reserved for the workflows in fresh_owners" if fresh_ok != "1" && list.any? { |l| l.casecmp?("ci-fresh") }
        if list.any? { |label| label.casecmp?("ci-deploy-vm-02") }
          unless list.map(&:downcase).sort == %w[ci-deploy-vm-02 self-hosted]
            problems << "02 jobs require exactly self-hosted and ci-deploy-vm-02"
          end
          next
        end
        next unless self_hosted
        next if list.any? { |l| lane_list.any? { |lane| l.casecmp?(lane) } }
        problems << "self-hosted runs-on without a lane label (#{lanes}): #{list.join(" ")}"
      end
      problems.each { |pr| puts "#{name}:#{line}: #{pr}" }
      status = 1 unless problems.empty?
    end
  end
end
exit status
RB

check_root() {
  local base="$1" file name out fresh_ok status=0
  for file in "$base"/.github/workflows/*.yml "$base"/.github/workflows/*.yaml \
    "$base"/templates/*.yml "$base"/templates/*.yaml; do
    [ -f "$file" ] || continue
    name="${file#"$base"/}"
    case "|$fresh_owners|" in *"|$name|"*) fresh_ok=1 ;; *) fresh_ok=0 ;; esac
    out=$(ruby -e "$check_ruby" "$lanes" "$name" "$fresh_ok" < "$file") || status=1
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [[ $fresh_ok = 0 ]]; then
      while IFS=: read -r n _; do
        echo "$name:$n: ci-fresh is reserved for $fresh_owners" >&2
        status=1
      done < <(grep -n 'ci-fresh' "$file" || true)
    fi
  done
  return "$status"
}

if [ -z "${RUNNER_LABELS_ROOT:-}" ]; then
  # Self-tests against fixtures, then the real tree.
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/shipyard-runner-labels.XXXXXX")"
  trap 'rm -rf -- "$tmp"' EXIT
  expect_fail() {
    local want="$1" out
    if out=$(RUNNER_LABELS_ROOT="$tmp" bash "$0" 2>&1); then
      echo "runner-labels accepted a bad fixture ($want)" >&2
      exit 1
    fi
    printf '%s\n' "$out" | grep -F -- "$want" >/dev/null || { echo "expected '$want' in: $out" >&2; exit 1; }
  }
  mkdir -p "$tmp/.github/workflows" "$tmp/templates"
  release="$tmp/.github/workflows/release.yml"
  printf 'jobs:\n  publish:\n    runs-on: [self-hosted, ci-review, ci-deploy-vm-02]\n' > "$release"
  expect_fail '02 jobs require exactly'
  rm "$release"

  printf 'jobs:\n  a:\n    runs-on: [self-hosted, linux, x64]\n' > "$tmp/.github/workflows/bare.yml"
  expect_fail '.github/workflows/bare.yml:3:'
  rm "$tmp/.github/workflows/bare.yml"

  printf 'jobs:\n  a:\n    runs-on:\n      - self-hosted\n      - linux\n      - x64\n' > "$tmp/.github/workflows/block.yml"
  expect_fail '.github/workflows/block.yml:3:'
  rm "$tmp/.github/workflows/block.yml"

  printf 'jobs:\n  a:\n    runs-on: [self-hosted, linux, x64]\n' > "$tmp/.github/workflows/bare.yaml"
  expect_fail '.github/workflows/bare.yaml:3:'
  rm "$tmp/.github/workflows/bare.yaml"

  printf 'jobs:\n  a:\n    runs-on: [self-hosted, ci-fresh]\n' > "$tmp/templates/other.yml"
  expect_fail 'templates/other.yml:3: ci-fresh is reserved'
  rm "$tmp/templates/other.yml"

  printf 'on:\n  workflow_call:\n    inputs:\n      r:\n        type: string\n        default: '"'"'["self-hosted","linux"]'"'"'\njobs:\n  a:\n    runs-on: ${{ fromJSON(inputs.r) }}\n' > "$tmp/.github/workflows/dflt.yml"
  expect_fail '.github/workflows/dflt.yml:9:'
  rm "$tmp/.github/workflows/dflt.yml"

  printf 'on:\n  workflow_call:\n    inputs:\n      a:\n        type: string\n        default: ""\n      b:\n        type: string\n        default: '"'"'["self-hosted","linux"]'"'"'\njobs:\n  j:\n    runs-on: ${{ fromJSON(inputs.a != '"''"' && inputs.a || inputs.b) }}\n' > "$tmp/.github/workflows/compound.yml"
  expect_fail '.github/workflows/compound.yml:12:'
  rm "$tmp/.github/workflows/compound.yml"

  inp() { printf 'on:\n  workflow_call:\n    inputs:\n      x:\n        type: string\n%bjobs:\n  j:\n    runs-on: %s\n' "$1" "$2"; }
  inp "        default: self-hosted\n" '${{ inputs.x }}' > "$tmp/.github/workflows/plain.yml"
  expect_fail '.github/workflows/plain.yml:9:'
  rm "$tmp/.github/workflows/plain.yml"
  inp "        default: '[\"self-hosted\",\"linux\"]'\n" '${{ fromjson(inputs.x) }}' > "$tmp/.github/workflows/lower.yml"
  expect_fail '.github/workflows/lower.yml:9:'
  rm "$tmp/.github/workflows/lower.yml"
  inp "" '${{ fromJSON(inputs.x) }}' > "$tmp/.github/workflows/nodefault.yml"
  expect_fail '.github/workflows/nodefault.yml:8:'
  rm "$tmp/.github/workflows/nodefault.yml"
  printf 'jobs:\n  a:\n    strategy:\n      matrix:\n        r: [[self-hosted, linux]]\n    runs-on: ${{ matrix.r }}\n' > "$tmp/.github/workflows/matrix.yml"
  expect_fail '.github/workflows/matrix.yml:6:'
  rm "$tmp/.github/workflows/matrix.yml"
  printf 'x: &l [self-hosted, linux]\njobs:\n  a:\n    runs-on: *l\n' > "$tmp/.github/workflows/alias.yml"
  expect_fail '.github/workflows/alias.yml'
  rm "$tmp/.github/workflows/alias.yml"

  # Shapes the guard cannot resolve fail closed; each event's own input default is checked.
  for expr in \
    '${{ fromJSON(inputs.x || toJSON(matrix.r)) }}' \
    "\${{ github.event_name == 'push' && fromJSON(vars.RUNNERS) || fromJSON(inputs.x) }}" \
    "\${{ inputs.x == 'macos' && 'macos-latest' || fromJSON('[\"self-hosted\",\"linux\"]') }}" \
    "\${{ fromJSON('[\"self-hosted\",\"linux\"]') || fromJSON('[\"macos\"]') }}"; do
    inp "        default: '[\"ubuntu-latest\"]'\n" "$expr" > "$tmp/.github/workflows/shape.yml"
    expect_fail '.github/workflows/shape.yml:9:'
  done
  rm "$tmp/.github/workflows/shape.yml"
  printf 'on:\n  workflow_call:\n    inputs:\n      x:\n        type: string\n        default: '"'"'["self-hosted","linux"]'"'"'\n  workflow_dispatch:\n    inputs:\n      x:\n        type: string\n        default: '"'"'["self-hosted","onprem"]'"'"'\njobs:\n  j:\n    runs-on: ${{ fromJSON(inputs.x) }}\n' > "$tmp/.github/workflows/events.yml"
  expect_fail '.github/workflows/events.yml:14:'
  rm "$tmp/.github/workflows/events.yml"
  # Expressions hidden inside a list or labels:, aliased jobs, groups and escaped ci-fresh all fail closed.
  for ro in '["${{ inputs.x }}"]' '["${{ inputs.x }}", linux]' '{ labels: "${{ inputs.x }}" }' '{ labels: ["${{ inputs.x }}"] }' '{ group: Default }'; do
    inp "        default: self-hosted\n" "$ro" > "$tmp/.github/workflows/hidden.yml"
    expect_fail '.github/workflows/hidden.yml:9:'
  done
  rm "$tmp/.github/workflows/hidden.yml"
  printf 'on: push\njobs:\n  a:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        include:\n          - &j\n            runs-on: [self-hosted, linux]\n            steps: [{run: echo}]\n    steps: [{run: echo}]\n  b: *j\n' > "$tmp/.github/workflows/jobalias.yml"
  expect_fail '.github/workflows/jobalias.yml:12:'
  rm "$tmp/.github/workflows/jobalias.yml"
  printf 'jobs:\n  a:\n    runs-on: [self-hosted, "ci\\u002dfresh"]\n' > "$tmp/.github/workflows/escaped.yml"
  expect_fail '.github/workflows/escaped.yml:3:'
  rm "$tmp/.github/workflows/escaped.yml"

  # Alias keys, expression or object defaults, and a bare shared ci label all fail closed.
  printf 'name: &k jobs\n*k :\n  a:\n    runs-on: [self-hosted, linux]\n' > "$tmp/.github/workflows/jobsalias.yml"
  expect_fail '.github/workflows/jobsalias.yml:2:'
  rm "$tmp/.github/workflows/jobsalias.yml"
  printf 'jobs:\n  a:\n    env: { K: &ro runs-on }\n    *ro : [self-hosted, linux, x64]\n' > "$tmp/.github/workflows/aliaskey.yml"
  expect_fail '.github/workflows/aliaskey.yml:4:'
  rm "$tmp/.github/workflows/aliaskey.yml"
  for dflt in '${{ vars.CI_RUNS_ON }}' "'{\"group\":\"Default\"}'"; do
    inp "        default: $dflt\n" '${{ fromJSON(inputs.x) }}' > "$tmp/.github/workflows/odd.yml"
    expect_fail '.github/workflows/odd.yml:9:'
  done
  rm "$tmp/.github/workflows/odd.yml"
  printf 'jobs:\n  a:\n    runs-on: [linux, x64, ci]\n' > "$tmp/.github/workflows/shared.yml"
  expect_fail '.github/workflows/shared.yml:3:'
  rm "$tmp/.github/workflows/shared.yml"

  printf 'jobs:\n  a:\n    runs-on: [linux, x64]\n' > "$tmp/.github/workflows/nolabel.yml"
  expect_fail '.github/workflows/nolabel.yml:3:'
  rm "$tmp/.github/workflows/nolabel.yml"

  printf 'jobs:\n  a:\n    runs-on: ${{ fromJSON(%s) }}\n' "'[\"self-hosted\",\"linux\"]'" > "$tmp/.github/workflows/literal.yml"
  expect_fail '.github/workflows/literal.yml:3:'
  rm "$tmp/.github/workflows/literal.yml"

  printf 'jobs:\n  a:\n    runs-on:\n    - self-hosted\n    - linux\n' > "$tmp/.github/workflows/indentless.yml"
  expect_fail '.github/workflows/indentless.yml:3:'
  rm "$tmp/.github/workflows/indentless.yml"

  printf 'jobs:\n  validate:\n    runs-on: [self-hosted, ci-fresh-vm]\n' > "$tmp/.github/workflows/ci.yml"
  expect_fail 'ci-fresh-vm is reserved for consumer gates'
  rm "$tmp/.github/workflows/ci.yml"
  printf 'jobs:\n  review:\n    runs-on: [self-hosted, ci-fresh-vm, ci-review]\n' > "$tmp/.github/workflows/pr-review.yml"
  expect_fail 'ci-fresh-vm is reserved for consumer gates'
  printf 'jobs:\n  review:\n    uses: ./template.yml\n    with:\n      runner: ci-fresh-vm\n' > "$tmp/.github/workflows/pr-review.yml"
  expect_fail 'ci-fresh-vm is reserved for consumer gates'
  rm "$tmp/.github/workflows/pr-review.yml"

  for retired_lane in app-38 ci-review; do
    printf 'jobs:\n  a:\n    runs-on: [self-hosted, linux, x64, ci, %s]\n' "$retired_lane" > "$tmp/.github/workflows/retired.yml"
    expect_fail '.github/workflows/retired.yml:3: self-hosted runs-on without a lane label'
  done
  rm "$tmp/.github/workflows/retired.yml"
  printf 'jobs:\n  a:\n    runs-on: [self-hosted, linux, x64, onprem]\n' > "$tmp/.github/workflows/ok.yml"
  RUNNER_LABELS_ROOT="$tmp" bash "$0"
  check_root "$root"
  exit 0
fi

check_root "$root"
