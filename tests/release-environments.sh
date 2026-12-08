#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.github/workflows"

# The caller's production branch policy applies to the job that actually consumes the credential.
# Feed YAML on stdin so the gate's containerized Ruby can use the same check.
for workflow in release-orchestrator submit-ios submit-android; do
  ruby -ryaml -e '
    workflow = YAML.safe_load(STDIN.read)
    jobs = workflow.fetch("jobs")
    expected = {"release-orchestrator" => %w[deploy-ios deploy-android deploy-landing],
                "submit-ios" => %w[submit], "submit-android" => %w[submit]}.fetch(ARGV.fetch(0))
    actual = jobs.select { |_, job| job.key?("environment") }
    abort "unexpected production jobs in #{ARGV[0]}" unless actual.keys.sort == expected.sort &&
      actual.values.all? { |job| job["environment"] == "production" }
    if ARGV[0] == "release-orchestrator"
      %w[CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID].each do |name|
        abort "missing landing environment input #{name}" unless jobs.dig("deploy-landing", "env", name) == "${{ secrets.#{name} }}"
      end
    end
    if ARGV[0].start_with?("submit-")
      trigger = workflow["on"] || workflow.fetch(true)
      required = trigger.fetch("workflow_call").fetch("secrets").select { |_, spec| spec["required"] }.keys
      names = ARGV[0] == "submit-android" ? %w[EXPO_TOKEN GOOGLE_SERVICE_ACCOUNT_KEY_B64] : %w[EXPO_TOKEN]
      abort "missing explicit release credential in #{ARGV[0]}" unless required.sort == names.sort
    end
  ' "$workflow" < "$workflow.yml"
done
ruby -ryaml -rjson -e '
  sample, reusable = YAML.load_stream(STDIN.read)
  caller = sample.fetch("jobs").fetch("release")
  contract = (reusable["on"] || reusable.fetch(true)).fetch("workflow_call").fetch("secrets")
  %w[ios landing].each do |surface|
    abort "missing sample #{surface} steps" if caller.fetch("with").fetch("#{surface}_steps").empty?
    job = reusable.fetch("jobs").fetch("deploy-#{surface}")
    JSON.generate(job).scan(/secrets\.([A-Z0-9_]+)/).flatten.uniq.each do |name|
      abort "#{name} must be optional when its release surface is disabled" unless contract.fetch(name).fetch("required") == false
      abort "sample #{surface} caller omitted #{name}" unless caller.fetch("secrets")[name] == "${{ secrets.#{name} }}"
    end
  end
' < <(awk 'FNR == 1 && NR > 1 {print "---"} {print}' ../../templates/consumer-release.yml release-orchestrator.yml)
