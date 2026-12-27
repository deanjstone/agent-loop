#!/usr/bin/env bats
# Tests for hooks/tick-upload-guard.py (config#2219): a PreToolUse guard that
# refuses a worker-brief upload from the tick thread (the config#2182 order).

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HOOK="$REPO_ROOT/hooks/tick-upload-guard.py"
  TICK_DIR="$HOME/aquila/opsmgr"
  mkdir -p "$TICK_DIR/sub" "$HOME/elsewhere"
  export TICK_GUARD_STATE_DIR="$HOME/state"
  mkdir -p "$TICK_GUARD_STATE_DIR"
  printf 'tick-thread-2219\n' > "$TICK_GUARD_STATE_DIR/direction.thread"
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
  [[ "$output" == *"Blocked by tick-upload-guard:"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "expected exit 0, got status=$status output=$output" >&2; return 1; }
  [ -z "$output" ] || { echo "expected empty output, got: $output" >&2; return 1; }
}

# --- curl and wget uploads from the tick workspace ---------------------------

@test "blocks curl to the T3 attachment endpoint from the tick workspace" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"curl -s -X POST -F file=@/tmp/brief.md https://t3.example/api/attachments"}}')"
  denied
  [[ "$output" == *"config#2182"* ]]
}

@test "blocks curl to the attachment endpoint from a tick subdirectory" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR/sub" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"curl --form-string x=1 http://127.0.0.1:3773/attachments/upload"}}')"
  denied
}

@test "blocks wget to an attachment URL from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-2219
  run_hook "$(jq -nc --arg cwd "$HOME/elsewhere" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"wget --post-file brief.md https://t3.example/attachment"}}')"
  denied
}

@test "blocks a curl upload hidden behind a chained command from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-2219
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"cd /tmp && curl -T brief.md \"$URL/attachments\""}}')"
  denied
}

# --- the upload tool is refused too, by the same order -----------------------

@test "blocks the t3_attachment_prepare_upload tool from the tick thread" {
  export T3CODE_THREAD_ID=tick-thread-2219
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"mcp__t3-code__t3_attachment_prepare_upload",cwd:$cwd,tool_input:{fileName:"brief.md"}}')"
  denied
}

# --- allowed ------------------------------------------------------------------

@test "allows an ordinary curl from the tick workspace" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"curl -s https://api.github.com/zen"}}')"
  allowed
}

@test "allows gh commands from the tick workspace" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"gh issue view 2219 -R acme-org/config"}}')"
  allowed
}

@test "allows a curl to an attachment URL from a session that is not the tick" {
  run_hook "$(jq -nc --arg cwd "$HOME/elsewhere" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"curl -F file=@a.png https://t3.example/attachments"}}')"
  allowed
}

@test "allows the attachment tool from a session that is not the tick" {
  run_hook "$(jq -nc --arg cwd "$HOME/elsewhere" '{tool_name:"mcp__t3-code__t3_attachment_prepare_upload",cwd:$cwd,tool_input:{fileName:"a.png"}}')"
  allowed
}

@test "allows a Bash command that only mentions attachments without a transfer tool" {
  run_hook "$(jq -nc --arg cwd "$TICK_DIR" '{tool_name:"Bash",cwd:$cwd,tool_input:{command:"grep -r attachments docs/"}}')"
  allowed
}

# --- fail closed ---------------------------------------------------------------

@test "blocks malformed hook input" {
  run python3 "$HOOK" <<< "not json"
  denied
}

# --- settings.json wiring ------------------------------------------------------

