#!/usr/bin/env bats
# Tests for hooks/tick-background-guard.py (config#1967): a PreToolUse guard that
# refuses Bash/Agent with run_in_background and Monitor from the tick thread.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HOOK="$REPO_ROOT/hooks/tick-background-guard.py"
  TICK_DIR="$HOME/aquila/opsmgr"
  mkdir -p "$TICK_DIR/sub" "$HOME/aquila/opsmgr-old" "$HOME/elsewhere"
  export TICK_GUARD_STATE_DIR="$HOME/state"
  mkdir -p "$TICK_GUARD_STATE_DIR"
  printf 'tick-thread-1967\n' > "$TICK_GUARD_STATE_DIR/direction.thread"
  unset T3CODE_THREAD_ID
}

teardown() {
  teardown_fake_home
}

run_hook() {
  local payload="$1"
  run python3 "$HOOK" <<< "$payload"
}

denied() {
  [ "$status" -eq 2 ] || { echo "expected exit 2, got status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"Blocked by tick-background-guard:"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "expected exit 0, got status=$status output=$output" >&2; return 1; }
  [ -z "$output" ] || { echo "expected empty output, got: $output" >&2; return 1; }
}

# --- tick thread via T3CODE_THREAD_ID ----------------------------------------

@test "blocks Bash with run_in_background=true from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"gh run watch 123",run_in_background:true}}')"
  denied
  [[ "$output" == *"run_in_background"* ]]
}

@test "blocks Bash with run_in_background string true from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"sleep 5",run_in_background:"true"}}')"
  denied
  [[ "$output" == *"run_in_background"* ]]
}

@test "blocks Agent with run_in_background=true from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Agent",cwd:$cwd,tool_input:{prompt:"read issue",run_in_background:true}}')"
  denied
  [[ "$output" == *"run_in_background"* ]]
}

@test "blocks Monitor from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Monitor",cwd:$cwd,tool_input:{command:"tail -f /tmp/x"}}')"
  denied
  [[ "$output" == *"Monitor"* ]]
}

@test "allows foreground Bash and Agent from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"git status"}}')"
  allowed
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"git status",run_in_background:false}}')"
  allowed
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Agent",cwd:$cwd,tool_input:{prompt:"read issue"}}')"
  allowed
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Agent",cwd:$cwd,tool_input:{prompt:"read issue",run_in_background:false}}')"
  allowed
}

@test "allows unrelated tools from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Read",cwd:$cwd,tool_input:{file_path:"/tmp/x"}}')"
  allowed
}

# --- no in-tick wait: sleep >= 20 s or Bash timeout > 120 s (config#2588) ----

@test "blocks a Bash command with sleep 45 chained to another command from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"sleep 45; gh pr view 1"}}')"
  denied
  [[ "$output" == *"slot_await_ci"* ]]
  [[ "$output" == *"13a"* ]]
}

@test "blocks sleep of 20 s or more in any form" {
  export T3CODE_THREAD_ID=tick-thread-1967
  for cmd in "sleep 90" "sleep 20" "sleep 1m" "sleep 25s" "sleep 0.5m" "echo hi && sleep 21"; do
    run_hook "$(jq -nc --arg cwd "$HOME/aquila" --arg cmd "$cmd" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:$cmd}}')"
    denied
    [[ "$output" == *"slot_await_ci"* ]] || { echo "no slot_await_ci for: $cmd"; return 1; }
    [[ "$output" == *"13a"* ]] || { echo "no step 13a for: $cmd"; return 1; }
  done
}

@test "blocks sleep from the tick workspace cwd" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"sleep 45; gh pr view 1"}}')"
  denied
  [[ "$output" == *"slot_await_ci"* ]]
}

@test "allows sleep under 20 s and mentions of sleep inside quoted text" {
  export T3CODE_THREAD_ID=tick-thread-1967
  for cmd in "sleep 2" "sleep 19" "sleep 0.5; echo done" "echo 'sleep 90'"; do
    run_hook "$(jq -nc --arg cwd "$HOME/aquila" --arg cmd "$cmd" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:$cmd}}')"
    allowed
  done
}

@test "blocks a Bash timeout over 120 s from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-1967
  for timeout in 120001 300000 600000; do
    run_hook "$(jq -nc --arg cwd "$HOME/aquila" --argjson t "$timeout" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"gh pr checks 1",timeout:$t}}')"
    denied
    [[ "$output" == *"slot_await_ci"* ]] || { echo "no slot_await_ci for timeout $timeout"; return 1; }
    [[ "$output" == *"13a"* ]] || { echo "no step 13a for timeout $timeout"; return 1; }
  done
}

@test "allows a Bash timeout of 120 s or less" {
  export T3CODE_THREAD_ID=tick-thread-1967
  for timeout in 120000 30000; do
    run_hook "$(jq -nc --arg cwd "$HOME/aquila" --argjson t "$timeout" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"gh pr checks 1",timeout:$t}}')"
    allowed
  done
}

# --- tick workspace via cwd --------------------------------------------------

@test "blocks background Bash, background Agent and Monitor from ~/aquila/opsmgr and subdirs" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"ls",run_in_background:true}}')"
  denied
  run_hook "$(jq -nc --arg cwd "$TICK_DIR/sub" '{tool_name:"Agent",cwd:$cwd,tool_input:{prompt:"x",run_in_background:true}}')"
  denied
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Monitor",cwd:$cwd,tool_input:{command:"ls"}}')"
  denied
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"ls"}}')"
  allowed
}

# --- non-tick sessions pass silently -----------------------------------------

@test "allows background Bash, background Agent and Monitor from non-tick threads" {
  export T3CODE_THREAD_ID=owner-chat-thread
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"ls",run_in_background:true}}')"
  allowed
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Agent",cwd:$cwd,tool_input:{prompt:"x",run_in_background:true}}')"
  allowed
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Monitor",cwd:$cwd,tool_input:{command:"ls"}}')"
  allowed
}

@test "allows non-tick cwd prefix traps and missing direction.thread" {
  run_hook "$(jq -nc --arg cwd "$HOME/aquila/opsmgr-old" '{tool_name:"Monitor",cwd:$cwd,tool_input:{command:"ls"}}')"
  allowed

  rm -f "$TICK_GUARD_STATE_DIR/direction.thread"
  export T3CODE_THREAD_ID=tick-thread-1967
  run_hook "$(jq -nc --arg cwd "$HOME/aquila" '{tool_name:"Monitor",cwd:$cwd,tool_input:{command:"ls"}}')"
  allowed

  printf '   \n' > "$TICK_GUARD_STATE_DIR/direction.thread"
  run_hook "$(jq -nc --arg cwd "$HOME/elsewhere" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"ls",run_in_background:true}}')"
  allowed
}

# --- fail closed on malformed input ------------------------------------------

@test "fails closed (exit 2) on invalid JSON stdin" {
  run_hook 'not json'
  denied
}

# --- settings.json wiring ----------------------------------------------------

