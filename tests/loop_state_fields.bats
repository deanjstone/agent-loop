#!/usr/bin/env bats
#
# scripts/loop-state-fields.py (config#2492): a loop-state read that prints only the fields asked
# for, so a caller that needs six of status_read's 7k characters does not carry the rest. The
# unfiltered status_read call is unchanged.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  SCRIPT="$REPO_ROOT/scripts/loop-state-fields.py"
  RESULT="$HOME/result.json"
  cat > "$RESULT" <<'JSON'
{
  "slots": {"cap": 3, "used": 1, "free": 2},
  "pressure": {"window_used_percent": 23, "budget_rung": "no_opus", "weekly_pace": 1.094, "budget_exempt_issues": ["a/b#1", "a/b#2"]},
  "needs_owner": ["acme-org/config#2366"],
  "errors": [],
  "wake": {"long": "x"}
}
JSON
}

teardown() {
  teardown_fake_home
}

@test "prints only the dotted paths asked for, keyed by path" {
  LOOP_STATE_RESULT_FILE="$RESULT" run --separate-stderr python3 "$SCRIPT" pressure.budget_rung slots.used needs_owner
  [ "$status" -eq 0 ]
  [ "$output" = '{"pressure.budget_rung":"no_opus","slots.used":1,"needs_owner":["acme-org/config#2366"]}' ]
}

@test "a whole object is returned when the path names one" {
  LOOP_STATE_RESULT_FILE="$RESULT" run --separate-stderr python3 "$SCRIPT" slots
  [ "$status" -eq 0 ]
  [ "$output" = '{"slots":{"cap":3,"used":1,"free":2}}' ]
}

@test "a path that is absent is null, never dropped" {
  LOOP_STATE_RESULT_FILE="$RESULT" run --separate-stderr python3 "$SCRIPT" pressure.nope slots.cap
  [ "$status" -eq 0 ]
  [ "$output" = '{"pressure.nope":null,"slots.cap":3}' ]
}

@test "the output is far smaller than the result it filters" {
  LOOP_STATE_RESULT_FILE="$RESULT" run --separate-stderr python3 "$SCRIPT" slots.used
  [ "${#output}" -lt "$(wc -c < "$RESULT")" ]
}

@test "no path is a usage error" {
  LOOP_STATE_RESULT_FILE="$RESULT" run --separate-stderr python3 "$SCRIPT"
  [ "$status" -eq 64 ]
  [[ "$stderr" == *usage* ]]
}

@test "an unreadable result exits 1 and says why" {
  LOOP_STATE_RESULT_FILE="$HOME/missing.json" run --separate-stderr python3 "$SCRIPT" slots
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *loop-state-fields* ]]
}

@test "with no loop-state to reach it exits 1 naming the reason" {
  LOOP_WAKE_URL="http://127.0.0.1:9" LOOP_WAKE_TOKEN_DIR="$HOME/none" run --separate-stderr python3 "$SCRIPT" slots
  [ "$status" -eq 1 ]
  [[ "$stderr" == *loop-state-fields* ]]
}
