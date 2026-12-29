#!/usr/bin/env bats
#
# hooks/ci-watch.py (example_conf#1588): a light poll, every 2 minutes, that starts
# loop-wake@<role>.service as soon as an awaiting_ci slot's CI has newly finished, instead of
# waiting for the 30-minute poll. Every external is a stub: loop-state's slot list, gh and
# systemctl. Nothing here reaches GitHub, loop-state or systemd.

load test_helper.bash

PR="https://github.com/deanjstone/argus/pull/77"

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/ci-watch.py"
  setup_fake_home
  STUB="$(mktemp -d)"
  STATE="$STUB/state"
  mkdir -p "$STATE"
  export STUB
  cat > "$STUB/slots" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/slots.log"
case "$1 $2" in
  "--slots awaiting_ci") cat "$STUB/slots.json" ;;
  "--slots running") if [ -f "$STUB/slots-running.json" ]; then cat "$STUB/slots-running.json"; else echo '{"slots":[]}'; fi ;;
  *) echo "unexpected: $*" >&2; exit 2 ;;
esac
EOF
  cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2" = "api rate_limit" ]; then   # free: costs no core quota, so it stays out of gh.log
  echo "${GH_TOKEN-unset}" >> "$STUB/token.log"
  echo '{"resources":{"core":{"limit":5000,"remaining":4321,"used":679,"reset":1762663020}}}'
  exit 0
fi
echo "$*" >> "$STUB/gh.log"
echo "${GH_TOKEN-unset}" >> "$STUB/token.log"
if [ "$1 $2" = "pr view" ]; then
  case "$*" in
    *"--json statusCheckRollup"*) cat "$STUB/checks.json"; exit 0 ;;
    *"--json body,author"*) cat "$STUB/prbody.json"; exit 0 ;;
    *) echo "$*" >> "$STUB/prview.log"; echo "{\"state\":\"$(cat "$STUB/prstate")\"}"; exit 0 ;;
  esac
fi
echo "unexpected: $*" >&2; exit 2
EOF
  cat > "$STUB/merge" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/merge.log"
echo "${ARGUS_MERGE_CALLER:-unset}" >> "$STUB/merge.caller"
echo "gh refused the merge" >&2
exit "$(cat "$STUB/merge.exit" 2>/dev/null || echo 0)"
EOF
  cat > "$STUB/lease" <<'EOF'
#!/usr/bin/env bash
echo '{"holder_host":"'"${LEASE_HOST:-wsl2}"'"}'
EOF
  echo OPEN > "$STUB/prstate"
  pr_body "Refs #10" deanjstone
  chmod +x "$STUB/merge" "$STUB/lease"
  export CI_WATCH_MERGE_COMMAND="$STUB/merge" CI_WATCH_LEASE_COMMAND="$STUB/lease"
  cat > "$STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/systemctl.log"
case "$*" in
  "--user is-enabled --quiet loop-wake@direction.timer") [ ! -f "$STUB/timer_disabled" ] ;;
  "--user start --no-block loop-wake@direction.service") exit 0 ;;
  *) echo "unexpected: $*" >&2; exit 2 ;;
esac
EOF
  chmod +x "$STUB/slots" "$STUB/gh" "$STUB/systemctl"
  export TICK_PREP_SLOTS="$STUB/slots" TICK_PREP_GH="$STUB/gh" CI_WATCH_SYSTEMCTL="$STUB/systemctl"
  export LOOP_WAKE_STATE_DIR="$STATE" LOOP_WAKE_HOST=wsl2
  echo '{"slots":[]}' > "$STUB/slots.json"
}

teardown() { rm -rf "$STUB"; teardown_fake_home; }

pr_body() {
  jq -nc --arg body "$1" --arg login "$2" '{body: $body, author: {login: $login}}' > "$STUB/prbody.json"
}
slot() {
  printf '{"slots":[{"issue":"deanjstone/argus#10","thread_id":"thr-10","state":"awaiting_ci","host":"%s","ci_ref":"%s"}]}' "$1" "$PR" > "$STUB/slots.json"
}
started() { grep -c "start --no-block loop-wake@direction.service" "$STUB/systemctl.log" 2>/dev/null || true; }

@test "no slot awaiting CI: no gh call and no wake" {
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ ! -f "$STUB/gh.log" ]
  [ "$(started)" = 0 ]
}

@test "a slot whose checks finished starts loop-wake once" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"deanjstone/argus#10"* ]]
}

@test "a pass that read checks uses the loop token and leaves a ledger line (example_conf#1698)" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":"","detailsUrl":"u"}]}' > "$STUB/checks.json"
  EXAMPLE_REPO_GH_LOOP_TOKEN=loop-token-fixture run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(sort -u "$STUB/token.log")" = loop-token-fixture ]
  [ "$(wc -l < "$STATE/gh-quota.log")" -eq 1 ]
  python3 - "$STATE/gh-quota.log" <<'PY2'
import json, sys
d = json.loads(open(sys.argv[1]).read())
assert d["caller"] == "ci-watch", d
assert d["remaining"] == 4321 and d["used"] == 679, d
assert d["gh_calls"] == 1 and d["calls"] == {"gh pr view": 1}, d
PY2
  ! grep -q loop-token-fixture "$STATE/gh-quota.log"
}

@test "a pass with no gh call leaves no ledger line" {
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ ! -e "$STATE/gh-quota.log" ]
}

@test "a red finish wakes too" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "a pending check starts nothing" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":"","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 0 ]
}

@test "a slot already handed to a tick (wake.seen) starts nothing" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  printf '{"awaiting_ci_done":["deanjstone/argus#10 %s"]}' "$PR" > "$STATE/wake.seen"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 0 ]
}

@test "the same finished slot is not re-triggered within 10 minutes" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "a homelab slot counts when TICK_PREP_SLOT_HOSTS lists homelab" {
  slot homelab
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 0 ]
  TICK_PREP_SLOT_HOSTS=wsl2,homelab run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "the loop-wake timer disabled on this host: nothing is read or started" {
  touch "$STUB/timer_disabled"
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ ! -f "$STUB/slots.log" ]
  [ "$(started)" = 0 ]
}

@test "an unreadable slot list is reported and wakes nothing" {
  echo 'not json' > "$STUB/slots.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [[ "$output" == *"awaiting_ci"* ]]
  [ "$(started)" = 0 ]
}

@test "any role but direction is a usage error" {
  run python3 "$SCRIPT" afk
  [ "$status" -eq 64 ]
}

@test "the WSL2 tree ships tick-ci-watch units the installer enables (it no-ops without loop-wake@direction.timer)" {
  local dir="$REPO_ROOT/envs/wsl2/systemd/user"
  grep -qx 'OnCalendar=\*:0/2' "$dir/tick-ci-watch.timer"
  grep -qx '\[Install\]' "$dir/tick-ci-watch.timer"
  ! grep -q '^# argus-install: owner-enables' "$dir/tick-ci-watch.timer"
  grep -qx 'ExecStart=/usr/bin/python3 %h/repos/agent-loop/hooks/ci-watch.py direction' "$dir/tick-ci-watch.service"
  grep -qx 'Environment=TICK_PREP_SLOT_HOSTS=wsl2,homelab' "$dir/tick-ci-watch.service"
  grep -qx 'Environment=TICK_PREP_SLOT_HOSTS=wsl2,homelab' "$dir/loop-wake@.service"
}

# example_conf#1613: the 22 Nov 2026 gap was read as "ci-watch counts 0 while slot_list holds three".
# The journal shows ci-watch started loop-wake 1 to 2.5 minutes after each CI finished; the
# wake then logged `tick skipped: one queued` while a long tick ran. These tests pin the read: every
# awaiting_ci slot of a watched host is counted, whatever its ci_ref form or repo owner.
SHA_A="0d4f920b509689f200ba6d9ae9c4b82bb59fb312"
SHA_B="e81ee4e6f8ea1aa3833a5061262d9d5c814514bd"
SHA_C="7b7707254dcddeacee652951ccf28c792f13d005"

trunk_gh() {
  cat > "$STUB/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/gh.log"
case "$*" in
  "run list --repo acme-org/example_conf --commit 0d4f920b509689f200ba6d9ae9c4b82bb59fb312 "*) cat "$STUB/run_a.json" ;;
  "run list --repo acme-org/example_conf --commit e81ee4e6f8ea1aa3833a5061262d9d5c814514bd "*) cat "$STUB/run_b.json" ;;
  "run list --repo acme-org/example_conf --commit 7b7707254dcddeacee652951ccf28c792f13d005 "*) cat "$STUB/run_c.json" ;;
  *) echo "unexpected: $*" >&2; exit 2 ;;
esac
EOF
  chmod +x "$STUB/gh"
}

three_trunk_slots() {
  printf '{"slots":[
{"issue":"acme-org/example_conf#1583","thread_id":"t1","state":"awaiting_ci","host":"wsl2","ci_ref":"%s"},
{"issue":"acme-org/example_conf#1585","thread_id":"t2","state":"awaiting_ci","host":"wsl2","ci_ref":"%s"},
{"issue":"acme-org/example_conf#1578","thread_id":"t3","state":"awaiting_ci","host":"wsl2","ci_ref":"%s"}]}' \
    "$SHA_A" "$SHA_B" "$SHA_C" > "$STUB/slots.json"
}

@test "three trunk slots (bare SHAs, moved owner) are all counted, as slot_list holds them" {
  trunk_gh
  three_trunk_slots
  for f in a b c; do echo '[{"databaseId":1,"name":"Lint","status":"in_progress","conclusion":"","url":"u"}]' > "$STUB/run_$f.json"; done
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 slot(s) still waiting on CI, none newly finished"* ]]
  [ "$(started)" = 0 ]
}

@test "three trunk slots finished: one wake names all three" {
  trunk_gh
  three_trunk_slots
  for f in a b c; do echo '[{"databaseId":1,"name":"Lint","status":"completed","conclusion":"success","url":"u"}]' > "$STUB/run_$f.json"; done
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"example_conf#1583 green"* && "$output" == *"example_conf#1585 green"* && "$output" == *"example_conf#1578 green"* ]]
}

@test "the slot keys it sees are logged at debug level, and only then" {
  trunk_gh
  three_trunk_slots
  for f in a b c; do echo '[{"databaseId":1,"name":"Lint","status":"in_progress","conclusion":"","url":"u"}]' > "$STUB/run_$f.json"; done
  run python3 "$SCRIPT" direction
  [[ "$output" != *"debug"* ]]
  CI_WATCH_DEBUG=1 run python3 "$SCRIPT" direction
  [[ "$output" == *"debug: slot_list returned 3 awaiting_ci slot(s)"* ]]
  [[ "$output" == *"debug: acme-org/example_conf#1583 $SHA_A host=wsl2: pending"* ]]
  [[ "$output" == *"debug: acme-org/example_conf#1578 $SHA_C host=wsl2: pending"* ]]
}

@test "debug names a slot skipped for its host" {
  slot homelab
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":"","detailsUrl":"u"}]}' > "$STUB/checks.json"
  CI_WATCH_DEBUG=1 run python3 "$SCRIPT" direction
  [[ "$output" == *"debug: slot_list returned 1 awaiting_ci slot(s)"* ]]
  [[ "$output" == *"debug: deanjstone/argus#10 $PR host=homelab: skipped, host not watched (wsl2)"* ]]
}

@test "a finished slot already handed to a tick is named, not reported as nothing waiting" {
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  printf '{"awaiting_ci_done":["deanjstone/argus#10 %s"]}' "$PR" > "$STATE/wake.seen"
  run python3 "$SCRIPT" direction
  [[ "$output" == *"0 slot(s) still waiting on CI, none newly finished (1 finished, already handed to a tick)"* ]]
}

@test "an unreadable slot list is not logged as zero slots waiting" {
  echo 'not json' > "$STUB/slots.json"
  run python3 "$SCRIPT" direction
  [[ "$output" == *"could not read the awaiting_ci slots"* ]]
  [[ "$output" != *"0 slot(s) still waiting"* ]]
}

# example_conf#1655: a worker killed by an OOM kill sends no wake, so a slot sat `running` until the next
# full poll. The same 2-minute watch also looks for a running slot whose worker thread has failed.
setup_failed_worker() {
  python3 - "$STUB/state.sqlite" "$1" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
status, t = sys.argv[2], "thr-1633"
db.execute("CREATE TABLE orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
           (t + "-1", t, "p", "n", None, 1, status, "2026-11-23T10:00:00.000Z", "2026-11-23T10:01:00.000Z", "{}"))
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
           ("i-" + t, t, "r", "n", "p", t + "-1", None, 1000, "error", "failed", "2026-11-23T10:01:00.000Z",
            json.dumps({"failure": {"message": "Killed: out of memory."}})))
db.commit()
PY
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
}
running_slot_on() {
  printf '{"slots":[{"issue":"acme-org/example_conf#1633","thread_id":"thr-1633","state":"running","host":"wsl2","ci_ref":null}]}' > "$STUB/slots-running.json"
}

@test "a running slot whose worker thread failed starts loop-wake once" {
  running_slot_on
  setup_failed_worker failed
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"worker thr-1633 failed: Killed: out of memory."* ]]
  [[ "$output" == *"starting loop-wake@direction.service"* ]]
}

@test "the same failed worker is not re-triggered within 10 minutes" {
  running_slot_on
  setup_failed_worker failed
  run python3 "$SCRIPT" direction
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "a failed worker already handed to a tick starts nothing" {
  running_slot_on
  setup_failed_worker failed
  printf '{"worker_failed":["acme-org/example_conf#1633 thr-1633 2026-11-23T10:01:00.000Z"]}' > "$STATE/wake.seen"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 0 ]
}

@test "a running slot whose worker is mid-turn starts nothing" {
  running_slot_on
  setup_failed_worker running
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 0 ]
}

@test "a running OpenCode worker refused in opencode.log starts loop-wake once (config#2163)" {
  running_slot_on
  python3 - "$STUB/state.sqlite" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, interaction_mode TEXT, active_provider_thread_id TEXT, created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT, provider_instance_id TEXT, fork_run_ids_json TEXT)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES ('thr-1633','p','t','opencode','full-access','default','pt','2026-11-23T10:00:00.000Z','2026-11-23T10:00:00.000Z',NULL,NULL,'{}','opencode',NULL)")
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES ('provider-turn:provider:opencode:native-turn:ses_cw2163%3Aattempt%3A1','thr-1633','pt','n',NULL,1,'running','2026-11-23T10:00:00.000Z',NULL,'{}')")
db.commit()
PY
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-11-23T10:00:03.000Z level=ERROR run=aa22bb33 message="Failed to drain Session" cause="AI_APICallError: Free usage limit reached" role=server sessionID=ses_cw2163
EOF
  export TICK_PREP_T3_DB="$STUB/state.sqlite"
  export TICK_PREP_OPENCODE_LOG="$STUB/opencode.log"
  export TICK_PREP_OPENCODE_DB="$STUB/missing-opencode.db"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"worker thr-1633 failed: AI_APICallError: Free usage limit reached"* ]]
  [[ "$output" == *"starting loop-wake@direction.service"* ]]
}

@test "a failed worker and a finished slot are one wake naming both" {
  running_slot_on
  setup_failed_worker failed
  slot wsl2
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
  [[ "$output" == *"deanjstone/argus#10 green"* && "$output" == *"acme-org/example_conf#1633 worker failed"* ]]
}

@test "a running slot whose worker ended its turn long ago starts loop-wake once (example_conf#1910)" {
  running_slot_on
  setup_failed_worker completed
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"acme-org/example_conf#1633 worker idle"* ]]
  [[ "$output" == *"starting loop-wake@direction.service"* ]]
}

@test "the same idle worker is not re-triggered within 10 minutes" {
  running_slot_on
  setup_failed_worker completed
  run python3 "$SCRIPT" direction
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "an idle worker already handed to a tick starts nothing" {
  running_slot_on
  setup_failed_worker completed
  printf '{"worker_idle":["acme-org/example_conf#1633 thr-1633 2026-11-23T10:01:00.000Z"]}' > "$STATE/wake.seen"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 0 ]
}

@test "an unreadable awaiting_ci list does not hide a failed worker" {
  running_slot_on
  setup_failed_worker failed
  echo 'not json' > "$STUB/slots.json"
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "the loop-wake timer disabled on this host: running slots are not read either" {
  touch "$STUB/timer_disabled"
  running_slot_on
  setup_failed_worker failed
  run python3 "$SCRIPT" direction
  [ "$(started)" = 0 ]
  [ ! -f "$STUB/slots.log" ]
}

# Merge-on-green (config#2237): a green handed-over slot's PR is merged by merge.sh, then loop-wake starts once.
handover_slot() {
  printf '{"slots":[{"issue":"deanjstone/argus#10","thread_id":"thr-10","state":"awaiting_ci","host":"wsl2","ci_ref":"%s","merge_on_green":true}]}' "$PR" > "$STUB/slots.json"
}
merges() { [ -f "$STUB/merge.log" ] && wc -l < "$STUB/merge.log" || echo 0; }

@test "a green handed-over slot: one merge.sh call, one loop-wake start" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(merges)" = 1 ]
  grep -q -- "-R deanjstone/argus $PR" "$STUB/merge.log"
  [ "$(cat "$STUB/merge.caller")" = "ci-watch" ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"merged by script"* ]]
}

@test "a green handed-over slot is not in the tick's done list" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 -c "
import importlib.util, sys
spec = importlib.util.spec_from_file_location('tp', '$REPO_ROOT/hooks/tick-prep.py')
tp = importlib.util.module_from_spec(spec); spec.loader.exec_module(tp)
import json
result = tp.awaiting_ci('$STUB/slots', '$STUB/gh', 'wsl2', {}, [])
assert result['done'] == [], result
assert len(result['handover']) == 1, result
print('ok')
"
  [ "$status" -eq 0 ]
  [[ "$output" == *ok* ]]
}

green_checks() {
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
}

@test "a handed-over PR that does not ref the slot's issue is not merged and goes to the tick" {
  handover_slot; green_checks
  pr_body "Refs #11" deanjstone
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(merges)" = 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"not merged: the PR body has no Refs line for deanjstone/argus#10"* ]]
}

@test "a handed-over PR by an untrusted author is not merged" {
  handover_slot; green_checks
  pr_body "Refs #10" mallory
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"the PR author is not trusted"* ]]
}

@test "a handed-over PR with the qualified Refs line is merged" {
  handover_slot; green_checks
  pr_body "Refs deanjstone/argus#10" deanjstone
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 1 ]
}

@test "a pending handed-over slot: no merge, no wake" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":"","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [ "$(started)" = 0 ]
}

@test "a red handed-over slot: no merge, one wake, a second run does not start it twice" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [ "$(started)" = 1 ]
  run python3 "$SCRIPT" direction
  [ "$(started)" = 1 ]
}

@test "a merge refused three times is handed to the tick once, with the reason" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  echo 1 > "$STUB/merge.exit"
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 1 ]
  [ "$(started)" = 0 ]
  [[ "$output" == *"merge refused (exit 1): gh refused the merge"* ]]
  run python3 "$SCRIPT" direction
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 3 ]
  [ "$(started)" = 1 ]
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 3 ]
  [ "$(started)" = 1 ]
}

@test "a PR already merged moves on without calling merge.sh again" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  echo MERGED > "$STUB/prstate"
  run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"argus#10 merged"* ]]
}

@test "the lease unreadable: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"lease cannot be read"* ]]
}

@test "the lease held elsewhere: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  LEASE_HOST=homelab run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"lease is held on homelab"* ]]
}

@test "a host that is not wsl2 merges nothing" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  TICK_PREP_SLOT_HOSTS=wsl2 LOOP_WAKE_HOST=homelab run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"merges nothing"* ]]
}

@test "the off switch leaves today's behaviour: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  CI_WATCH_MERGE=off run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [ ! -f "$STATE/ci-watch.merge.json" ]
}

@test "--dry-run prints the merge it would make and writes nothing" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction --dry-run
  [ "$status" -eq 0 ]
  [ "$(merges)" = 0 ]
  [ "$(started)" = 0 ]
  [ ! -f "$STATE/ci-watch.merge.json" ]
  [ ! -f "$STATE/ci-watch.last" ]
  [[ "$output" == *"dry-run: would check and merge deanjstone/argus#10"* ]]
}

# The lease comes from loop-wake's last direction answer (<state>/direction.json), not a stub command.
direction_record() {
  printf '{"role":"direction","host":"%s","gathered_at":"%s","answer":{"wake":false,"reason":"%s","recorded":true}}' \
    "$1" "$2" "$3" > "$STATE/direction.json"
}
fresh() { date -u +%Y-%m-%dT%H:%M:%SZ; }

@test "a fresh holding answer on wsl2 reads the lease as held: merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  direction_record wsl2 "$(fresh)" quiet
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 1 ]
}

@test "a stale direction answer fails closed: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  direction_record wsl2 "2020-01-01T00:00:00Z" quiet
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"stale"* ]]
}

@test "a missing direction answer fails closed: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"lease cannot be read"* ]]
}

@test "a not_holder answer means no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  direction_record wsl2 "$(fresh)" not_holder
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"holds no lease"* ]]
}

@test "a fresh answer saved by homelab reads the lease as held elsewhere: no merge" {
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  direction_record homelab "$(fresh)" quiet
  CI_WATCH_LEASE_COMMAND= run python3 "$SCRIPT" direction
  [ "$(merges)" = 0 ]
  [[ "$output" == *"lease is held on homelab"* ]]
}

# opencode guard (config#2291 step 5): an opencode slot's PR is checked before merge.sh runs; a Claude slot is not.
opencode_handover_slot() {
  printf '{"slots":[{"issue":"deanjstone/argus#10","thread_id":"thr-10","state":"awaiting_ci","host":"wsl2","ci_ref":"%s","merge_on_green":true,"provider":"opencode","model":"opencode/big-pickle"}]}' "$PR" > "$STUB/slots.json"
}
guard_calls() { [ -f "$STUB/guard.log" ] && wc -l < "$STUB/guard.log" || echo 0; }
setup_guard_stub() {
  cat > "$STUB/guard" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$STUB/guard.log"
if [ -f "$STUB/guard.refuse" ]; then echo "opencode-pr-guard: refuse: empty diff" >&2; exit 1; fi
exit 0
SH
  chmod +x "$STUB/guard"
  export CI_WATCH_OPENCODE_GUARD="$STUB/guard"
}

@test "an opencode slot whose guard refuses is not merged and goes to the tick" {
  setup_guard_stub
  touch "$STUB/guard.refuse"
  opencode_handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(guard_calls)" = 1 ]
  [ "$(merges)" = 0 ]
  [ "$(started)" = 1 ]
  [[ "$output" == *"opencode guard refused"* ]]
}

@test "an opencode slot whose guard passes is merged" {
  setup_guard_stub
  opencode_handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(guard_calls)" = 1 ]
  [ "$(merges)" = 1 ]
}

@test "a Claude slot is merged without the opencode guard" {
  setup_guard_stub
  handover_slot
  echo '{"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"u"}]}' > "$STUB/checks.json"
  run python3 "$SCRIPT" direction
  [ "$status" -eq 0 ]
  [ "$(guard_calls)" = 0 ]
  [ "$(merges)" = 1 ]
}
