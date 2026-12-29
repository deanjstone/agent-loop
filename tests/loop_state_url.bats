load test_helper.bash

bats_require_minimum_version 1.5.0

# The loop-state base URL has one resolver, hooks/directives_effective.py (loop_state_url, also its
# --loop-state-url flag). With neither the URL variable nor the private value, homelab reads
# loop-state at http://127.0.0.1:3791 and WSL2 reports `no loop-state URL` (example_conf#1492,
# after example_conf#1462 did the same for the notice board). The unit cases are in
# tests/test_directives_effective.py; these run each reader: directives_effective.py,
# backlog-labels.py queue --ranked and loop-wake.sh. t3-auto-update.sh is in
# tests/t3_auto_update_channels_gates.bats.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  unset EXAMPLE_REPO_TAILNET_HOST_EXHOSTA LOOP_WAKE_URL LOOP_WAKE_HOST BACKLOG_DIRECTIVES LOOP_STATE_LOCAL_URL
  STUB="$(mktemp -d)"
  export PATH="$STUB:$PATH"
  export LOOP_WAKE_TOKEN_DIR="$HOME/.argus/loop-state"
  mkdir -p "$LOOP_WAKE_TOKEN_DIR" "$HOME/.argus/loop-wake"
  printf 'tok-afk-SECRET-0123456789\n' > "$LOOP_WAKE_TOKEN_DIR/afk.token"
  printf 'tok-direction-SECRET-0123456789\n' > "$LOOP_WAKE_TOKEN_DIR/direction.token"
  echo thread-direction > "$HOME/.argus/loop-wake/direction.thread"
  # A curl that records the URL it was given and cannot connect: the URL is the whole assertion.
  cat > "$STUB/curl" <<STUBCURL
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in http://*|https://*) echo "\$a" >> "$STUB/urls" ;; esac; done
echo "curl: (7) Failed to connect" >&2
exit 7
STUBCURL
  chmod +x "$STUB/curl"
  [ ! -e "$HOME/.argus/private/EXAMPLE_REPO_TAILNET_HOST_EXHOSTA" ]
}

teardown() {
  teardown_fake_home
  rm -rf "$STUB"
}

# ---- the helper's flag ---------------------------------------------------------------------

@test "--loop-state-url: homelab prints the local server, WSL2 exits 1 with the reason (example_conf#1492)" {
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --loop-state-url --host homelab
  [ "$status" -eq 0 ]
  [ "$output" = "http://127.0.0.1:3791" ]
  run --separate-stderr python3 "$REPO_ROOT/hooks/directives_effective.py" --loop-state-url --host wsl2
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no loop-state URL"* ]]
}

@test "--loop-state-url: the URL variable, then the private value, win over the local server" {
  export EXAMPLE_REPO_TAILNET_HOST_EXHOSTA=box.example.invalid
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --loop-state-url --host homelab
  [ "$output" = "https://box.example.invalid:3791" ]
  LOOP_WAKE_URL=https://set.example.invalid:3791/ run python3 "$REPO_ROOT/hooks/directives_effective.py" --loop-state-url --host homelab
  [ "$output" = "https://set.example.invalid:3791" ]
}

# ---- directives_effective.py ---------------------------------------------------------------

@test "directives_effective.py: on homelab with no URL variable and no private-value file it reads the local loop-state" {
  LOOP_WAKE_HOST=homelab run python3 "$REPO_ROOT/hooks/directives_effective.py" --field max_slots
  [ "$status" -eq 1 ]
  [[ "$output" == *"unreachable at http://127.0.0.1:3791"* ]]
  [ "$(sort -u "$STUB/urls")" = "http://127.0.0.1:3791/mcp" ]
}

@test "directives_effective.py: on homelab the private value still wins over the local loop-state" {
  export EXAMPLE_REPO_TAILNET_HOST_EXHOSTA=box.example.invalid
  LOOP_WAKE_HOST=homelab run python3 "$REPO_ROOT/hooks/directives_effective.py" --field max_slots
  [ "$status" -eq 1 ]
  [ "$(sort -u "$STUB/urls")" = "https://box.example.invalid:3791/mcp" ]
}

@test "directives_effective.py: on wsl2 with no URL variable and no private-value file it reports no loop-state URL and does not try localhost" {
  LOOP_WAKE_HOST=wsl2 run python3 "$REPO_ROOT/hooks/directives_effective.py" --field max_slots
  [ "$status" -eq 1 ]
  [[ "$output" == *"no loop-state URL"* ]]
  [ ! -e "$STUB/urls" ]
}

# ---- backlog-labels.py queue --ranked ------------------------------------------------------

@test "backlog-labels.py queue --ranked: on homelab with no URL variable and no private-value file it reads the local loop-state" {
  LOOP_WAKE_HOST=homelab run python3 "$REPO_ROOT/hooks/backlog-labels.py" queue --takeable --ranked
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read the directives"* ]]
  [ "$(sort -u "$STUB/urls")" = "http://127.0.0.1:3791/mcp" ]
}

@test "backlog-labels.py queue --ranked: on homelab the private value still wins over the local loop-state" {
  export EXAMPLE_REPO_TAILNET_HOST_EXHOSTA=box.example.invalid
  LOOP_WAKE_HOST=homelab run python3 "$REPO_ROOT/hooks/backlog-labels.py" queue --takeable --ranked
  [ "$status" -ne 0 ]
  [ "$(sort -u "$STUB/urls")" = "https://box.example.invalid:3791/mcp" ]
}

@test "backlog-labels.py queue --ranked: on wsl2 with no URL variable and no private-value file it reports no loop-state URL and does not try localhost" {
  LOOP_WAKE_HOST=wsl2 run python3 "$REPO_ROOT/hooks/backlog-labels.py" queue --takeable --ranked
  [ "$status" -ne 0 ]
  [[ "$output" == *"no loop-state URL"* ]]
  [ ! -e "$STUB/urls" ]
}

# ---- loop-wake.sh --------------------------------------------------------------------------

loop_wake() {  # loop_wake HOST: the dry run against this checkout as the deploy copy
  LOOP_WAKE_HOST="$1" LOOP_WAKE_REPO="$REPO_ROOT" LOOP_WAKE_STATE_DIR="$HOME/.argus/loop-wake" \
    LOOP_WAKE_NOTIFY_CMD=true run bash "$REPO_ROOT/hooks/loop-wake.sh" direction --dry-run
}

@test "loop-wake.sh: on homelab with no URL variable and no private-value file it reads the local loop-state" {
  loop_wake homelab
  [ "$status" -eq 1 ]
  [[ "$output" == *"unreachable at http://127.0.0.1:3791"* ]]
  [ "$(sort -u "$STUB/urls")" = "http://127.0.0.1:3791/mcp" ]
}

@test "loop-wake.sh: on homelab the private value still wins over the local loop-state" {
  export EXAMPLE_REPO_TAILNET_HOST_EXHOSTA=box.example.invalid
  loop_wake homelab
  [ "$status" -eq 1 ]
  [ "$(sort -u "$STUB/urls")" = "https://box.example.invalid:3791/mcp" ]
}

@test "loop-wake.sh: on wsl2 with no URL variable and no private-value file it reports no loop-state URL and does not try localhost" {
  loop_wake wsl2
  [ "$status" -eq 1 ]
  [[ "$output" == *"no loop-state URL"* ]]
  [ ! -e "$STUB/urls" ]
}
