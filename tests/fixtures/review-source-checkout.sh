#!/usr/bin/env bash
# The CI Ruby container can read the runner's temporary directory. Stage the actual release
# layout there so the action and operator load the same trusted parser file as a deployed caller.
stage_review_source() {
  mkdir -p "$2/.github/actions" "$2/scripts"
  cp -R "$1/.github/actions/review-source" "$2/.github/actions/"
  cp "$1/scripts/review-group-peers.rb" "$2/scripts/"
}
