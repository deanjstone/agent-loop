load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/board-items.sh"
  setup_fake_home
  mkdir -p "$HOME/bin"
  export GH_BIN="$HOME/bin/gh"
  export BOARD_CACHE_FILE="$HOME/cache/board.json"
  # The label reader is stood in by a script that forwards to the fake gh, so
  # each read is one line in gh-calls.txt and gh's exit code and stderr pass
  # straight through, as backlog-labels.py's do.
  printf 'import os, subprocess, sys\nsys.exit(subprocess.call([os.environ["GH_BIN"]] + sys.argv[1:]))\n' >"$HOME/forward-labels.py"
  export BACKLOG_LABELS_SCRIPT="$HOME/forward-labels.py"
  gh_returns '{"items":[{"id":"i1"}]}'
}

teardown() {
  teardown_fake_home
}

# Fake gh that logs each call's argv and prints $1 as the item-list payload.
gh_returns() {
  cat >"$GH_BIN" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$HOME/gh-calls.txt"
cat <<'JSON'
$1
JSON
SH
  chmod +x "$GH_BIN"
}

gh_fails() {
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh-calls.txt"\necho "rate limit" >&2\nexit 1\n' "$HOME" >"$GH_BIN"
  chmod +x "$GH_BIN"
}

gh_calls() {
  [ -f "$HOME/gh-calls.txt" ] && wc -l <"$HOME/gh-calls.txt" | tr -d ' ' || echo 0
}

@test "prints the labelled backlog's item-list-shaped JSON, read through backlog-labels.py items and never the board" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "case: default read" >&2; return 1; }
  [[ "$output" == *'"id":"i1"'* ]] || { echo "case: default read" >&2; return 1; }
  [ "$(cat "$HOME/gh-calls.txt")" = "items" ] || { echo "case: default read" >&2; return 1; }

  rm -f "$BOARD_CACHE_FILE"
  fake_labels_script '{"items":[{"wave":"W1","content":{"number":1}}]}'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "case: item-list-shaped labels output" >&2; return 1; }
  [[ "$output" == *'"wave":"W1"'* ]] || { echo "case: item-list-shaped labels output" >&2; return 1; }
  [ "$(cat "$HOME/labels-calls.txt")" = "items" ] || { echo "case: item-list-shaped labels output" >&2; return 1; }
}

@test "a second read inside the TTL is served from cache without calling gh" {
  bash "$SCRIPT" >/dev/null
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"id":"i1"'* ]]
  [ "$(gh_calls)" -eq 1 ]
}

@test "an expired cache is refetched" {
  bash "$SCRIPT" >/dev/null
  touch -d "20 minutes ago" "$BOARD_CACHE_FILE"
  gh_returns '{"items":[{"id":"i2"}]}'
  run bash "$SCRIPT"
  [[ "$output" == *'"id":"i2"'* ]]
}

@test "BOARD_CACHE_TTL=0 forces a live read and refreshes the cache" {
  bash "$SCRIPT" >/dev/null
  gh_returns '{"items":[{"id":"i2"}]}'
  BOARD_CACHE_TTL=0 run bash "$SCRIPT"
  [[ "$output" == *'"id":"i2"'* ]]
  run bash "$SCRIPT"
  [[ "$output" == *'"id":"i2"'* ]]
}

@test "a failed fetch never replaces a good cache" {
  bash "$SCRIPT" >/dev/null
  gh_fails
  BOARD_CACHE_TTL=0 run bash "$SCRIPT"
  gh_returns '{"items":[{"id":"unused"}]}'
  run bash "$SCRIPT"
  [[ "$output" == *'"id":"i1"'* ]]
}

# Fake gh that fails its first $1 calls (message on stderr), then succeeds.
gh_fails_first() {
  cat >"$GH_BIN" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$HOME/gh-calls.txt"
if [ "\$(wc -l <"$HOME/gh-calls.txt")" -le $1 ]; then echo "gh: secondary rate limit" >&2; exit 1; fi
echo '{"items":[{"id":"i1"}]}'
SH
  chmod +x "$GH_BIN"
}

# Runs the script with stdout and stderr captured apart: $HOME/out, $HOME/err.
run_split() {
  run bash -c "bash '$SCRIPT' >'$HOME/out' 2>'$HOME/err'"
}

@test "a failed fetch exits non-zero, prints nothing on stdout, puts gh's own message on stderr, and retries once only" {
  gh_fails
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rate limit"* ]]
  [[ "$output" == *"could not read the labelled backlog for deanjstone"* ]]
  [ "$(gh_calls)" -eq 2 ]

  run bash -c "bash '$SCRIPT' 2>/dev/null"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "a failed first read is retried once, after BOARD_RETRY_DELAY seconds, and the second read is served" {
  gh_fails_first 1
  # Nanoseconds, not $SECONDS: its whole-second ticks made this flake.
  start=$(date +%s%N)
  BOARD_RETRY_DELAY=2 run_split
  [ $(( ($(date +%s%N) - start) / 1000000 )) -ge 1900 ]
  [ "$status" -eq 0 ]
  [[ "$(cat "$HOME/out")" == *'"id":"i1"'* ]]
  [ "$(gh_calls)" -eq 2 ]
  [[ "$(cat "$HOME/err")" == *"secondary rate limit"* ]]
  [[ "$(cat "$HOME/err")" != *"WARN"* ]]
}

@test "a malformed response is retried like a failed one and is not cached" {
  gh_returns 'not json'
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [ "$(gh_calls)" -eq 2 ]
  [ ! -f "$BOARD_CACHE_FILE" ]
}

@test "when both reads fail, a cache under 24h old is served with a warning and exit 0, its age is not refreshed, and BOARD_STALE_FLAG gets its age" {
  export BOARD_STALE_FLAG="$HOME/stale-flag"
  bash "$SCRIPT" >/dev/null
  [ ! -s "$BOARD_STALE_FLAG" ]
  touch -d "3 hours ago" "$BOARD_CACHE_FILE"
  before=$(stat -c %Y "$BOARD_CACHE_FILE")
  gh_fails
  run_split
  [ "$status" -eq 0 ]
  [[ "$(cat "$HOME/out")" == *'"id":"i1"'* ]]
  [[ "$(cat "$HOME/err")" == *"[board-items] WARN: serving cached backlog from 3h"* ]]
  [ "$(stat -c %Y "$BOARD_CACHE_FILE")" -eq "$before" ]
  [[ "$(cat "$BOARD_STALE_FLAG")" == "3h"* ]]
}

@test "BOARD_CACHE_TTL=0 also falls back to the stale cache" {
  bash "$SCRIPT" >/dev/null
  gh_fails
  BOARD_CACHE_TTL=0 run_split
  [ "$status" -eq 0 ]
  [[ "$(cat "$HOME/err")" == *"WARN: serving cached backlog"* ]]
}

@test "when both reads fail, a cache over 24h old is not served, and BOARD_STALE_MAX sets how old a cache may be served" {
  bash "$SCRIPT" >/dev/null
  touch -d "25 hours ago" "$BOARD_CACHE_FILE"
  gh_fails
  run_split
  [ "$status" -ne 0 ]
  [ ! -s "$HOME/out" ]
  [[ "$(cat "$HOME/err")" == *"ERROR: could not read the labelled backlog"* ]]

  touch -d "3 hours ago" "$BOARD_CACHE_FILE"
  BOARD_STALE_MAX=3600 run_split
  [ "$status" -ne 0 ]
}

@test "a corrupt cache is not served as a fallback" {
  mkdir -p "$(dirname "$BOARD_CACHE_FILE")"
  echo 'not json' >"$BOARD_CACHE_FILE"
  touch -d "3 hours ago" "$BOARD_CACHE_FILE"
  gh_fails
  run_split
  [ "$status" -ne 0 ]
  [ ! -s "$HOME/out" ]
}

@test "concurrent cold reads fetch the board once" {
  cat >"$GH_BIN" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$HOME/gh-calls.txt"
sleep 1
echo '{"items":[{"id":"i1"}]}'
SH
  chmod +x "$GH_BIN"
  for _ in 1 2 3 4; do bash "$SCRIPT" >/dev/null & done
  wait
  [ "$(gh_calls)" -eq 1 ]
}

# --- the label reader itself ---

fake_labels_script() {
  cat >"$HOME/backlog-labels.py" <<PY
import sys
open("$HOME/labels-calls.txt", "a").write(" ".join(sys.argv[1:]) + "\\n")
print('$1')
PY
  export BACKLOG_LABELS_SCRIPT="$HOME/backlog-labels.py"
}

