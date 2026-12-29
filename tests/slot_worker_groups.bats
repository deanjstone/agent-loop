#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

# scripts/slot-worker-groups.py (config#2882): maps each slot worker thread to its T3 group from its live slot
# state, and plans only the moves that change a thread's group. It makes no T3 call; the tick applies the plan.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/slot-worker-groups.py"
  GROUP_FILE="$REPO_ROOT/scripts/slot-workers-group.json"
  NO_IDS="$BATS_TEST_TMPDIR/no-ids.json"
}

# plan SLOTS_JSON CURRENT_JSON [planner flags...]: run the planner on a slot list, print its JSON.
# Without --ids the planner reads no saved ids, so the real ~/.argus file never affects a test.
plan() {
  local slots="$1" current="$2"
  shift 2
  local current_file="$BATS_TEST_TMPDIR/current.json"
  printf '%s' "$current" >"$current_file"
  printf '%s' "$slots" | python3 "$SCRIPT" plan --current "$current_file" --ids "$NO_IDS" "$@"
}

@test "running and merged slots map to the Workers group" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"running","host":"wsl2"},{"thread_id":"t2","issue":"o/r#2","state":"merged","host":"wsl2"}]' '{"t1":"workers","t2":"workers"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves | length' <<<"$output")" -eq 0 ]
  [ "$(jq -r '.targets.t1' <<<"$output")" = "workers" ]
}

@test "awaiting_ci and ready slots map to Waiting" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"awaiting_ci","host":"wsl2"},{"thread_id":"t2","issue":"o/r#2","state":"ready","host":"wsl2"}]' '{}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.targets.t1' <<<"$output")" = "waiting" ]
  [ "$(jq -r '.targets.t2' <<<"$output")" = "waiting" ]
}

@test "parked on other work maps to Waiting, parked on an owner answer to Needs you" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"parked","host":"wsl2","wait":"blocked"},{"thread_id":"t2","issue":"o/r#2","state":"parked","host":"wsl2","wait":"needs_owner"},{"thread_id":"t3","issue":"o/r#3","state":"parked","host":"wsl2","wait":"none"}]' '{}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.targets.t1' <<<"$output")" = "waiting" ]
  [ "$(jq -r '.targets.t2' <<<"$output")" = "needs_you" ]
  [ "$(jq -r '.targets.t3' <<<"$output")" = "needs_you" ]
}

@test "a slot_list row with no wait: parked on other work goes to Waiting, parked on the owner to Needs you" {
  run plan '{"slots":[{"thread_id":"t1","issue":"o/r#1","state":"parked","host":"wsl2","note":"blocked on o/r#9"},{"thread_id":"t2","issue":"o/r#2","state":"parked","host":"wsl2","note":"needs_owner: pick a design"},{"thread_id":"t3","issue":"o/r#3","state":"parked","host":"wsl2","note":"approval waiting: a Bash prompt"}]}' '{}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.targets.t1' <<<"$output")" = "waiting" ]
  [ "$(jq -r '.targets.t2' <<<"$output")" = "needs_you" ]
  [ "$(jq -r '.targets.t3' <<<"$output")" = "needs_you" ]
}

@test "a thread already in its target group causes no move" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"awaiting_ci","host":"wsl2","wait":"awaiting_ci"}]' '{"t1":"waiting"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves | length' <<<"$output")" -eq 0 ]
}

@test "a thread in the wrong group gets an ungroup then a group move" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"parked","host":"wsl2","wait":"needs_owner"}]' '{"t1":"workers"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves[0].action' <<<"$output")" = "ungroup" ]
  [ "$(jq -r '.moves[1].action' <<<"$output")" = "group" ]
  [ "$(jq -r '.moves[1].group' <<<"$output")" = "needs_you" ]
}

@test "a thread with no group gets only a group move" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"running","host":"wsl2"}]' '{"t1":null}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves | length' <<<"$output")" -eq 1 ]
  [ "$(jq -r '.moves[0].action' <<<"$output")" = "group" ]
  [ "$(jq -r '.moves[0].group' <<<"$output")" = "workers" ]
}

@test "a thread left with no group after a half-finished move is corrected on the next plan" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"awaiting_ci","host":"wsl2","wait":"awaiting_ci"}]' '{"t1":null}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves[0].group' <<<"$output")" = "waiting" ]
}

@test "group ids, names and icons come from the one file" {
  [ -f "$GROUP_FILE" ]
  [ "$(jq -r '.groups.workers.id' "$GROUP_FILE")" = "00000000-0000-4000-8000-000000000001" ]
  [ "$(jq -r '.groups.waiting.name' "$GROUP_FILE")" = "Waiting" ]
  [ "$(jq -r '.groups.needs_you.name' "$GROUP_FILE")" = "Needs you" ]
}

@test "an unknown slot state fails loudly, never a guessed group" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"bogus","host":"wsl2","wait":"none"}]' '{}'
  [ "$status" -ne 0 ]
}

@test "a slot with an unknown host fails loudly" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"running","host":"mars"}]' '{}'
  [ "$status" -ne 0 ]
}

@test "a homelab thread's moves carry its environmentId, a local thread's carry null" {
  run plan '[{"thread_id":"h1","environmentId":"env-homelab","issue":"o/r#1","state":"parked","host":"homelab","wait":"needs_owner"},{"thread_id":"t2","issue":"o/r#2","state":"running","host":"wsl2"}]' '{"h1":"workers","t2":null}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves[] | select(.thread_id=="h1") | .environmentId' <<<"$output" | sort -u)" = "env-homelab" ]
  [ "$(jq -r '.moves[] | select(.thread_id=="t2") | .environmentId' <<<"$output")" = "null" ]
}

@test "a slot_list homelab row with no environmentId takes --homelab-environment, not null" {
  run plan '{"slots":[{"thread_id":"h1","issue":"o/r#1","state":"running","host":"homelab"}]}' '{"h1":null}' --homelab-environment env-homelab
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves[0].environmentId' <<<"$output")" = "env-homelab" ]
}

@test "a homelab row with no environment id and no --homelab-environment fails, never a null environment" {
  run plan '{"slots":[{"thread_id":"h1","issue":"o/r#1","state":"running","host":"homelab"}]}' '{"h1":null}'
  [ "$status" -ne 0 ]
}

@test "a missing group id is listed in create once, and a saved id stops the second tick creating it" {
  local ids="$BATS_TEST_TMPDIR/ids.json"
  local slots='{"slots":[{"thread_id":"t1","issue":"o/r#1","state":"parked","host":"wsl2","note":"blocked on o/r#9"}]}'
  printf '%s' "$slots" | python3 "$SCRIPT" plan --current <(printf '%s' '{"t1":"workers"}') --ids "$ids" >"$BATS_TEST_TMPDIR/first.json"
  [ "$(jq -r '.create | join(",")' "$BATS_TEST_TMPDIR/first.json")" = "waiting" ]
  printf '%s' '{"waiting":"11111111-2222-3333-4444-555555555555"}' >"$ids"
  printf '%s' "$slots" | python3 "$SCRIPT" plan --current <(printf '%s' '{"t1":"workers"}') --ids "$ids" >"$BATS_TEST_TMPDIR/second.json"
  [ "$(jq -r '.create | length' "$BATS_TEST_TMPDIR/second.json")" -eq 0 ]
  [ "$(jq -r '.group_ids.waiting' "$BATS_TEST_TMPDIR/second.json")" = "11111111-2222-3333-4444-555555555555" ]
}

@test "a group whose id is set in the repo file is never listed in create" {
  run plan '[{"thread_id":"t1","issue":"o/r#1","state":"running","host":"wsl2"}]' '{}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.create | length' <<<"$output")" -eq 0 ]
}

@test "a thread that left the slot list while in Waiting or Needs you is ungrouped, Workers is left alone (config#2911)" {
  run plan '[]' '{"t1":"waiting","t2":"needs_you","t3":"workers"}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.moves | length' <<<"$output")" -eq 2 ]
  [ "$(jq -r '[.moves[] | select(.action=="ungroup") | .thread_id] | sort | join(",")' <<<"$output")" = "t1,t2" ]
  [ "$(jq -r '[.moves[] | select(.action=="group")] | length' <<<"$output")" -eq 0 ]
}
