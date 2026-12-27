load test_helper.bash

# hooks/owner-status-line.py (config#2486): a UserPromptSubmit hook that builds the owner-chat
# status line from loop-state's status_read, so the model echoes it instead of making the reads.
# It runs only in the owner's pathway (~/aquila), never in the tick's workspace (~/aquila/opsmgr).

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HOOK="$REPO_ROOT/hooks/owner-status-line.py"
  STATUS_FILE="$HOME/status.json"
  PROMOS_FILE="$HOME/promos.json"
  echo '{"flags":[]}' > "$PROMOS_FILE"
  mkdir -p "$HOME/aquila/opsmgr"
  cat > "$STATUS_FILE" <<'JSON'
{
  "slots": {"cap": 3, "used": 1, "free": 2},
  "pressure": {"window_used_percent": 23, "budget_rung": "no_opus", "level": "normal", "weekly_used_percent": 43, "weekly_pace": 1.094, "weekly_headroom_points": 7.6},
  "needs_owner": ["acme-org/config#2366"],
  "errors": []
}
JSON
}

teardown() {
  teardown_fake_home
}

hook_input() {
  printf '{"hook_event_name":"UserPromptSubmit","cwd":"%s","prompt":"status"}' "$1"
}

@test "renders the status line from status_read and injects it as additionalContext" {
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' OWNER_PROMOS_FILE='$PROMOS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -c '
import json, sys
context = json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]
expected = "Slots 1/3 · window 23% normal · week 43% 1.09× headroom +7.6pt no_opus · 1 needs you · errors none"
assert expected in context, context
assert context.startswith("Owner status line"), context
'
}

@test "counts loop-state errors and names them as a count" {
  python3 - "$STATUS_FILE" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["errors"] = ["a", "b"]
json.dump(data, open(path, "w"))
PY
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"errors 2"* ]]
}

# Hold and wait reasons go in status_tick's `notes`, not `errors` (issue config#2545). A tick
# holding only those must show `errors none`; `notes` is never counted.
@test "hold reasons in notes do not count as errors" {
  python3 - "$STATUS_FILE" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["errors"] = []
data["notes"] = ["gate: load5 7.4 >= max_load 6", "slots full: 3/3"]
json.dump(data, open(path, "w"))
PY
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"errors none"* ]]
  [[ "$output" != *"errors 2"* ]]
}

@test "a missing field renders as ? and does not fail the hook" {
  printf '{"slots": {}}' > "$STATUS_FILE"
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Slots ?/?"* ]]
  [[ "$output" == *"window ?%"* ]]
}

@test "the tick workspace gets no status line" {
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila/opsmgr")'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "an unrelated workspace gets no status line" {
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/repos/agent-loop")'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "an unreadable status says so, with the reason, and exits 0" {
  run bash -c "OWNER_STATUS_FILE='$HOME/missing.json' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"status line unavailable"* ]]
}

# config#2494: the same hook gives the owner chat the Sydney time, so it makes no `date` call.
# OWNER_NOW_EPOCH is the test seam for the clock.

@test "injects the current Sydney time in AEDT during daylight saving" {
  # 2026-12-17 03:05:00 UTC is 14:05 AEDT
  run bash -c "OWNER_NOW_EPOCH=1797476700 OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -c '
import json, sys
context = json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]
assert "Thu 17 Dec 2026 14:05 AEDT (UTC+11)" in context, context
'
}

@test "labels the time AEST outside daylight saving" {
  # 2026-07-01 02:00:00 UTC is 12:00 AEST
  run bash -c "OWNER_NOW_EPOCH=1782871200 OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Wed 01 Jul 2026 12:00 AEST (UTC+10)"* ]]
}

@test "the time is still given when the status is unavailable" {
  run bash -c "OWNER_NOW_EPOCH=1797476700 OWNER_STATUS_FILE='$HOME/missing.json' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"status line unavailable"* ]]
  [[ "$output" == *"14:05 AEDT"* ]]
}

@test "the tick workspace gets no time either" {
  run bash -c "OWNER_NOW_EPOCH=1797476700 OWNER_STATUS_FILE='$STATUS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila/opsmgr")'"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# config#1518: the promos: segment is built from the hub's /promotion-flags `queue` field.

run_with_promos() {
  run bash -c "OWNER_STATUS_FILE='$STATUS_FILE' OWNER_PROMOS_FILE='$PROMOS_FILE' python3 '$HOOK' <<< '$(hook_input "$HOME/aquila")'"
  [ "$status" -eq 0 ]
}

@test "promos: a queued flag shows its item count and queued state" {
  cat > "$PROMOS_FILE" <<'JSON'
{"flags": [
  {"repo": "acme-org/argus", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "items": [], "queue": {"state": "released", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "shortSha": "aaaaaaa", "tag": null}},
  {"repo": "acme-org/ex_mem_svc", "sha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "items": [{"issue": "a#1"}, {"issue": "a#2"}], "queue": {"state": "queued", "targetSha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "shortSha": "bbbbbbb", "approvedAt": "2026-12-21T01:00:00Z", "behind": null}},
  {"repo": "acme-org/example_app_8", "sha": "cccccccccccccccccccccccccccccccccccccccc", "items": [{"issue": "a#3"}], "queue": {"state": "queued", "targetSha": "cccccccccccccccccccccccccccccccccccccccc", "shortSha": "ccccccc", "approvedAt": "2026-12-21T01:05:00Z", "behind": {"repo": "acme-org/ex_mem_svc", "shortSha": "bbbbbbb", "reason": "queued"}}}
]}
JSON
  run_with_promos
  [[ "$output" == *"promos: argus 0 released, ex_mem_svc 2 queued, example_app_8 1 queued"* ]]
}

@test "promos: every queue state renders its own state" {
  python3 - "$PROMOS_FILE" <<'PY'
import json, sys
flags = []
for n, state in enumerate(["promoting", "failed", "stalled", "dropped"]):
    sha = "%040x" % (n + 1)
    flags.append({"repo": "acme-org/r%d" % n, "sha": sha, "items": [{"issue": "a#%d" % n}], "queue": {"state": state, "sha": sha, "shortSha": sha[:7], "targetSha": sha, "approvedAt": "2026-12-21T01:00:00Z", "reason": "gone", "run": {"name": "Deploy", "url": "u", "conclusion": "failure", "since": "t"}}})
flags.append({"repo": "acme-org/unapproved", "sha": "d" * 40, "items": [], "queue": None})
json.dump({"flags": flags}, open(sys.argv[1], "w"))
PY
  run_with_promos
  [[ "$output" == *"r0 1 promoting, r1 1 failed, r2 1 stalled, r3 1 dropped, unapproved 0 open"* ]]
}

@test "promos: no open flags renders none, never an empty segment" {
  run_with_promos
  [[ "$output" == *"promos: none"* ]]
}

@test "promos: an unreadable hub answer renders unreadable, never an empty segment" {
  rm -f "$PROMOS_FILE"
  run_with_promos
  [[ "$output" == *"promos: unreadable"* ]]
  printf 'not json' > "$PROMOS_FILE"
  run_with_promos
  [[ "$output" == *"promos: unreadable"* ]]
  printf '{"flags": "nope"}' > "$PROMOS_FILE"
  run_with_promos
  [[ "$output" == *"promos: unreadable"* ]]
}
