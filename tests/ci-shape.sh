#!/usr/bin/env bash
set -euo pipefail

# Shipyard's own CI is the required check `shipyard-ci` on GitHub-hosted runners with read-only
# permissions. Renaming the job, moving it to a self-hosted box or widening its token must fail here.
root="${CI_SHAPE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  on = wf["on"] || wf[true]
  errors = []
  errors << "triggers must be pull_request, push to main and workflow_dispatch" unless
    on.is_a?(Hash) && on.keys.sort == %w[pull_request push workflow_dispatch] && on.dig("push", "branches") == ["main"]
  pr_types = on.is_a?(Hash) ? on.dig("pull_request", "types") : nil
  errors << "pull_request must run on opened, synchronize and reopened" unless
    pr_types.nil? || (%w[opened synchronize reopened] - Array(pr_types)).empty?
  errors << "permissions must be exactly contents: read" unless wf["permissions"] == { "contents" => "read" }
  jobs = wf["jobs"].is_a?(Hash) ? wf["jobs"] : {}
  named = jobs.select { |_, j| j.is_a?(Hash) && j["name"] == "shipyard-ci" }
  errors << "exactly one job must be named shipyard-ci" unless named.size == 1
  errors << "shipyard-ci must run on ubuntu-24.04" unless named.values.all? { |j| j["runs-on"] == "ubuntu-24.04" }
  # When shipyard-ci aggregates other jobs it must wait for all of them and run even when one fails:
  # GitHub counts a skipped required check as passing.
  others = jobs.keys - named.keys
  named.each_value do |j|
    next if others.empty?
    errors << "shipyard-ci must need every other job" unless (others - Array(j["needs"])).empty?
    errors << "shipyard-ci must run if: always()" unless j["if"].to_s.gsub(/[${} ]/, "") == "always()"
  end
  errors << "no job may override permissions" if jobs.values.any? { |j| j.is_a?(Hash) && j.key?("permissions") }
  errors << "no job may use a self-hosted runner" if jobs.values.any? { |j| j.is_a?(Hash) && j["runs-on"].to_s.include?("self-hosted") }
  abort errors.join("\n") unless errors.empty?
' "$root/.github/workflows/ci.yml"
