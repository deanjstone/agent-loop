#!/usr/bin/env bats
#
# hooks/worker-pr-create-guard.py (config#2316): a PreToolUse hook that refuses a slot worker's plain PR creation
# (`gh pr create`, or T3's `pull_request_create`) so the PR is opened by scripts/worker/open-pr.sh, which writes the
# receipt the close check reads. A session is a worker when hooks/gh-role-mark.py wrote `worker` to its role file.
# Allowed: every other call, every other session, and any call the hook cannot read (it fails open).

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  HOOK="$(repo_root)/hooks/worker-pr-create-guard.py"
  ROLES="$HOME/.argus/loop-wake/roles"
  mkdir -p "$ROLES"
  printf 'worker' >"$ROLES/worker-session"
  export GH_CALLER_ROLE_DIR="$ROLES"
}

teardown() {
  teardown_fake_home
}

# fire JSON: run the hook with JSON on stdin.
fire() { run python3 "$HOOK" <<<"$1"; }

# bash_payload SESSION COMMAND: a PreToolUse payload for the Bash tool.
bash_payload() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "tool_name": "Bash", "tool_input": {"command": sys.argv[2]}}))' "$1" "$2"
}

# tool_payload SESSION TOOL: a PreToolUse payload for a non-Bash tool.
tool_payload() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "tool_name": sys.argv[2], "tool_input": {}}))' "$1" "$2"
}

@test "worker session: plain gh pr create is denied" {
  fire "$(bash_payload worker-session 'gh pr create --draft -R acme-org/config --title x --body-file /tmp/b')"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"permissionDecision": "deny"'* || "$output" == *'"permissionDecision":"deny"'* ]]
  [[ "$output" == *open-pr.sh* ]]
}

@test "worker session: gh pr create inside a chained command is denied" {
  fire "$(bash_payload worker-session 'git push -u origin HEAD && gh pr create --draft')"
  [[ "$output" == *deny* ]]
}

@test "worker session: T3 pull_request_create is denied" {
  fire "$(tool_payload worker-session mcp__t3-code__pull_request_create)"
  [ "$status" -eq 0 ]
  [[ "$output" == *deny* ]]
  [[ "$output" == *open-pr.sh* ]]
}

@test "worker session: open-pr.sh is allowed" {
  fire "$(bash_payload worker-session 'bash ~/repos/agent-loop/scripts/worker/open-pr.sh --issue acme-org/config#2316 --title t --body-file /tmp/b')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "worker session: gh pr view and gh pr checks are allowed" {
  fire "$(bash_payload worker-session 'gh pr view 12 --json state')"
  [ -z "$output" ]
  fire "$(bash_payload worker-session 'gh pr checks 12')"
  [ -z "$output" ]
}

@test "owner session with no role file: gh pr create is allowed" {
  fire "$(bash_payload owner-session 'gh pr create --draft')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a role file that is not worker does not deny" {
  printf 'tick' >"$ROLES/tick-session"
  fire "$(bash_payload tick-session 'gh pr create --draft')"
  [ -z "$output" ]
}

@test "unreadable stdin fails open" {
  fire 'not json'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a session id with path characters is never read as a role file" {
  printf 'worker' >"$HOME/escape"
  fire "$(bash_payload '../../escape' 'gh pr create --draft')"
  [ -z "$output" ]
}
