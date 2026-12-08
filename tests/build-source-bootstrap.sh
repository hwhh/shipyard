#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
# shellcheck source=tests/fixtures/bootstrap-git.sh
source "$ROOT/tests/fixtures/bootstrap-git.sh"

# Run the shell emitted by bootstrap with local stand-ins for the external tools.
docker() {
  while [[ $# -gt 0 && $1 != swift:6.2-noble ]]; do shift; done
  shift || return 1
  "$@"
}
swift() { printf 'swift %s\n' "$*"; }
npm() { printf 'npm %s\n' "$*"; }
export -f docker swift npm

for stack in swift-vapor node-spa; do
  repo="$scratch/$stack"
  git init -q "$repo"
  args=()
  if [[ $stack == swift-vapor ]]; then
    args+=(--context-repo acme/unapproved)
  fi
  bash "$ROOT/scripts/bootstrap-project.sh" --stack "$stack" --path "$repo" --repo acme/new \
    ${args[@]+"${args[@]}"} > "$repo/instructions"
  workflow="$repo/.github/workflows/pr.yml"
  if grep -Eiq 'DEP_REPO_TOKEN|CONTEXT_REPO_TOKEN|insteadOf|x-access-token' "$workflow" "$repo/instructions"; then
    echo "$stack generated a retired build credential setup" >&2
    exit 1
  fi

  ruby -ryaml - "$workflow" "$stack" > "$repo/gate.sh" <<'RUBY'
workflow = YAML.safe_load(File.read(ARGV.fetch(0)))
jobs = workflow.fetch("jobs")
ci = jobs.fetch("ci")
abort "unexpected OIDC permission" if [workflow, *jobs.values].any? { |job| job.dig("permissions", "id-token") == "write" }
if ARGV.fetch(1) == "swift-vapor"
  abort "Swift gate forwards secrets" if ci.key?("secrets")
  abort "context selection failed" unless ci.fetch("with").fetch("context_repo") == "acme/unapproved"
else
  abort "wrong registry secret mapping" unless ci["secrets"] == {"NODE_AUTH_TOKEN" => '${{ secrets.GITHUB_TOKEN }}'}
end
puts ci.fetch("with").fetch("gate_command")
RUBY
  case "$stack" in
    swift-vapor) expected=$'swift build\nswift test' ;;
    node-spa) expected=$'npm ci\nnpm run build' ;;
  esac
  actual=$(bash "$repo/gate.sh")
  [[ $actual == "$expected" ]] || { echo "wrong $stack gate commands" >&2; exit 1; }
done
echo 'bootstrap: public Swift and Node gates generated without private build access'
