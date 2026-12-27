load test_helper.bash

# scripts/worker/merge.sh + scripts/worker/merge-gate-lib.sh (config#1881, 1821 step 3):
# worker merge wrapper that runs the merge gate (hooks/merge-gate.py via the sourced
# library) INSIDE the script before `gh pr merge --rebase --delete-branch`, closing the
# argus#104 hole where a PreToolUse hook on Bash cannot see `gh pr merge` inside a script.

setup() {
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/worker/merge.sh"
  LIB="$ROOT/scripts/worker/merge-gate-lib.sh"
  HOOK="$(bash "$ROOT/scripts/guardrails-path.sh" hooks/merge-gate.py)"
  export MERGE_GATE_PY="$HOOK"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  REPO="$HOME/work/demo"
  mkdir -p "$REPO" "$HOME/bin"
  git -C "$REPO" init -q -b main
  echo "hi" >"$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -q -m init
  git -C "$REPO" switch -q -c feat/test

  # Stub gh:
  # - `pr view` reads $GH_VIEW_POST_JSON after a merge has happened (marker file
  #   $GH_MERGED_MARKER), else $GH_VIEW_JSON. A view asking for --json isDraft
  #   prints the JSON's isDraft field.
  # - `pr ready` touches $GH_READY_MARKER and exits $GH_READY_EXIT (default 0).
  # - `pr merge` touches $GH_MERGED_MARKER and exits $GH_MERGE_EXIT (default 0).
  cat >"$HOME/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALLS:-/dev/null}"
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  if [[ " $* " == *" --json isDraft "* ]]; then
    printf '%s' "${GH_VIEW_JSON:-{}}" | jq -r '.isDraft // false'
    exit 0
  fi
  if [ -f "${GH_MERGED_MARKER:-/nonexistent}" ] && [ -n "${GH_VIEW_POST_JSON:-}" ]; then
    printf '%s' "$GH_VIEW_POST_JSON"
    exit 0
  fi
  [ -n "${GH_VIEW_JSON:-}" ] || exit 1
  printf '%s' "$GH_VIEW_JSON"
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "ready" ]; then
  if [ "${GH_READY_EXIT:-0}" -ne 0 ]; then
    echo "stub ready failure" >&2
    exit "${GH_READY_EXIT}"
  fi
  [ -n "${GH_READY_MARKER:-}" ] && : >"${GH_READY_MARKER}"
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "merge" ]; then
  if [ "${GH_MERGE_EXIT:-0}" -ne 0 ]; then
    echo "stub merge failure" >&2
    exit "${GH_MERGE_EXIT}"
  fi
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
  export GH_READY_MARKER="$HOME/gh-ready"
  export MERGE_GATE_LOOP_ENV="/dev/null"
  # Stand in for hooks/ci-watch.py (config#2601): the watch marks its own merge.sh
  # call; a bare worker call has no marker and is refused.
  export ARGUS_MERGE_CALLER=ci-watch
}

teardown() {
  teardown_fake_home
}

GREEN_ROLLUP='[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"docs","status":"COMPLETED","conclusion":"SKIPPED"}]'
RED_ROLLUP='[{"__typename":"CheckRun","name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
PENDING_ROLLUP='[{"__typename":"CheckRun","name":"lint","status":"IN_PROGRESS","conclusion":""}]'

set_pr_view() {
  local rollup="$1" mergeable="${2:-MERGEABLE}" state="${3:-OPEN}" merge_state="${4:-CLEAN}" draft="${5:-false}"
  GH_VIEW_JSON="$(jq -nc \
    --argjson rollup "$rollup" \
    --arg mergeable "$mergeable" \
    --arg state "$state" \
    --arg merge_state "$merge_state" \
    --argjson draft "$draft" \
    '{headRefOid:"1111222233334444555566667777888899990000", statusCheckRollup:$rollup, mergeable:$mergeable, mergeStateStatus:$merge_state, state:$state, isDraft:$draft}')"
  export GH_VIEW_JSON
}

set_post_merge_view() {
  local state="${1:-MERGED}" merged_at="${2:-2026-12-08T04:00:00Z}"
  GH_VIEW_POST_JSON="$(jq -nc \
    --arg state "$state" \
    --arg merged_at "$merged_at" \
    '{number:42, url:"https://github.com/acme/demo/pull/42", state:$state, mergedAt:$merged_at, mergeCommit:{oid:"aaaaaabbbbbbccccccddddddeeeeeeffffff0000"}}')"
  export GH_VIEW_POST_JSON
}

# --- usage & CLI ------------------------------------------------------------

@test "merge.sh --help prints usage and exits 0" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"usage:"* ]]
}

@test "merge.sh with no PR argument exits 2" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "merge.sh rejects bypass and non-rebase flags with exit 2" {
  set_pr_view "$GREEN_ROLLUP"
  for bad in --squash --merge --admin --auto --unknown; do
    run bash "$SCRIPT" --cwd "$REPO" 42 "$bad"
    [ "$status" -eq 2 ]
    [ ! -f "$GH_MERGED_MARKER" ]
  done
}

# --- argus#104 hole: PreToolUse hook misses script, script gate still blocks -

@test "argus#104: PreToolUse hook allows calling merge.sh, and merge.sh blocks a red PR internally" {
  set_pr_view "$RED_ROLLUP"
  # 1. Confirm the PreToolUse hook itself allows the wrapper invocation (the argus#104 gap).
  payload="$(jq -nc --arg cmd "bash $SCRIPT --cwd $REPO 42" --arg cwd "$REPO" \
    '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$cmd}}')"
  run python3 "$HOOK" <<<"$payload"
  [ "$status" -eq 0 ]

  # 2. Confirm merge.sh enforces the gate internally and NEVER calls gh pr merge.
  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"merge-gate"* ]]
  [[ "$output" == *"bats"* ]]
  [[ "$output" == *"FAILURE"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
  ! grep -q '^pr merge ' "$GH_CALLS"
}

@test "argus#104: merge.sh blocks a pending check, no checks, and conflicting PR without calling gh pr merge" {
  set_pr_view "$PENDING_ROLLUP"
  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"merge-gate"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]

  set_pr_view '[]'
  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"no checks"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]

  set_pr_view "$GREEN_ROLLUP" "CONFLICTING" "OPEN" "DIRTY"
  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"conflict"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
  ! grep -q '^pr merge ' "$GH_CALLS"
}

@test "argus#104: merge.sh blocks a non-OPEN PR without calling gh pr merge" {
  set_pr_view "$GREEN_ROLLUP" "MERGEABLE" "CLOSED" "CLEAN"
  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLOSED"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
}

# --- happy path & post-merge confirmation -----------------------------------

@test "merge.sh merges a green, conflict-free PR by rebase, confirms MERGED, prints Verified: link, and writes steps.jsonl" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "MERGED" "2026-12-08T04:00:00Z"

  run bash "$SCRIPT" --cwd "$REPO" -R acme/demo 42
  [ "$status" -eq 0 ]
  [[ "$output" == *"Verified:"* ]]
  [[ "$output" == *"[acme/demo#42](https://github.com/acme/demo/pull/42)"* ]]
  [[ "$output" == *"111122223333"* ]]

  [ -f "$GH_MERGED_MARKER" ]
  grep -qF 'pr merge 42 -R acme/demo --rebase --delete-branch' "$GH_CALLS"

  local receipt_dir receipt_file
  receipt_dir="$(git -C "$REPO" rev-parse --git-path t3-worker)"
  [[ "$receipt_dir" = /* ]] || receipt_dir="$REPO/$receipt_dir"
  receipt_file="$receipt_dir/steps.jsonl"
  [ -f "$receipt_file" ]
  jq -e '.step == "merge" and .exit == 0 and .sha == "1111222233334444555566667777888899990000" and .merge_sha == "aaaaaabbbbbbccccccddddddeeeeeeffffff0000" and .pr == "https://github.com/acme/demo/pull/42"' "$receipt_file" >/dev/null
}

@test "merge.sh marks a green draft PR ready before merging (config#2288)" {
  set_pr_view "$GREEN_ROLLUP" "MERGEABLE" "OPEN" "CLEAN" true
  set_post_merge_view "MERGED" "2026-12-08T04:00:00Z"

  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 0 ]
  [ -f "$GH_READY_MARKER" ]
  [ -f "$GH_MERGED_MARKER" ]
  grep -qF 'pr ready 42' "$GH_CALLS"
  local ready_line merge_line
  ready_line="$(grep -nF 'pr ready 42' "$GH_CALLS" | cut -d: -f1)"
  merge_line="$(grep -nF 'pr merge 42' "$GH_CALLS" | cut -d: -f1)"
  [ "$ready_line" -lt "$merge_line" ]
  [[ "$output" == *"Verified:"* ]]
}

@test "merge.sh does not mark a draft PR ready while checks are not green" {
  set_pr_view "$PENDING_ROLLUP" "MERGEABLE" "OPEN" "CLEAN" true

  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [ ! -f "$GH_READY_MARKER" ]
  ! grep -q '^pr ready ' "$GH_CALLS"
  [ ! -f "$GH_MERGED_MARKER" ]
}

@test "merge.sh does not call gh pr ready for a non-draft PR" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "MERGED" "2026-12-08T04:00:00Z"

  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 0 ]
  [ ! -f "$GH_READY_MARKER" ]
  ! grep -q '^pr ready ' "$GH_CALLS"
}

@test "merge.sh fails without merging when gh pr ready fails" {
  set_pr_view "$GREEN_ROLLUP" "MERGEABLE" "OPEN" "CLEAN" true
  GH_READY_EXIT=1 run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [ ! -f "$GH_MERGED_MARKER" ]
  ! grep -q '^pr merge ' "$GH_CALLS"
}

@test "merge.sh fails with exit 1 when post-merge state is CLOSED instead of MERGED" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "CLOSED" ""

  run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLOSED"* ]]
  [[ "$output" != *"Verified:"* ]]

  local receipt_dir receipt_file
  receipt_dir="$(git -C "$REPO" rev-parse --git-path t3-worker)"
  [[ "$receipt_dir" = /* ]] || receipt_dir="$REPO/$receipt_dir"
  receipt_file="$receipt_dir/steps.jsonl"
  [ -f "$receipt_file" ]
  jq -e '.step == "merge" and .exit == 1' "$receipt_file" >/dev/null
}

@test "merge.sh propagates gh pr merge failure and writes a non-zero receipt" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "MERGED"
  GH_MERGE_EXIT=1 run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -eq 1 ]
  [[ "$output" != *"Verified:"* ]]

  local receipt_dir receipt_file
  receipt_dir="$(git -C "$REPO" rev-parse --git-path t3-worker)"
  [[ "$receipt_dir" = /* ]] || receipt_dir="$REPO/$receipt_dir"
  receipt_file="$receipt_dir/steps.jsonl"
  [ -f "$receipt_file" ]
  jq -e '.step == "merge" and .exit == 1' "$receipt_file" >/dev/null
}

# --- sourced library direct tests -------------------------------------------

@test "merge-gate-lib.sh can be sourced directly and enforces rebase, green checks, and no conflicts" {
  set_pr_view "$GREEN_ROLLUP"
  run bash -c 'source "$1"; merge_gate_check --cwd "$2" -- 42 --rebase --delete-branch' _ "$LIB" "$REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "1111222233334444555566667777888899990000" ]

  run bash -c 'source "$1"; merge_gate_check --cwd "$2" -- 42 --squash' _ "$LIB" "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--rebase"* ]]

  set_pr_view "$GREEN_ROLLUP" "CONFLICTING" "OPEN" "DIRTY"
  run bash -c 'source "$1"; merge_gate_check --cwd "$2" -- 42 --rebase' _ "$LIB" "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"conflict"* ]]
}

# --- worker brief integration -----------------------------------------------

# --- merge-on-green hand-over enforcement (config#2601) --------------------

@test "merge.sh refuses a worker's own merge (no ci-watch marker), merges nothing, and prints the slot_await_ci hand-over call" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "MERGED" "2026-12-08T04:00:00Z"

  unset ARGUS_MERGE_CALLER
  run bash "$SCRIPT" --cwd "$REPO" -R acme/demo 42
  [ "$status" -ne 0 ]
  [[ "$output" == *"slot_await_ci"* ]]
  [[ "$output" == *"merge_on_green: true"* ]]
  [[ "$output" == *"ref=\"https://github.com/acme/demo/pull/42\""* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
  [ ! -f "$GH_READY_MARKER" ]
  [ ! -f "$GH_CALLS" ]
}

@test "merge.sh refusal names the fallback for a worker with no handed-over slot" {
  set_pr_view "$GREEN_ROLLUP"

  unset ARGUS_MERGE_CALLER
  run bash "$SCRIPT" --cwd "$REPO" -R acme/demo 42
  [ "$status" -ne 0 ]
  [[ "$output" == *"ARGUS_MERGE_CALLER=fallback"* ]]
  [[ "$output" == *"merge.sh"* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
}

@test "merge.sh refusal takes the PR URL from a PR argument that is already a URL" {
  set_pr_view "$GREEN_ROLLUP"
  local url="https://github.com/acme/demo/pull/42"

  unset ARGUS_MERGE_CALLER
  run bash "$SCRIPT" --cwd "$REPO" "$url"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ref=\"$url\""* ]]
  [ ! -f "$GH_MERGED_MARKER" ]
}

@test "merge.sh accepts the fallback marker for a worker with no handed-over slot" {
  set_pr_view "$GREEN_ROLLUP"
  set_post_merge_view "MERGED" "2026-12-08T04:00:00Z"

  ARGUS_MERGE_CALLER=fallback run bash "$SCRIPT" --cwd "$REPO" -R acme/demo 42
  [ "$status" -eq 0 ]
  [ -f "$GH_MERGED_MARKER" ]
  [[ "$output" == *"Verified:"* ]]
}

@test "merge.sh refuses an unknown caller marker" {
  set_pr_view "$GREEN_ROLLUP"

  ARGUS_MERGE_CALLER=someone run bash "$SCRIPT" --cwd "$REPO" 42
  [ "$status" -ne 0 ]
  [ ! -f "$GH_MERGED_MARKER" ]
  ! grep -q '^pr merge ' "$GH_CALLS"
}

@test "worker addendum directs workers to scripts/worker/merge.sh" {
  local addendum="$ROOT/scripts/launch-slot-addendum.md"
  grep -qF 'scripts/worker/merge.sh' "$addendum"
}

@test "worker addendum no longer tells a worker to merge on its own with a hand-over available" {
  local addendum="$ROOT/scripts/launch-slot-addendum.md"
  grep -qF 'ARGUS_MERGE_CALLER=fallback' "$addendum"
  ! grep -qF 'A worker with no handed-over slot still runs' "$addendum"
}
