load test_helper.bash

# scripts/worker/merge-hold.sh + the merge hold in scripts/worker/merge.sh (config#2798): a PR
# that refs an OPEN issue carrying `hold:merge` is refused by code, not by a worker reading prose.
# A released (closed) hold, or an issue with no hold, does not block.

setup() {
  ROOT="$(repo_root)"
  HOLD="$ROOT/scripts/worker/merge-hold.sh"
  SCRIPT="$ROOT/scripts/worker/merge.sh"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  REPO="$HOME/work/demo"
  mkdir -p "$REPO" "$HOME/bin" "$HOME/issues"
  git -C "$REPO" init -q -b main
  echo "hi" >"$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -q -m init
  git -C "$REPO" switch -q -c feat/test

  # Stub gh. `pr view ... --json title,body,commits,url` answers from $GH_PR_JSON; `api
  # repos/<r>/issues/<n>` answers from $HOME/issues/<n>.json (missing file = 404); anything else
  # is logged, and `pr merge` touches $GH_MERGED_MARKER.
  cat >"$HOME/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALLS:-/dev/null}"
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  [ "${GH_PR_FAIL:-0}" -eq 0 ] || { echo "stub pr view failure" >&2; exit 1; }
  printf '%s' "$GH_PR_JSON"
  exit 0
fi
if [ "${1:-}" = "api" ]; then
  issue_number="$(basename "$2")"
  file="$HOME/issues/$issue_number.json"
  [ -f "$file" ] || { echo "HTTP 404" >&2; exit 1; }
  cat "$file"
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "merge" ]; then
  : >"${GH_MERGED_MARKER}"
  exit 0
fi
echo "unexpected gh call: $*" >&2
exit 1
SH
  chmod +x "$HOME/bin/gh"
  export PATH="$HOME/bin:$PATH"
  export GH_BIN="$HOME/bin/gh"
  export GH_CALLS="$HOME/gh-calls"
  export GH_MERGED_MARKER="$HOME/gh-merged"
  export MERGE_GATE_LOOP_ENV="/dev/null"
  export ARGUS_MERGE_CALLER=ci-watch
  export GH_PR_FAIL=0
  set_pr "Refs #7" "Summary of the change. Refs #7"
  set_issue 7 open '[{"name":"hold:merge"}]'
}

teardown() {
  teardown_fake_home
}

# set_pr <title> <body> [commit message...]: the PR as `gh pr view --json title,body,commits,url`.
set_pr() {
  local title="$1" body="$2"
  shift 2
  local commits='[]'
  if [ "$#" -gt 0 ]; then
    commits="$(printf '%s\n' "$@" | jq -R '{messageHeadline:., messageBody:""}' | jq -s '.')"
  fi
  GH_PR_JSON="$(jq -nc --arg title "$title" --arg body "$body" --argjson commits "$commits" \
    '{title:$title, body:$body, commits:$commits, url:"https://github.com/acme/demo/pull/42"}')"
  export GH_PR_JSON
}

# set_issue <number> <state> <labels-json>: the REST issue a `gh api` read returns.
set_issue() {
  local number="$1" state="$2" labels="$3"
  jq -nc --arg state "$state" --argjson labels "$labels" \
    '{state:$state, labels:$labels, number:0}' >"$HOME/issues/$number.json"
}

@test "an open issue with hold:merge that the PR refs refuses the merge and names the hold" {
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/demo#7"* ]]
  [[ "$output" == *"hold:merge"* ]]
}

@test "a released hold (issue closed) does not block" {
  set_issue 7 closed '[{"name":"hold:merge"}]'
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 0 ]
}

@test "an open issue with no hold does not block" {
  set_issue 7 open '[{"name":"wave:w1"}]'
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 0 ]
}

@test "a PR that refs no issue does not block" {
  set_pr "Plain change" "No refs here." "fix: plain"
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 0 ]
}

@test "a hold named by a commit message in the PR also blocks" {
  set_pr "Docs" "No refs in the body." "docs: note Refs #7"
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 1 ]
}

@test "a ref to a pull request number is skipped, not treated as a hold" {
  set_pr "Refs #9" "Refs #9"
  set_issue 9 open '[{"name":"hold:merge"}]'
  jq -nc '{state:"open", labels:[{name:"hold:merge"}], number:9, pull_request:{url:"x"}}' >"$HOME/issues/9.json"
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 0 ]
}

@test "an unreadable PR fails closed" {
  export GH_PR_FAIL=1
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"fail closed"* ]]
}

@test "an unreadable issue lookup fails closed" {
  rm -f "$HOME/issues/7.json"
  run bash "$HOLD" -R acme/demo 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"fail closed"* ]]
}

@test "merge.sh refuses a held PR before it calls gh pr merge" {
  run bash "$SCRIPT" -R acme/demo 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"hold:merge"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
  ! grep -q "pr merge" "$GH_CALLS"
}

@test "merge.sh does not stop on a released hold" {
  set_issue 7 closed '[{"name":"hold:merge"}]'
  run bash "$SCRIPT" -R acme/demo 42
  [[ "$output" != *"hold:merge"* ]]
}
