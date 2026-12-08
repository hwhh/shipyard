#!/usr/bin/env bash
set -euo pipefail

rg() { grep "$@"; }

workflow="${1:-.github/workflows/pr-ci.yml}"
fresh_runner='["self-hosted","ci-fresh"]'
async_runner='["self-hosted","ci-deploy-vm-02"]'
hosted_linux="ubuntu""-latest"

rg -F -- 'gate_runs_on:' "$workflow" >/dev/null
rg -F -- 'review_runs_on:' "$workflow" >/dev/null
rg -F -- "inputs.gate_runs_on != '' && inputs.gate_runs_on || inputs.ci_runs_on" "$workflow" >/dev/null
rg -F -- "default: '$fresh_runner'" "$workflow" >/dev/null
rg -F -- "default: '$async_runner'" .github/workflows/bug-sweep.yml >/dev/null
rg -F -- "default: '$async_runner'" .github/workflows/submit-ios.yml >/dev/null
rg -F -- "default: '$async_runner'" .github/workflows/submit-android.yml >/dev/null
rg -F -- "runs-on: [self-hosted, ci-deploy-vm-02]" templates/auto-fix.yml >/dev/null
if rg -RF -- "$hosted_linux" .github/workflows templates scripts/bootstrap-project.sh >/dev/null; then
  echo "GitHub-hosted Linux routing remains in Shipyard workflows or generators" >&2
  exit 1
fi

gate_line=$(awk '
  /^  gate:/ { in_gate = 1; next }
  in_gate && /^  [a-zA-Z0-9_-]+:/ { exit }
  in_gate && /runs-on:/ { print; exit }
' "$workflow")
[[ "$gate_line" == *'inputs.gate_runs_on'* ]]

for job in dependency-context invariant-guard ui-evidence semgrep; do
  runs_on=$(awk -v target="  $job:" '
    $0 == target { in_job = 1; next }
    in_job && /^  [a-zA-Z0-9_-]+:/ { exit }
    in_job && /runs-on:/ { print; exit }
  ' "$workflow")
  [[ "$runs_on" == *'inputs.ci_runs_on'* ]]
done

# The reviewer moved to pr-review.yml; review_runs_on stays declared as a no-op and must not route anything.
if rg -F -- 'inputs.review_runs_on' "$workflow" >/dev/null; then
  echo "pr-ci.yml still routes a job by review_runs_on" >&2
  exit 1
fi

# PR code runs in these jobs, so the token is read-only and no step leaves it on disk.
# Semgrep runs without Docker (ci-fresh guests have no nesting) and still fails on findings.
# CI's ruby runs in a container that cannot see the checkout, so the workflow goes in on stdin.
ruby -ryaml -e "$(cat <<'RUBY'
text = STDIN.read.force_encoding("UTF-8")
workflow = YAML.safe_load(text)
abort "top-level token must be contents/packages read only" unless workflow.fetch("permissions") == {"contents"=>"read", "packages"=>"read"}
jobs = workflow.fetch("jobs")
jobs.each do |name, job|
  (job["permissions"] || {}).each do |scope, level|
    abort "#{name} grants #{scope}: #{level}" unless level == "read"
  end
  job.fetch("steps", []).each do |step|
    next unless step.fetch("uses", "").start_with?("actions/checkout@")
    abort "#{name} checkout persists credentials" unless step.dig("with", "persist-credentials") == false
  end
end
abort "docker run is back in pr-ci.yml" if text.include?("docker run")
abort "a step writes git credentials to config" if text.match?(/git config[^\n]*extraheader/)
fetches = text.lines.each_cons(3).select { |_, _, line| line.include?("git fetch") && !line.include?("-C ") }
abort "same-repo fetch must take the token for that command only" unless fetches.size == 1 && fetches[0][0].include?("GIT_CONFIG_COUNT=1")
scan = jobs.fetch("semgrep").fetch("steps").map { |step| step["run"].to_s }.join
["/usr/local/bin/semgrep --version", "sha256sum --check", "semgrep==1.173.0", "--exclude-newer", "--error"].each do |needle|
  abort "semgrep step lost #{needle}" unless scan.include?(needle)
end
abort "ui-evidence must skip when ui_paths is empty" unless jobs.fetch("ui-evidence").fetch("if").include?("inputs.ui_paths != ''")
RUBY
)" < "$workflow"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/shipyard-runner-routing-test.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
# shellcheck source=tests/fixtures/bootstrap-git.sh
source tests/fixtures/bootstrap-git.sh
cp .github/workflows/{release-orchestrator,submit-ios}.yml "$scratch/"
for stack in python-uv expo-npm expo-yarn java-gradle static-cfpages node-spa swift-vapor swift-spm; do
  consumer="$scratch/$stack"
  git init -q "$consumer"
  git -C "$consumer" remote add origin https://github.com/hwhh/test-consumer.git
  scripts/bootstrap-project.sh --path "$consumer" --stack "$stack" --context-repo hwhh/app-50 >/dev/null
  ruby -ryaml -rjson - "$consumer/.github/workflows/pr.yml" "$stack" "$BOOTSTRAP_TEST_PIN" "$scratch" <<'RUBY'
caller = YAML.safe_load(File.read(ARGV.fetch(0))).fetch("jobs").fetch("ci")
abort "caller must use the exact Shipyard pin" unless caller.fetch("uses") == "hwhh/shipyard/.github/workflows/pr-ci.yml@#{ARGV.fetch(2)}"
labels = caller.fetch("with")
pool = %w[self-hosted ci-fresh]
abort "light checks must use fresh workers" unless JSON.parse(labels.fetch("ci_runs_on")) == pool
gate = JSON.parse(labels.fetch("gate_runs_on", labels.fetch("ci_runs_on")))
expected = case ARGV.fetch(1)
           when "swift-spm" then ["macos-latest"]
           when "swift-vapor" then %w[self-hosted ci-fresh-vm]
           else pool
           end
abort "incorrect project gate for #{ARGV.fetch(1)}" unless gate == expected
if %w[expo-npm expo-yarn static-cfpages node-spa].include?(ARGV.fetch(1))
  abort "JavaScript gates need setup-node on the fresh image" if labels.fetch("node_version", "").empty?
end
dir = File.dirname(ARGV.fetch(0))
release = lambda { |name, job| YAML.safe_load(File.read(File.join(dir, "#{name}.yml"))).fetch("jobs").fetch(job) }
writer = %w[self-hosted ci-deploy-vm-02]
abort "generated fixer has no disposable runner" unless release.call("auto-fix", "fix").fetch("runs-on") == writer
check_reusable = lambda do |caller, file, job, input|
  abort "incorrect reusable pin" unless caller.fetch("uses") == "hwhh/shipyard/.github/workflows/#{file}.yml@#{ARGV.fetch(2)}"
  workflow = YAML.safe_load(File.read(File.join(ARGV.fetch(3), "#{file}.yml")))
  interface = (workflow["on"] || workflow.fetch(true)).fetch("workflow_call")
  target = workflow.fetch("jobs").fetch(job)
  default = interface.fetch("inputs").fetch(input).fetch("default")
  resolved = JSON.parse(caller.fetch("with", {}).fetch(input, default))
  abort "incorrect #{file} #{job} route" unless target.fetch("runs-on") == "${{ fromJSON(inputs.#{input}) }}" && resolved == writer
  JSON.generate(target).scan(/secrets\.([A-Z0-9_]+)/).flatten.uniq.each do |name|
    abort "#{file} does not declare #{name}" unless interface.fetch("secrets").key?(name)
    abort "#{job} caller omitted #{name}" unless caller.fetch("secrets", {})[name] == "${{ secrets.#{name} }}"
  end
end
stack = ARGV.fetch(1)
if %w[python-uv java-gradle swift-vapor expo-npm expo-yarn].include?(stack)
  %w[detect guard].each do |job|
    check_reusable.call(release.call("release", "release"), "release-orchestrator", job, "control_runs_on")
  end
end
case ARGV.fetch(1)
when "python-uv"
  abort "Python gates need a local pip environment" unless labels.fetch("gate_command").include?('python3 -m venv "$RUNNER_TEMP/shipyard-tools"')
when "expo-npm", "expo-yarn"
  build = release.call("release", "release")
  check_reusable.call(build, "release-orchestrator", "deploy-ios", "ios_runs_on")
  submit = release.call("submit", "submit")
  check_reusable.call(submit, "submit-ios", "submit", "runs_on")
when "static-cfpages"
  deploy = release.call("deploy", "deploy")
  abort "Pages deploy must use isolated Box02" unless deploy.fetch("runs-on") == writer
  abort "Pages deploy cannot receive production credentials" unless deploy["environment"] == "production"
when "node-spa"
  trigger = release.call("release", "trigger")
  abort "deployment dispatch must use isolated Box02" unless trigger.fetch("runs-on") == writer
  abort "deployment dispatch cannot receive production credentials" unless trigger["environment"] == "production"
when "swift-spm"
  abort "Swift SPM generated an unexpected release" if File.exist?(File.join(dir, "release.yml"))
else
  abort "on-prem deploy must keep its own runner" unless JSON.parse(release.call("release", "release").fetch("with").fetch("onprem_runs_on")) == %w[self-hosted onprem]
end
RUBY
done

consumer="$scratch/swift-spm"
rg -F -- 'types: [opened, synchronize, reopened, edited, closed]' "$consumer/.github/workflows/pr.yml" >/dev/null
rg -F -- 'reject_floating_dependency_pins: true' "$consumer/.github/workflows/pr.yml" >/dev/null
rg -F -- 'context_revision_command:' "$consumer/.github/workflows/pr.yml" >/dev/null
rg -F -- 'cross_repo_contract_command:' "$consumer/.github/workflows/pr.yml" >/dev/null

consumer="$scratch/swift-vapor"
rg -F -- 'reject_floating_dependency_pins: true' "$consumer/.github/workflows/pr.yml" >/dev/null
rg -F -- '--user "$(id -u):$(id -g)" -e HOME=/tmp' "$consumer/.github/workflows/pr.yml" >/dev/null

# These are the existing ci / ... check names on all six enrolled rulesets.
# Lattice and the canary call this same workflow without the preparation input.
ruby -ryaml -e '
  workflow = YAML.safe_load(STDIN.read)
  jobs = workflow.fetch("jobs")
  abort "shared check names changed" unless (%w[dependency-context gate invariant-guard semgrep ui-evidence] - jobs.keys).empty?
  abort "ordinary CI must validate without id-token: write" if workflow.to_s.include?("id-token") || jobs.values.any? { |job| job.key?("uses") }
  dependency = jobs.fetch("dependency-context")
  abort "required check must see failed/skipped siblings" unless dependency["if"].include?("always() && inputs.prepared_context !=")
  steps = dependency.fetch("steps")
  prepared = steps.find { |step| step["id"] == "prepared" }
  abort "prepared input is disconnected" unless prepared.fetch("env").fetch("PREPARED_CONTEXT") == "${{ inputs.prepared_context }}"
  guard = ARGV.fetch(0)
  native = steps.reject { |step| step == prepared }
  abort "prepared and native resolution must be exclusive" unless native.all? { |step| step.fetch("if").include?(guard) }
  gate = jobs.fetch("gate").fetch("steps")
  restore = gate.index { |step| step["id"] == "restore" }
  checkout = gate.index { |step| step.fetch("uses", "").start_with?("actions/checkout@") && !step.fetch("with", {}).key?("path") }
  abort "restore must precede the caller checkout" unless restore && restore < checkout
  self_checkout = gate.index { |step| step.fetch("with", {})["path"] == ".shipyard-self" }
  verify = gate.index { |step| step["name"] == "Verify the Shipyard checkout" }
  abort "restore must run the verified invoked-revision action" unless self_checkout && verify && self_checkout < verify && verify < restore
' "inputs.prepared_context == ''" < "$workflow"
ruby -ryaml -e '
  wrapper = YAML.safe_load(STDIN.read)
  jobs = wrapper.fetch("jobs")
  abort unless jobs.keys == ["prepare"]
  prep = jobs.fetch("prepare")
  abort if prep.key?("secrets")
  abort unless prep.fetch("permissions") == {"contents"=>"read", "pull-requests"=>"read", "id-token"=>"write"}
  abort unless prep.fetch("with").keys.sort == %w[expected_merge_sha revision version]
' < .github/workflows/build-context.yml
