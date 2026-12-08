#!/usr/bin/env bash
set -euo pipefail

# templates/notify-local.yml must fire on pr, auto-fix and review: review runs separately from pr, so
# without it nothing re-fires the job when the review finishes and merge_ready is never signalled.
# Also: no ${{ }} inside a run: script (inject through env: instead).

root="${NOTIFY_LOCAL_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

# The template goes in on stdin: CI's ruby runs in a container that cannot see the checkout.
ruby -ryaml -e '
doc = YAML.safe_load(STDIN.read, aliases: false)
on = doc["on"] || doc[true]
wf = on.fetch("workflow_run").fetch("workflows")
missing = %w[pr auto-fix review] - wf
abort "notify-local.yml workflows list lacks: #{missing.join(", ")}" unless missing.empty?
doc.fetch("jobs").each_value do |job|
  job.fetch("steps").each do |st|
    abort "notify-local.yml: ${{ inside run:" if st["run"].to_s.include?("${{")
  end
end
' < "$root/templates/notify-local.yml"
echo "notify-local template ok"
