load test_helper.bash

# hooks/directives_effective.py (example_conf#1096): the directives with their
# time-boxed overrides applied, read from loop-state's directives record (example_conf#1154).
# The pure functions are covered by tests/test_directives_effective.py; these cases cover
# the CLI the tick runs, against a saved result or a stub curl standing in for loop-state.

setup() {
  REPO_ROOT="$(repo_root)"
  FIX="$(mktemp -d)"
}

teardown() {
  [ -n "${FIX:-}" ] && rm -rf "$FIX"
}

directives() {  # directives <record as YAML, with a version: line>: a saved directives_read result
  directives_result "$1" > "$FIX/directives.json"
}

BASE=$'version: 3\ncadence_minutes: 30\nmax_slots: 2\nhost_caps:\n  wsl2: 2\n  homelab: 1\nrepo_holds: []\ntake_next: []\nordering: []'
OV=$'overrides:\n  - key: max_slots\n    value: 1\n    until: 2026-11-04T18:00:00+11:00\n    reason: "Owner, 4 Nov 2026 11:00 AEDT: limit to one slot"'

@test "directives_effective: the unit tests pass" {
  run python3 -m unittest "$REPO_ROOT/tests/test_directives_effective.py"
  [ "$status" -eq 0 ]
}

@test "directives_effective: a live override shows in --field and in the JSON" {
  directives "$BASE"$'\n'"$OV"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-11-04T12:00:00+11:00 --field max_slots
  [ "$status" -eq 0 ]
  [ "$output" = 1 ]
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-11-04T12:00:00+11:00
  [ "$status" -eq 0 ]
  [ "$(jq -r '.max_slots, (.overrides_applied | length), (.overrides_expired | length), has("overrides")' <<<"$output" | paste -sd, -)" = "1,1,0,false" ]
}

@test "directives_effective: after until the base value returns and the entry is reported expired" {
  directives "$BASE"$'\n'"$OV"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-11-04T18:00:00+11:00
  [ "$status" -eq 0 ]
  [ "$(jq -r '.max_slots, (.overrides_applied | length), (.overrides_expired | length)' <<<"$output" | paste -sd, -)" = "2,0,1" ]
}

@test "directives_effective: --field host_caps prints host=N pairs and an absent key prints nothing" {
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --field host_caps
  [ "$output" = "wsl2=2,homelab=1" ]
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --field max_load
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "directives_effective: a record with no overrides key reads as the base" {
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --field max_slots
  [ "$output" = 2 ]
}

# A stub curl standing in for loop-state: it answers a stateless POST /mcp with the
# directives_read result in $FIX/directives.json, as the real server does (argus#1067).
loop_state() {
  mkdir -p "$FIX/bin" "$FIX/tokens"
  printf 'tok-afk-SECRET-0123456789\n' > "$FIX/tokens/afk.token"
  cat > "$FIX/bin/curl" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$FIX/curl.args"
[ -f "$FIX/curl_fails" ] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
python3 -c 'import json,sys; print(json.dumps({"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":open(sys.argv[1]).read()}]}}))' "$FIX/directives.json"
printf '\n200'
STUB
  chmod +x "$FIX/bin/curl"
  export PATH="$FIX/bin:$PATH" LOOP_WAKE_URL="https://loop-state.test:3791" LOOP_WAKE_TOKEN_DIR="$FIX/tokens"
}

@test "directives_effective: with no --file it reads loop-state, and the version is the result's" {
  directives "$BASE"
  loop_state
  run python3 "$REPO_ROOT/hooks/directives_effective.py"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.version, .max_slots, has("overrides_applied")' <<<"$output" | paste -sd, -)" = "3,2,true" ]
  grep -qx 'https://loop-state.test:3791/mcp' "$FIX/curl.args"
  if grep -q SECRET "$FIX/curl.args"; then return 1; fi
}

@test "directives_effective: --lease calls loop-state's lease_read and prints its owner_threads (config#2631)" {
  directives "$BASE"
  loop_state
  echo '{"owner_threads":{"wsl2":"thread-wsl2-chat","homelab":null}}' > "$FIX/directives.json"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --lease
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_threads.wsl2, (.owner_threads.homelab // "none")' <<<"$output" | paste -sd, -)" = "thread-wsl2-chat,none" ]
  grep -q '"name": "lease_read"' "$FIX/curl.args"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --lease --field max_slots
  [ "$status" -eq 64 ]
}

@test "directives_effective: --save keeps the fetched result in a mode-600 file that --file reads back" {
  directives "$BASE"
  loop_state
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --save "$FIX/saved.json" --field version
  [ "$status" -eq 0 ]
  [ "$output" = 3 ]
  [ "$(stat -c %a "$FIX/saved.json")" = 600 ]
  rm "$FIX/bin/curl"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/saved.json" --field max_slots
  [ "$output" = 2 ]
}

@test "directives_effective: --save cannot be combined with --file" {
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --save "$FIX/saved.json"
  [ "$status" -eq 64 ]
}

@test "directives_effective: unreachable loop-state and null directives each exit 1 with the reason, never an older copy" {
  directives "$BASE"
  loop_state
  touch "$FIX/curl_fails"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --field max_slots
  [ "$status" -eq 1 ]
  [[ "$output" == *"loop-state unreachable"* ]]
  rm "$FIX/curl_fails"
  echo '{"directives": null}' > "$FIX/directives.json"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --field max_slots
  [ "$status" -eq 1 ]
  [[ "$output" == *"directives: null"* ]]
}

@test "directives_effective: an unreadable file exits 1 and a bad --now exits 64" {
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/missing.json"
  [ "$status" -eq 1 ]
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-11-04
  [ "$status" -eq 64 ]
}

@test "directives_effective: --host resolves the gates for that host and drops host_gates (#1097)" {
  directives "$BASE"$'\nmax_load: 6\nmax_memory_pressure: 20\nhost_gates:\n  homelab:\n    max_load: 10\n    max_io_pressure: 60'
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host homelab
  [ "$status" -eq 0 ]
  jq -e '.max_load == 10 and .max_io_pressure == 60 and .max_memory_pressure == 20 and .host == "homelab" and (has("host_gates") | not)' <<<"$output"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host wsl2
  jq -e '.max_load == 6 and (has("max_io_pressure") | not)' <<<"$output"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host homelab --field max_load
  [ "$output" = 10 ]
}

@test "directives_effective: without --host the host_gates stay in the output (#1097)" {
  directives "$BASE"$'\nmax_load: 6\nhost_gates:\n  homelab:\n    max_load: 10'
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json"
  jq -e '.max_load == 6 and .host_gates.homelab.max_load == 10' <<<"$output"
}

@test "directives_effective: --host takes only wsl2 or homelab (#1097)" {
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host mac
  [ "$status" -ne 0 ]
}

@test "directives_effective: max_disk_percent resolves per host and a live override beats it (#390)" {
  directives "$BASE"$'\nmax_disk_percent: 90\nhost_gates:\n  homelab:\n    max_disk_percent: 85'
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host homelab --field max_disk_percent
  [ "$output" = 85 ]
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host wsl2 --field max_disk_percent
  [ "$output" = 90 ]
  directives "$BASE"$'\nmax_disk_percent: 90\nhost_gates:\n  homelab:\n    max_disk_percent: 85\noverrides:\n  - key: max_disk_percent\n    value: 70\n    until: 2026-11-30T18:00:00+11:00\n    reason: "Owner: tighter while the disk is cleaned"'
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-11-07T12:00:00+11:00 --host homelab --field max_disk_percent
  [ "$output" = 70 ]
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --now 2026-12-01T12:00:00+11:00 --host homelab --field max_disk_percent
  [ "$output" = 85 ]
}

@test "directives_effective: a file without max_disk_percent prints it as empty (#390)" {
  directives "$BASE"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --file "$FIX/directives.json" --host homelab --field max_disk_percent
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "directives_effective: --status prints loop-state's status_read result and nothing else (example_conf#1817)" {
  echo '{"role":"afk","pressure":{"budget_rung":"normal","budget_rung_released":true}}' > "$FIX/directives.json"
  loop_state
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --status
  [ "$status" -eq 0 ]
  [ "$(jq -r '.pressure.budget_rung, .pressure.budget_rung_released' <<<"$output" | paste -sd, -)" = "normal,true" ]
  grep -q '"name": "status_read"' "$FIX/curl.args"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --status --field max_slots
  [ "$status" -eq 64 ]
  touch "$FIX/curl_fails"
  run python3 "$REPO_ROOT/hooks/directives_effective.py" --status
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the status"* ]]
}
