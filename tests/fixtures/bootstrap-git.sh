#!/usr/bin/env bash
# Substitute the remote lookup and, when requested, send pushes to a local bare repo.
export BOOTSTRAP_TEST_PIN=0123456789abcdef0123456789abcdef01234567
git() {
  if [[ "$*" == "ls-remote --exit-code --refs https://github.com/hwhh/shipyard.git refs/heads/main" ]]; then
    printf '%s\trefs/heads/main\n' "$BOOTSTRAP_TEST_PIN"
  elif [[ -n ${BOOTSTRAP_TEST_PUSH_DESTINATION:-} && ${1:-} == -C &&
          ${*:3} == "push -u origin ci/shipyard-onboard" ]]; then
    command git -C "$2" push "$BOOTSTRAP_TEST_PUSH_DESTINATION" ci/shipyard-onboard
  else
    command git "$@"
  fi
}
export -f git
