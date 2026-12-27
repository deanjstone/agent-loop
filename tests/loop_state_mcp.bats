# The loop-state MCP (argus apps/loop-state-mcp, example_conf#669) is an HTTP MCP server on
# the exhosta's tailnet. The caller's role comes from its bearer token. One user-scope
# registration serves every session: its headersHelper sends the token of the role whose
# workspace the session runs in (the charter map, envs/hstb/charters.txt), and the `worker`
# token anywhere else. A local-scope entry per workspace would need that workspace's trust
# dialog accepted before Claude Code runs its headersHelper, so it is not used.
#
#   hooks/loop-state-mcp-headers.mjs        the headersHelper
#   scripts/loop-state-client-token.sh      writes the three tokens from BWS
#   register_loop_state_mcp (scripts/lib.sh) the ~/.claude.json entry
#
# NOTE: scripts/lib.sh defines a run() helper that shadows bats' built-in `run`, so the
# register_* tests capture output by redirecting to a file.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HELPER="$REPO_ROOT/hooks/loop-state-mcp-headers.mjs"
  SCRIPT="$REPO_ROOT/scripts/loop-state-client-token.sh"
  STUB_BIN="$HOME/bin"
  mkdir -p "$STUB_BIN" "$HOME/aquila/sub" "$HOME/afk" "$HOME/aquila-other" "$HOME/aquila-chat/sub" "$HOME/elsewhere" "$HOME/.claude"
  export PATH="$STUB_BIN:$PATH"
  export BWS_TOKEN_FILE="$HOME/.bws_token"
  echo 'BWS_ACCESS_TOKEN=fake-access-token' > "$BWS_TOKEN_FILE"
  unset LOOP_STATE_TOKEN CLAUDE_PID T3CODE_THREAD_ID
  export LOOP_STATE_CHARTERS="$HOME/charters.txt"
  printf '# comment\n\ndirection:~/aquila\nafk:~/afk\n' > "$LOOP_STATE_CHARTERS"
  AFK="afk-secret-0123456789abcdefghij"
  DIRECTION="direction-secret-0123456789abcdef"
  WORKER="worker-secret-0123456789abcdefgh"
}

teardown() {
  [[ -n "${SESSION_PID:-}" ]] && kill "$SESSION_PID" 2>/dev/null
  teardown_fake_home
}

write_tokens() {
  mkdir -p "$HOME/.argus/loop-state"
  printf '%s\n' "$AFK" > "$HOME/.argus/loop-state/afk.token"
  printf '%s\n' "$DIRECTION" > "$HOME/.argus/loop-state/direction.token"
  printf '%s\n' "$WORKER" > "$HOME/.argus/loop-state/worker.token"
}

# A stand-in Claude process whose cwd is the session's directory.
start_session_in() {
  (cd "$1" && exec sleep 30) &
  SESSION_PID=$!
}

# Runs the helper the way Claude Code runs a user-scope one: from ~/.claude, with CLAUDE_PID.
helper_for_session_in() {
  start_session_in "$1"
  run bash -c "cd '$HOME/.claude' && CLAUDE_PID=$SESSION_PID node '$HELPER'"
}

bearer() { jq -r '.Authorization' <<<"$output"; }

stub_bws() {
  cat > "$STUB_BIN/bws" <<EOF
#!/usr/bin/env bash
[[ "\$*" != *"--access-token"* && "\${BWS_ACCESS_TOKEN:-}" == fake-access-token ]] || { echo "bad args: \$*" >&2; exit 2; }
echo '$1'
EOF
  chmod +x "$STUB_BIN/bws"
}

all_secrets() {
  stub_bws "[{\"key\":\"loop-state-token-afk\",\"value\":\"$AFK\"},{\"key\":\"loop-state-token-direction\",\"value\":\"$DIRECTION\"},{\"key\":\"loop-state-token-worker\",\"value\":\"$WORKER\"},{\"key\":\"other\",\"value\":\"x\"}]"
}

# --- headersHelper -----------------------------------------------------------

@test "the helper picks the token by workspace: direction for Aquila and below, afk for AFK, worker for anywhere else" {
  write_tokens

  helper_for_session_in "$HOME/aquila"
  [ "$status" -eq 0 ] || { echo "case: aquila" >&2; return 1; }
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: aquila" >&2; return 1; }
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ] || { echo "case: aquila" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila/sub"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: aquila/sub" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/afk"
  [ "$status" -eq 0 ] || { echo "case: afk" >&2; return 1; }
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: afk" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/elsewhere"
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: elsewhere" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila-other"
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: aquila-other (shared name prefix)" >&2; return 1; }
}

# Under `claude -p` and the SDK's stream-json mode (what T3 runs) a user-scope helper gets no
# CLAUDE_PID and runs in the config dir (seen live, Claude Code 2.1.302). The session's
# directory is then the cwd of the nearest ancestor process named `claude`.
@test "without CLAUDE_PID, the nearest ancestor named claude gives the session's directory" {
  write_tokens
  mkdir -p "$HOME/fakeclaude"
  # A direct #!/bin/bash shebang keeps the command name `claude`; /usr/bin/env would not.
  cat > "$HOME/fakeclaude/claude" <<EOF
#!/bin/bash
cd "\$1" && env -C '$HOME/.claude' node '$HELPER'
EOF
  chmod +x "$HOME/fakeclaude/claude"

  run "$HOME/fakeclaude/claude" "$HOME/aquila"
  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer $DIRECTION" ]

  run "$HOME/fakeclaude/claude" "$HOME/elsewhere"
  [ "$(bearer)" = "Bearer $WORKER" ]
}

@test "without CLAUDE_PID, the nearest ancestor named agy gives the session's directory (config#2373)" {
  write_tokens
  mkdir -p "$HOME/fakeagy" "$HOME/.gemini"
  cat > "$HOME/fakeagy/agy" <<EOF
#!/bin/bash
cd "\$1" && env -C '$HOME/.gemini' node '$HELPER'
EOF
  chmod +x "$HOME/fakeagy/agy"

  run "$HOME/fakeagy/agy" "$HOME/aquila"
  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer $DIRECTION" ]

  run "$HOME/fakeagy/agy" "$HOME/elsewhere"
  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer $WORKER" ]
}

@test "without CLAUDE_PID, non-Claude harness ancestors (opencode, kiro-cli, codex, cursor-agent) resolve session cwd (config#2139)" {
  write_tokens
  mkdir -p "$HOME/fakeharness" "$HOME/.config"
  local harness
  for harness in opencode kiro-cli codex cursor-agent; do
    cat > "$HOME/fakeharness/$harness" <<EOF
#!/bin/bash
cd "\$1" && env -C '$HOME/.config' node '$HELPER' --as-afk
EOF
    chmod +x "$HOME/fakeharness/$harness"
    run "$HOME/fakeharness/$harness" "$HOME/aquila"
    [ "$status" -eq 0 ] || { echo "case: $harness aquila" >&2; return 1; }
    [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: $harness aquila got $(bearer)" >&2; return 1; }
    run "$HOME/fakeharness/$harness" "$HOME/elsewhere"
    [ "$status" -eq 0 ] || { echo "case: $harness elsewhere" >&2; return 1; }
    [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: $harness elsewhere got $(bearer)" >&2; return 1; }
  done
}

@test "with an unreadable CLAUDE_PID and no claude ancestor it falls back to its own cwd" {
  write_tokens

  # Detached, so no claude ancestor (such as an agent session running these tests) is found.
  setsid -f bash -c "cd '$HOME/aquila' && CLAUDE_PID=999999999 node '$HELPER' > '$HOME/headers.json'; touch '$HOME/done'"
  for _ in $(seq 100); do [[ -e "$HOME/done" ]] && break; sleep 0.1; done

  output="$(cat "$HOME/headers.json")"
  [ "$(bearer)" = "Bearer $DIRECTION" ]
}

@test "a missing charter map means every session is a worker" {
  write_tokens
  export LOOP_STATE_CHARTERS="$HOME/missing.txt"

  helper_for_session_in "$HOME/aquila"

  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer $WORKER" ]
}

@test "the helper fails, naming the token script, when the role has no token, plain or --as-afk" {
  helper_for_session_in "$HOME/afk"
  [ "$status" -ne 0 ] || { echo "case: plain afk, no tokens" >&2; return 1; }
  [[ "$output" == *"loop-state-client-token.sh"* ]] || { echo "case: plain afk, no tokens" >&2; return 1; }

  kill "$SESSION_PID"
  mkdir -p "$HOME/.argus/loop-state"
  printf '%s\n' "$DIRECTION" > "$HOME/.argus/loop-state/direction.token"
  helper_as_afk_for_session_in "$HOME/aquila"
  [ "$status" -ne 0 ] || { echo "case: --as-afk, afk token missing" >&2; return 1; }
  [[ "$output" == *"loop-state-client-token.sh"* ]] || { echo "case: --as-afk, afk token missing" >&2; return 1; }
}

@test "LOOP_STATE_TOKEN overrides the token file" {
  write_tokens

  run bash -c "cd '$HOME/elsewhere' && LOOP_STATE_TOKEN=env-token-0123456789abcdefghij node '$HELPER'"

  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer env-token-0123456789abcdefghij" ]
}

# argus/51: the server refuses a call whose caller_thread_id differs from X-T3-Thread-Id. T3 sets
# T3CODE_THREAD_ID in each Claude process's env and the helper runs as its child, so the helper
# forwards it; a fork is a new T3 thread, so it carries its own id, not its parent's.
@test "T3CODE_THREAD_ID is sent as X-T3-Thread-Id next to an unchanged bearer, for every role and --as-afk" {
  write_tokens
  export T3CODE_THREAD_ID="thread-aaaa-1111"

  helper_for_session_in "$HOME/elsewhere"
  [ "$status" -eq 0 ] || { echo "case: worker" >&2; return 1; }
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: worker" >&2; return 1; }
  [ "$(jq -r '."X-T3-Thread-Id"' <<<"$output")" = "thread-aaaa-1111" ] || { echo "case: worker" >&2; return 1; }
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization,X-T3-Thread-Id" ] || { echo "case: worker" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: direction" >&2; return 1; }
  [ "$(jq -r '."X-T3-Thread-Id"' <<<"$output")" = "thread-aaaa-1111" ] || { echo "case: direction" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/aquila"
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: --as-afk" >&2; return 1; }
  [ "$(jq -r '."X-T3-Thread-Id"' <<<"$output")" = "thread-aaaa-1111" ] || { echo "case: --as-afk" >&2; return 1; }
}

@test "the header is left out, not sent empty, when T3CODE_THREAD_ID is unset, empty or blank" {
  write_tokens

  helper_for_session_in "$HOME/aquila"
  [ "$status" -eq 0 ] || { echo "case: unset" >&2; return 1; }
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: unset" >&2; return 1; }
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ] || { echo "case: unset" >&2; return 1; }

  kill "$SESSION_PID"
  T3CODE_THREAD_ID="" helper_for_session_in "$HOME/aquila"
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ] || { echo "case: empty" >&2; return 1; }

  kill "$SESSION_PID"
  T3CODE_THREAD_ID="   " helper_for_session_in "$HOME/aquila"
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ] || { echo "case: blank" >&2; return 1; }
}

# --- client token script -----------------------------------------------------

@test "writes each role's token, owner-only, and never prints a token" {
  all_secrets

  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.argus/loop-state/afk.token")" = "$AFK" ]
  [ "$(cat "$HOME/.argus/loop-state/direction.token")" = "$DIRECTION" ]
  [ "$(cat "$HOME/.argus/loop-state/worker.token")" = "$WORKER" ]
  [ "$(stat -c %a "$HOME/.argus/loop-state/worker.token")" = "600" ]
  [ "$(stat -c %a "$HOME/.argus/loop-state")" = "700" ]
  [[ "$output" != *"$AFK"* ]]
  [[ "$output" != *"$DIRECTION"* ]]
  [[ "$output" != *"$WORKER"* ]]
}

@test "fails before writing anything when a role's token is missing from BWS" {
  stub_bws "[{\"key\":\"loop-state-token-afk\",\"value\":\"$AFK\"},{\"key\":\"loop-state-token-worker\",\"value\":\"$WORKER\"}]"

  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"loop-state-token-direction"* ]]
  [ ! -e "$HOME/.argus/loop-state/afk.token" ]
}

@test "--dry-run writes nothing" {
  all_secrets

  run bash "$SCRIPT" --dry-run

  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run]"* ]]
  [ ! -e "$HOME/.argus/loop-state" ]
}

# --- registration ------------------------------------------------------------

setup_registration() {
  # shellcheck source=/dev/null
  source "$REPO_ROOT/scripts/lib.sh"
  export DRY_RUN=0
  CLAUDE_JSON="$HOME/.claude.json"
}

@test "the helper runs on the stable fnm node when there is one" {
  setup_registration
  write_tokens
  mkdir -p "$HOME/.local/share/fnm/aliases/default/bin"
  touch "$HOME/.local/share/fnm/aliases/default/bin/node"
  chmod +x "$HOME/.local/share/fnm/aliases/default/bin/node"

  register_loop_state_mcp > /dev/null

  [ "$(jq -r '.mcpServers."loop-state".headersHelper' "$CLAUDE_JSON")" = "$HOME/.local/share/fnm/aliases/default/bin/node $HOME/.argus/hooks/loop-state-mcp-headers.mjs" ]
}

@test "registers nothing, and says how to fix it, until the tokens are written" {
  setup_registration

  register_loop_state_mcp > "$HOME/out.txt"

  [ ! -e "$CLAUDE_JSON" ]
  grep -q "loop-state-client-token.sh" "$HOME/out.txt"
}

@test "dry run writes nothing" {
  setup_registration
  write_tokens

  DRY_RUN=1 register_loop_state_mcp > "$HOME/out.txt"

  [ ! -e "$CLAUDE_JSON" ]
  grep -q "\[dry-run\]" "$HOME/out.txt"
}

@test "the committed charter map gives the tick its nested workspace, ~/aquila/opsmgr (example_conf#1622)" {
  write_tokens
  unset LOOP_STATE_CHARTERS
  mkdir -p "$HOME/aquila/opsmgr"

  helper_for_session_in "$HOME/aquila/opsmgr"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: plain tick" >&2; return 1; }
  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/aquila/opsmgr"
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: as-afk tick" >&2; return 1; }
}

@test "the retired ~/aquila/tick is no longer a tick workspace: --as-afk there sends the worker token (config#2366)" {
  write_tokens
  unset LOOP_STATE_CHARTERS
  mkdir -p "$HOME/aquila/tick"

  helper_as_afk_for_session_in "$HOME/aquila/tick"
  [ "$(bearer)" = "Bearer $WORKER" ]
}

# --- the second server, loop-state-afk (example_conf#797) --------------------
#
# loop-state takes the role from the token alone and only `afk` may start, park, close and free
# slots, so the merged orchestrator thread in Aquila's workspace needs both tokens at once: the
# `loop-state` entry sends direction, `loop-state-afk` (the helper run with --as-afk) sends afk.

helper_as_afk_for_session_in() {
  start_session_in "$1"
  run bash -c "cd '$HOME/.claude' && CLAUDE_PID=$SESSION_PID node '$HELPER' --as-afk"
}

@test "registers loop-state and loop-state-afk on the same URL, and neither carries a token" {
  setup_registration
  write_tokens

  register_loop_state_mcp > "$HOME/out.txt"

  [ "$(jq -r '.mcpServers | keys | join(",")' "$CLAUDE_JSON")" = "loop-state,loop-state-afk" ]
  [ "$(jq -r '.mcpServers."loop-state".type' "$CLAUDE_JSON")" = "http" ]
  [ "$(jq -r '.mcpServers."loop-state".url' "$CLAUDE_JSON")" = "https://exhosta.example.invalid:3791/mcp" ]
  [[ "$(jq -r '.mcpServers."loop-state".headersHelper' "$CLAUDE_JSON")" == *" $HOME/.argus/hooks/loop-state-mcp-headers.mjs" ]]
  [ "$(jq -r '.projects // {} | length' "$CLAUDE_JSON")" = "0" ]
  [ "$(jq -r '.mcpServers."loop-state-afk".type' "$CLAUDE_JSON")" = "http" ]
  [ "$(jq -r '.mcpServers."loop-state-afk".url' "$CLAUDE_JSON")" = "$(jq -r '.mcpServers."loop-state".url' "$CLAUDE_JSON")" ]
  [[ "$(jq -r '.mcpServers."loop-state-afk".headersHelper' "$CLAUDE_JSON")" == *" $HOME/.argus/hooks/loop-state-mcp-headers.mjs --as-afk" ]]
  [ "$(jq -r '.mcpServers."loop-state".headersHelper | contains("--as-afk")' "$CLAUDE_JSON")" = "false" ]
  [ "$(jq -r '[.mcpServers[] | has("headers")] | any' "$CLAUDE_JSON")" = "false" ]
  ! grep -q "$AFK\|$DIRECTION\|$WORKER" "$CLAUDE_JSON"
}

@test "loop-state is always loaded (no ToolSearch step), loop-state-afk is not (config#2490)" {
  setup_registration
  write_tokens

  register_loop_state_mcp > "$HOME/out.txt"

  [ "$(jq -r '.mcpServers."loop-state".alwaysLoad' "$CLAUDE_JSON")" = "true" ]
  [ "$(jq -r '.mcpServers."loop-state-afk" | has("alwaysLoad")' "$CLAUDE_JSON")" = "false" ]
}

@test "an install that already has loop-state still gains loop-state-afk" {
  setup_registration
  write_tokens
  jq -n '{mcpServers: {"loop-state": {type: "http", url: "https://example.invalid/mcp"}}}' > "$CLAUDE_JSON"

  register_loop_state_mcp > "$HOME/out.txt"

  [ "$(jq -r '.mcpServers."loop-state".url' "$CLAUDE_JSON")" = "https://example.invalid/mcp" ]
  [ "$(jq -r '.mcpServers."loop-state-afk".type' "$CLAUDE_JSON")" = "http" ]
}

@test "--as-afk picks afk for Aquila's and the AFK workspace and worker anywhere else, while the plain helper sends direction" {
  write_tokens

  helper_as_afk_for_session_in "$HOME/aquila"
  [ "$status" -eq 0 ] || { echo "case: as-afk aquila" >&2; return 1; }
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: as-afk aquila" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: plain aquila" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/afk"
  [ "$status" -eq 0 ] || { echo "case: as-afk afk" >&2; return 1; }
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: as-afk afk" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/elsewhere"
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: as-afk elsewhere" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/aquila-other"
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: as-afk aquila-other" >&2; return 1; }
}

# --- the owner chat of the split tick (example_conf#1535) ---------------------
#
# The owner chat runs in its own workspace, `owner:~/aquila-chat:owner-chat`. It calls owner_turn,
# a direction tool, so the plain `loop-state` entry sends it the direction token; the server then
# refuses every other write from its registered thread id (argus#54). It holds no afk token:
# `loop-state-afk` sends it the worker token, like any session outside an orchestrator workspace.

@test "the owner chat's workspace gets the direction token on loop-state and the worker token on loop-state-afk (example_conf#1535)" {
  write_tokens
  printf 'direction:~/aquila:orchestrator\nowner:~/aquila-chat:owner-chat\nafk:~/afk\n' > "$LOOP_STATE_CHARTERS"

  helper_for_session_in "$HOME/aquila-chat"
  [ "$status" -eq 0 ] || { echo "case: plain chat" >&2; return 1; }
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: plain chat" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila-chat/sub"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: plain chat sub" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/aquila-chat"
  [ "$status" -eq 0 ] || { echo "case: as-afk chat" >&2; return 1; }
  [ "$(bearer)" = "Bearer $WORKER" ] || { echo "case: as-afk chat" >&2; return 1; }

  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$HOME/aquila"
  [ "$(bearer)" = "Bearer $AFK" ] || { echo "case: as-afk aquila unchanged" >&2; return 1; }

  kill "$SESSION_PID"
  helper_for_session_in "$HOME/aquila"
  [ "$(bearer)" = "Bearer $DIRECTION" ] || { echo "case: plain aquila unchanged" >&2; return 1; }
}

@test "the committed charter map gives the owner role to ~/aquila and worker to ~/aquila-chat (example_conf#1622, config#1627)" {
  write_tokens
  unset LOOP_STATE_CHARTERS

  expect_tokens "$HOME/aquila" "$DIRECTION" "$WORKER"
  expect_tokens "$HOME/aquila-chat" "$WORKER" "$WORKER"
}

# --- the nested layout (example_conf#1622, owner decisions 13-14) -------------
#
# ~/aquila is the owner's pathway (owner role) and the tick sits inside it at ~/aquila/opsmgr
# (direction role). The most specific workspace wins, across every role, so the tick keeps both
# orchestrator tokens while the rest of ~/aquila holds only direction for owner_turn and worker on
# loop-state-afk.

nested_map() {
  printf 'direction:~/aquila/opsmgr:orchestrator\nowner:~/aquila:aquila\nafk:~/afk\n' > "$LOOP_STATE_CHARTERS"
  mkdir -p "$HOME/aquila/opsmgr/sub" "$HOME/aquila/research"
}

# expect_tokens <dir> <plain token> <--as-afk token>
expect_tokens() {
  helper_for_session_in "$1"
  [ "$status" -eq 0 ] || { echo "case: plain $1 status=$status $output" >&2; return 1; }
  [ "$(bearer)" = "Bearer $2" ] || { echo "case: plain $1 got $(bearer)" >&2; return 1; }
  kill "$SESSION_PID"
  helper_as_afk_for_session_in "$1"
  [ "$status" -eq 0 ] || { echo "case: as-afk $1 status=$status $output" >&2; return 1; }
  [ "$(bearer)" = "Bearer $3" ] || { echo "case: as-afk $1 got $(bearer)" >&2; return 1; }
  kill "$SESSION_PID"
}

@test "nested layout: the tick subdir gets both orchestrator tokens, the most specific workspace winning over ~/aquila" {
  write_tokens
  nested_map
  expect_tokens "$HOME/aquila/opsmgr" "$DIRECTION" "$AFK"
  expect_tokens "$HOME/aquila/opsmgr/sub" "$DIRECTION" "$AFK"
}

@test "the most specific workspace wins across roles: an owner workspace inside an orchestrator one is owner" {
  write_tokens
  printf 'direction:~/aquila\nowner:~/aquila/chat\n' > "$LOOP_STATE_CHARTERS"
  mkdir -p "$HOME/aquila/chat/sub"
  expect_tokens "$HOME/aquila/chat/sub" "$DIRECTION" "$WORKER"
  expect_tokens "$HOME/aquila" "$DIRECTION" "$AFK"
}

@test "nested layout: the aquila root and a child dir outside tick get the owner role" {
  write_tokens
  nested_map
  expect_tokens "$HOME/aquila" "$DIRECTION" "$WORKER"
  expect_tokens "$HOME/aquila/research" "$DIRECTION" "$WORKER"
}

@test "nested layout: retired owner-retired role is ignored and falls back to worker (config#1627)" {
  write_tokens
  printf 'direction:~/aquila/opsmgr:orchestrator\nowner:~/aquila:aquila\nowner-retired:~/aquila-chat:aquila\nafk:~/afk\n' > "$LOOP_STATE_CHARTERS"
  expect_tokens "$HOME/aquila-chat" "$WORKER" "$WORKER"
  expect_tokens "$HOME/aquila-chat/sub" "$WORKER" "$WORKER"
}

@test "nested layout: an unrelated dir, or a sibling sharing the prefix, is a worker" {
  write_tokens
  nested_map
  expect_tokens "$HOME/elsewhere" "$WORKER" "$WORKER"
  expect_tokens "$HOME/aquila-other" "$WORKER" "$WORKER"
  expect_tokens "$HOME/afk" "$AFK" "$AFK"
}

@test "--as-afk ignores LOOP_STATE_TOKEN, which belongs to the plain entry" {
  write_tokens

  start_session_in "$HOME/aquila"
  run bash -c "cd '$HOME/.claude' && CLAUDE_PID=$SESSION_PID LOOP_STATE_TOKEN=env-token-0123456789abcdefghij node '$HELPER' --as-afk"

  [ "$status" -eq 0 ]
  [ "$(bearer)" = "Bearer $AFK" ]
}


# --- the tick by thread id (example_conf#1812) --------------------------------
#
# The tick is the direction lease holder, identified by its T3 thread id in
# <state>/direction.thread, not by its directory. So the tick can sit in the owner's ~/aquila
# (the "Aquila" project) and still get both orchestrator tokens, while the owner chat there, a
# different thread, keeps the owner token.

lease_thread() {
  mkdir -p "$HOME/.argus/loop-wake"
  printf '%s\n' "$1" > "$HOME/.argus/loop-wake/direction.thread"
}

@test "the tick in the owner's ~/aquila gets the orchestrator tokens when its thread is the lease holder" {
  write_tokens
  nested_map
  lease_thread "thread-tick-1812"
  export T3CODE_THREAD_ID="thread-tick-1812"
  expect_tokens "$HOME/aquila" "$DIRECTION" "$AFK"
  expect_tokens "$HOME/aquila/research" "$DIRECTION" "$AFK"
  expect_tokens "$HOME/elsewhere" "$DIRECTION" "$AFK"
}

@test "the owner chat in ~/aquila keeps the owner token when another thread holds the lease" {
  write_tokens
  nested_map
  lease_thread "thread-tick-1812"
  export T3CODE_THREAD_ID="thread-owner-chat-1"
  expect_tokens "$HOME/aquila" "$DIRECTION" "$WORKER"
}

@test "with no direction.thread file, a session in ~/aquila is the owner, whatever its thread id" {
  write_tokens
  nested_map
  export T3CODE_THREAD_ID="thread-tick-1812"
  expect_tokens "$HOME/aquila" "$DIRECTION" "$WORKER"
}

@test "an empty or unset thread id never matches the lease, so the directory decides" {
  write_tokens
  nested_map
  lease_thread ""
  export T3CODE_THREAD_ID=""
  expect_tokens "$HOME/aquila" "$DIRECTION" "$WORKER"
  expect_tokens "$HOME/elsewhere" "$WORKER" "$WORKER"
}

# --- Codex (config#2079) -----------------------------------------------------
#
# Codex reads MCP servers from ~/.codex/config.toml, not ~/.claude.json, so a Codex slot worker
# had no loop-state tools (no slot_await_ci, no slot_report). The same two entries go there, with
# http_headers_helper (Codex's dynamic-header command) running the same helper.

setup_codex() {
  setup_registration
  export CODEX_CONFIG="$HOME/.codex/config.toml"
  mkdir -p "$HOME/.codex"
}

@test "Codex: writes loop-state and loop-state-afk to config.toml on the same URL, with the helper and no token" {
  setup_codex
  write_tokens

  register_codex_loop_state_mcp > "$HOME/out.txt"

  grep -qF '[mcp_servers.loop-state]' "$CODEX_CONFIG"
  grep -qF '[mcp_servers.loop-state-afk]' "$CODEX_CONFIG"
  grep -qF 'url = "https://exhosta.example.invalid:3791/mcp"' "$CODEX_CONFIG"
  grep -qF "http_headers_helper = \"" "$CODEX_CONFIG"
  grep -qF " $HOME/.argus/hooks/loop-state-mcp-headers.mjs\"" "$CODEX_CONFIG"
  grep -qF " $HOME/.argus/hooks/loop-state-mcp-headers.mjs --as-afk\"" "$CODEX_CONFIG"
  ! grep -q "$AFK\|$DIRECTION\|$WORKER" "$CODEX_CONFIG"
}

@test "Codex: keeps every existing line of config.toml and registers nothing twice" {
  setup_codex
  write_tokens
  printf '[projects."/home/example"]\ntrust_level = "trusted"\n' > "$CODEX_CONFIG"

  register_codex_loop_state_mcp > "$HOME/out.txt"
  register_codex_loop_state_mcp > "$HOME/out2.txt"

  grep -qF 'trust_level = "trusted"' "$CODEX_CONFIG"
  [ "$(grep -c '^\[mcp_servers.loop-state\]$' "$CODEX_CONFIG")" -eq 1 ]
  [ "$(grep -c '^\[mcp_servers.loop-state-afk\]$' "$CODEX_CONFIG")" -eq 1 ]
  grep -q "already registered" "$HOME/out2.txt"
}

@test "Codex: registers nothing, and says how to fix it, until the tokens are written" {
  setup_codex

  register_codex_loop_state_mcp > "$HOME/out.txt"

  [ ! -e "$CODEX_CONFIG" ]
  grep -q "loop-state-client-token.sh" "$HOME/out.txt"
}

@test "Codex: dry run writes nothing" {
  setup_codex
  write_tokens

  DRY_RUN=1 register_codex_loop_state_mcp > "$HOME/out.txt"

  [ ! -e "$CODEX_CONFIG" ]
  grep -q "\[dry-run\]" "$HOME/out.txt"
}
