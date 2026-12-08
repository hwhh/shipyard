#!/usr/bin/env bash
# Synthetic controller at the GitHub boundary. The signed JSON and its final LF
# are preserved separately so tests can compare the provider input and digest.
sign_lattice_fixture() {
  local packet="$1" output="$2"
  {
    echo '<!-- lattice-review-assignment:v1 -->'
    cat "$packet"
    ssh-keygen -Y sign -f "$TMP/controller" -n lattice-pr-review-v1 - < "$packet" 2>/dev/null
  } > "$output"
}

lattice_fixture_submission() {
  jq -cn --rawfile body "$1" --arg head "$2" --argjson id "$3" \
    '[{id:$id,user:{login:"fixture"},state:"COMMENTED",submitted_at:"t",commit_id:$head,body:$body}]'
}
