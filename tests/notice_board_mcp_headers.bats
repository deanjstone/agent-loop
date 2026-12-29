# hooks/sample_board-mcp-headers.mjs is the headersHelper for the sample_board
# MCP server (argus#477). Claude Code runs it in the session's working
# directory, so it sends the device token and names the repo; the server
# normalises the origin. Node and builtins only, so the same file serves WSL2
# and native Windows.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HELPER="$REPO_ROOT/hooks/sample_board-mcp-headers.mjs"
  TOKEN="device-token-0123456789abcdef"
  mkdir -p "$HOME/.argus/sample_board"
  printf '%s\n' "$TOKEN" > "$HOME/.argus/sample_board/token"
  unset NOTICE_BOARD_TOKEN CLAUDE_PID
  WORK="$HOME/work"
  mkdir -p "$WORK"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
}

teardown() {
  teardown_fake_home
}

make_repo() {
  git init -q "$WORK/$1"
  [[ -n "${2:-}" ]] && git -C "$WORK/$1" remote add origin "$2"
  return 0
}

# Runs the helper so its own cwd is the session directory, detached from this
# test runner's process tree: a runner under an agent session (comm `claude`)
# would otherwise be found as the session ancestor, whose cwd is not the test's.
helper_in() { # dir [env assignment]
  local dir="$1" assign="${2:-}"
  local out="$HOME/helper-out.json" err="$HOME/helper-err.txt"
  local status_file="$HOME/helper-status" done_file="$HOME/helper-done"
  rm -f "$out" "$err" "$status_file" "$done_file"
  setsid -f bash -c "cd '$dir' && ${assign:+env $assign} node '$HELPER' > '$out' 2> '$err'; printf '%s\n' \$? > '$status_file'; touch '$done_file'"
  local _
  for _ in $(seq 100); do [[ -e "$done_file" ]] && break; sleep 0.1; done
  [[ -e "$done_file" ]] || { echo "helper did not finish: $(cat "$err" 2>/dev/null)" >&2; return 1; }
  output="$(cat "$out")"
  status="$(cat "$status_file")"
}

@test "sends the token and the raw origin from a repo's working directory" {
  make_repo app git@github.com:deanjstone/argus.git
  mkdir -p "$WORK/app/src/deep"

  helper_in "$WORK/app/src/deep"

  [ "$status" -eq 0 ]
  [ "$(jq -r '.Authorization' <<<"$output")" = "Bearer $TOKEN" ]
  [ "$(jq -r '."X-Board-Origin"' <<<"$output")" = "git@github.com:deanjstone/argus.git" ]
  [ "$(jq -r 'has("X-Board-Repo")' <<<"$output")" = "false" ]
}

@test "a committed .sample_board-id wins and is sent as the repo key" {
  make_repo app https://github.com/deanjstone/argus.git
  printf 'argus-main\n' > "$WORK/app/.sample_board-id"

  helper_in "$WORK/app"

  [ "$status" -eq 0 ]
  [ "$(jq -r '."X-Board-Repo"' <<<"$output")" = "argus-main" ]
  [ "$(jq -r 'has("X-Board-Origin")' <<<"$output")" = "false" ]
}

@test "outside a repo, or without an origin, it sends the token alone" {
  make_repo bare

  helper_in "$WORK"
  [ "$status" -eq 0 ]
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ]

  helper_in "$WORK/bare"
  [ "$status" -eq 0 ]
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "Authorization" ]
}

@test "NOTICE_BOARD_TOKEN overrides the token file" {
  run bash -c "cd '$WORK' && NOTICE_BOARD_TOKEN=env-token-0123456789abcdef node '$HELPER'"

  [ "$status" -eq 0 ]
  [ "$(jq -r '.Authorization' <<<"$output")" = "Bearer env-token-0123456789abcdef" ]
}

@test "fails loudly, naming the setup script, when there is no token" {
  rm "$HOME/.argus/sample_board/token"

  run bash -c "cd '$WORK' && node '$HELPER' 2>&1"

  [ "$status" -eq 1 ]
  [[ "$output" == *"sample_board-client-token.sh"* ]]
  [[ "$output" != *"Bearer"* ]]
}

# A user-scope server's headersHelper runs in ~/.claude, not the session's
# directory (seen live, Claude Code 2.1.287). CLAUDE_PID is set, and on Linux
# /proc/<pid>/cwd is the session's directory.
@test "names the repo of the Claude process in CLAUDE_PID, not the helper's own cwd" {
  make_repo app git@github.com:deanjstone/argus.git
  mkdir -p "$HOME/.claude"
  (cd "$WORK/app" && exec sleep 30) &
  claude_pid=$!

  run bash -c "cd '$HOME/.claude' && CLAUDE_PID=$claude_pid node '$HELPER'"
  kill "$claude_pid"

  [ "$status" -eq 0 ]
  [ "$(jq -r '."X-Board-Origin"' <<<"$output")" = "git@github.com:deanjstone/argus.git" ]
}

@test "with an unreadable CLAUDE_PID, falls back to its own cwd" {
  make_repo app git@github.com:deanjstone/argus.git

  helper_in "$WORK/app" CLAUDE_PID=999999999

  [ "$status" -eq 0 ]
  [ "$(jq -r '."X-Board-Origin"' <<<"$output")" = "git@github.com:deanjstone/argus.git" ]
}
