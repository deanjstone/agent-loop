#!/usr/bin/env bats
# Tests for hooks/brief-upload-guard.py (config#2182): a PreToolUse guard that refuses
# any attempt to upload a worker brief to T3's attachment endpoint, which raised an
# approval prompt and stalled the tick for 2.5 hours. The brief goes inline or as a file path.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  HOOK="$REPO_ROOT/hooks/brief-upload-guard.py"
}

run_hook() {
  local payload="$1"
  run python3 "$HOOK" <<< "$payload"
}

denied() {
  [ "$status" -eq 2 ] || { echo "expected exit 2, got status=$status output=$output" >&2; return 1; }
  [[ "$output" == *"Blocked by brief-upload-guard:"* ]]
}

allowed() {
  [ "$status" -eq 0 ] || { echo "expected exit 0, got status=$status output=$output" >&2; return 1; }
  [ -z "$output" ] || { echo "expected empty output, got: $output" >&2; return 1; }
}

bash_payload() {
  jq -nc --arg command "$1" '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:$command}}'
}

@test "blocks the config#2182 curl upload to the T3 attachment endpoint" {
  run_hook "$(bash_payload 'curl -X POST --data-binary @brief-context-557.md http://127.0.0.1:3773/api/attachments/upload/abc123')"
  denied
  [[ "$output" == *"~/.argus/loop-wake/briefs/"* ]]
}

@test "blocks a multipart upload to the attachment endpoint on localhost" {
  run_hook "$(bash_payload 'curl -F file=@brief.md http://localhost:3773/api/attachments/upload/tok')"
  denied
}

@test "blocks any command that names the attachment upload path" {
  run_hook "$(bash_payload 'python3 -c "print(1)" && curl --form-string x=1 https://example.invalid/api/attachments/upload/t')"
  denied
}

@test "blocks the T3 attachment prepare-upload tool" {
  run_hook '{"tool_name":"mcp__t3-code__t3_attachment_prepare_upload","cwd":"/tmp","tool_input":{}}'
  denied
  [[ "$output" == *"launch message"* ]]
}

@test "allows ordinary commands" {
  run_hook "$(bash_payload 'git status --short')"
  allowed
}

@test "allows a curl that reads a public URL" {
  run_hook "$(bash_payload 'curl -s https://example.invalid/health')"
  allowed
}

@test "allows reading the saved brief file" {
  run_hook "$(bash_payload 'cat ~/.argus/loop-wake/briefs/brief-config-2182.md')"
  allowed
}

@test "allows other T3 tools" {
  run_hook '{"tool_name":"mcp__t3-code__t3_thread_read","cwd":"/tmp","tool_input":{}}'
  allowed
}

@test "malformed hook input is refused (fails closed)" {
  run_hook 'not json'
  denied
}
