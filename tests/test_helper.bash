# Shared setup for bats tests. Isolates HOME per test so scripts that write
# to $HOME (registry.json, session stubs, git hooks) never touch the real
# filesystem or CONTEXT vault.

setup_fake_home() {
  FAKE_HOME="$(mktemp -d)"
  # The pinned agent-guardrails tree is read from the real cache (config#2509), so a test does not clone
  # it again inside its throwaway HOME. Set before HOME moves.
  export ARGUS_GUARDRAILS_CACHE="${ARGUS_GUARDRAILS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/argus/agent-guardrails}"
  export HOME="$FAKE_HOME"
  # The one private value the hooks read (example_conf#1430): a fake, never the real tailnet name.
  export ARGUS_CONFIG_TAILNET_HOST_HOMELAB="homelab.example.invalid"
  mkdir -p "$HOME/.config/agent-loop"
  cat > "$HOME/.config/agent-loop/settings.env" <<EOF
AGENT_LOOP_DOMAIN=example.invalid
ARGUS_CONFIG_TAILNET_HOST_HOMELAB=homelab.example.invalid
ARGUS_VAULT_ROOT=$HOME/vault
AGENT_LOOP_GH_OWNER=deanjstone
AGENT_LOOP_GH_ORG=acme-org
AGENT_LOOP_CONFIG_REPO_OLD=acme-org/example_conf
AGENT_LOOP_CONFIG_REPO_NEW=acme-org/config
ARGUS_CONFIG_DIRNAME=example_conf
AGENT_LOOP_HUB_REPO=acme-org/example_hub
AGENT_LOOP_PROMOTION_REPOS_PATH=apps/example_hub/promotion-repos.txt
AGENT_LOOP_MEMORY_REPO=deanjstone/example_memory
TICK_PREP_CAPTURE_DIR=$HOME/example_memory/00.INBOX
EOF
  # board-items.sh retries a failed read after a backoff; tests must not wait it out.
  export BOARD_RETRY_DELAY=0
}

# assert_fake_home: refuses (status 1, a line on stderr) unless HOME is the throwaway directory
# setup_fake_home made, under the temp root. Call it before any write under $HOME/.argus, so a
# helper run outside Bats, or with setup_fake_home skipped, cannot overwrite the real loop-state
# tokens or direction.thread (example_conf#1621).
assert_fake_home() {
  local tmp_root="${TMPDIR:-/tmp}"
  tmp_root="${tmp_root%/}"
  if [[ -z "${FAKE_HOME:-}" || "${HOME:-}" != "$FAKE_HOME" || "$FAKE_HOME" != "$tmp_root"/* ]]; then
    echo "refusing: HOME (${HOME:-unset}) is not a setup_fake_home directory under $tmp_root" >&2
    return 1
  fi
}

# teardown_fake_home: removes the fake home. A detached writer can still be adding files under it
# (git's auto gc in a bare remote), which makes `rm -rf` fail with "Directory not empty", so it
# retries a few times before giving up (example_conf#1853).
teardown_fake_home() {
  [[ -n "${FAKE_HOME:-}" && -d "$FAKE_HOME" ]] || return 0
  local attempts=0
  while ((attempts < 10)); do
    rm -rf "$FAKE_HOME" 2>/dev/null && [[ ! -e "$FAKE_HOME" ]] && return 0
    attempts=$((attempts + 1))
    sleep 0.2
  done
  rm -rf "$FAKE_HOME"
}

repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd
}

# checkout_fetch_depth <workflow-file> <push|pull_request>: the fetch-depth the checkout step gets
# for that event, evaluated the way GitHub evaluates `event == 'push' && A || B`: the number 0 is
# falsy and falls through to B, the string '0' is truthy (example_conf#1540).
checkout_fetch_depth() {
  local file="$1" event="$2" line push_val else_val
  line=$(grep -E '^ +fetch-depth: ' "$file")
  local re="github.event_name == 'push' && ([^ ]+) \|\| ([^ ]+) \}\}"
  if [[ "$line" =~ $re ]]; then
    push_val="${BASH_REMATCH[1]}"
    else_val="${BASH_REMATCH[2]}"
    if [[ "$event" == push && "$push_val" != 0 ]]; then
      echo "${push_val//\'/}"
    else
      echo "${else_val//\'/}"
    fi
  else
    echo "${line##*fetch-depth: }"
  fi
}

# wait_for_server_port <port-file> <pid> <stderr-file> <label>: wait for a
# background fake server to write its port. The budget is wall clock
# (SERVER_START_TIMEOUT seconds, default 30), not a count of sleeps: on a loaded
# runner the sleeps run long and process start-up costs time the count ignores.
# A server that has already exited fails at once, with its stderr.
wait_for_server_port() {
  local port_file="$1" pid="$2" stderr_file="$3" label="$4"
  local budget="${SERVER_START_TIMEOUT:-30}"
  local deadline=$((SECONDS + budget))
  until [ -s "$port_file" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "$label exited before it was ready:" >&2
      cat "$stderr_file" >&2
      return 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "$label did not start within ${budget}s" >&2
      cat "$stderr_file" >&2
      return 1
    fi
    sleep 0.05
  done
}

# forbid_network_tools: puts a stub ssh and gh first on PATH. A call is logged
# to $HOME/netguard-calls.txt and fails with 97; the scripts under test swallow
# errors, so assert_no_network_calls (call it in teardown) is what turns a
# call into a red test. Call after setup_fake_home.
forbid_network_tools() {
  mkdir -p "$HOME/netguard"
  local tool
  for tool in ssh gh; do
    cat >"$HOME/netguard/$tool" <<SH
#!/usr/bin/env bash
echo "$tool \$*" >>"$HOME/netguard-calls.txt"
echo "network guard: a test reached the real $tool: \$*" >&2
exit 97
SH
    chmod +x "$HOME/netguard/$tool"
  done
  export PATH="$HOME/netguard:$PATH"
}

assert_no_network_calls() {
  [ ! -s "$HOME/netguard-calls.txt" ] || { cat "$HOME/netguard-calls.txt" >&2; return 1; }
}

# A local fake of the ops hub's briefings routes (tests/fake_briefings_api.py).
# Call after setup_fake_home: it points the briefing hooks at the fake, with a
# throwaway device token and window-state dir, so no test reaches the real hub.
start_fake_briefings_api() {
  assert_fake_home || return 1
  API_DIR="$HOME/fake-api"
  mkdir -p "$API_DIR" "$HOME/.argus/sample_board"
  python3 -I "$(repo_root)/tests/fake_briefings_api.py" "$API_DIR" 2>"$API_DIR/stderr" &
  API_PID=$!
  wait_for_server_port "$API_DIR/port" "$API_PID" "$API_DIR/stderr" "fake briefings API" || return 1
  local port
  port=$(cat "$API_DIR/port")
  export BRIEFINGS_API_URL="http://127.0.0.1:${port}"
  printf 'fake-token\n' >"$HOME/.argus/sample_board/token"
  export BRIEFING_STATE_DIR="$HOME/briefing-state"
  unset NOTICE_BOARD_TOKEN
}

stop_fake_briefings_api() {
  if [[ -n "${API_PID:-}" ]]; then
    kill "$API_PID" 2>/dev/null || true
    wait "$API_PID" 2>/dev/null || true
  fi
}

# One fake briefings API for a whole file, for files whose tests never run in
# parallel (set BATS_NO_PARALLELIZE_WITHIN_FILE=true in the file). Call
# start_shared_fake_briefings_api from setup_file and stop_shared_fake_briefings_api
# from teardown_file; use_shared_fake_briefings_api goes in setup, after
# setup_fake_home, and empties the shared server's briefings, request log and
# "fail" switch so each test starts from a fresh fake.
start_shared_fake_briefings_api() {
  export API_DIR="$BATS_FILE_TMPDIR/fake-api"
  mkdir -p "$API_DIR"
  python3 -I "$(repo_root)/tests/fake_briefings_api.py" "$API_DIR" 2>"$API_DIR/stderr" 3>&- &
  export API_PID=$!
  wait_for_server_port "$API_DIR/port" "$API_PID" "$API_DIR/stderr" "fake briefings API" || return 1
}

stop_shared_fake_briefings_api() {
  kill "$API_PID" 2>/dev/null || true
}

use_shared_fake_briefings_api() {
  assert_fake_home || return 1
  rm -f "$API_DIR"/briefings/* "$API_DIR/requests.jsonl" "$API_DIR/fail"
  mkdir -p "$HOME/.argus/sample_board"
  local port
  port=$(cat "$API_DIR/port")
  export BRIEFINGS_API_URL="http://127.0.0.1:${port}"
  printf 'fake-token\n' >"$HOME/.argus/sample_board/token"
  export BRIEFING_STATE_DIR="$HOME/briefing-state"
  unset NOTICE_BOARD_TOKEN
}

# seed_briefing <date> [news]: a briefing already on the fake API.
seed_briefing() {
  printf '{"date":"%s","ops":[],"news":%s,"memories":[]}' "$1" \
    "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${2:-news for $1}")" \
    >"$API_DIR/briefings/$1.json"
}

# record_window <date> <instant>: the window end a published briefing left behind.
record_window() {
  mkdir -p "$BRIEFING_STATE_DIR"
  printf '%s\n' "$2" >"$BRIEFING_STATE_DIR/window-until-$1"
}

# directives_result <yaml>: loop-state's `directives_read` result for a directives record
# written as YAML. A `version:` line becomes the entry's version (the record has none, as in
# loop-state, argus#1067); without one the version is 1. Prints the JSON; needs PyYAML.
directives_result() {
  python3 -c '
import json, sys, yaml
data = yaml.safe_load(sys.argv[1]) or {}
version = data.pop("version", 1)
print(json.dumps({"directives": {"version": version, "set_at": "2026-11-07T00:00:00.000Z", "set_by": None,
                                 "source": "import", "reason": "fixture", "record": data}}, default=str))
' "$1"
}
