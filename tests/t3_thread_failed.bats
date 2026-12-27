#!/usr/bin/env bats
#
# hooks/t3-thread-failed.py (example_conf#1655): reads this host's T3 state, read-only, and says which
# worker threads ended on a failed turn, with the error text. tick-prep runs it locally, or over ssh for a
# exhosta slot, to find a worker that died (an OOM kill) and sent no wake.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/hooks/t3-thread-failed.py"
  STUB="$(mktemp -d)"
  DB="$STUB/state.sqlite"
}

teardown() { rm -rf "$STUB"; }

# turns THREAD ORDINAL:STATUS...: provider turns of a thread, as T3 projects them.
turns() {
  local thread="$1"; shift
  python3 - "$DB" "$thread" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
for spec in sys.argv[3:]:
    ordinal, status = spec.split(":")
    done = "2026-11-23T10:{:02d}:00.000Z".format(int(ordinal))
    db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
               ("{}-{}".format(sys.argv[2], ordinal), sys.argv[2], "p", "n", None, int(ordinal), status,
                done, None if status == "running" else done, "{}"))
db.commit()
PY
}
# error_item THREAD ORDINAL STATUS MESSAGE: an `error` turn item, as T3 writes a terminal failure.
error_item() {
  python3 - "$DB" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
thread, ordinal, status, message = sys.argv[2:6]
payload = {"type": "error", "status": status, "title": "Provider error", "failure": {"class": "provider_error", "message": message}}
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
           ("item-{}-{}-{}".format(thread, ordinal, status), thread, "r", "n", "p", "{}-{}".format(thread, ordinal), None,
            int(ordinal) * 1000, "error", status, "2026-11-23T10:{:02d}:30.000Z".format(int(ordinal)), json.dumps(payload)))
db.commit()
PY
}
field() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)" <<<"$output"; }

@test "a thread whose latest turn failed is reported with the error text and the failure time" {
  turns thr-1 1:completed 2:failed
  error_item thr-1 2 failed "Killed: out of memory."
  run python3 "$SCRIPT" --db "$DB" thr-1
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-1"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-1"]["error"]')" = "Killed: out of memory." ]
  [ "$(field 'd["threads"]["thr-1"]["failed_at"]')" = "2026-11-23T10:02:00.000Z" ]
}

@test "a thread whose latest turn completed, is running or was interrupted is not failed" {
  turns thr-ok 1:failed 2:completed
  turns thr-run 1:completed 2:running
  turns thr-int 1:completed 2:interrupted
  run python3 "$SCRIPT" --db "$DB" thr-ok thr-run thr-int
  [ "$status" -eq 0 ]
  [ "$(field '[d["threads"][t]["failed"] for t in ("thr-ok","thr-run","thr-int")]')" = "[False, False, False]" ]
}

@test "a failed turn with no error item still reports, with a stand-in error text" {
  turns thr-2 1:failed
  run python3 "$SCRIPT" --db "$DB" thr-2
  [ "$(field 'd["threads"]["thr-2"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-2"]["error"]')" = "no error text recorded" ]
}

@test "the error text is the failed turn's own, not an older failure's" {
  turns thr-3 1:failed 2:completed 3:failed
  error_item thr-3 1 failed "old error"
  error_item thr-3 3 failed "Killed: out of memory."
  run python3 "$SCRIPT" --db "$DB" thr-3
  [ "$(field 'd["threads"]["thr-3"]["error"]')" = "Killed: out of memory." ]
}

@test "a recovered provider error (completed item) is not taken as the failure text" {
  turns thr-4 1:failed
  error_item thr-4 1 completed "Claude API authentication failed."
  error_item thr-4 1 failed "Killed: out of memory."
  run python3 "$SCRIPT" --db "$DB" thr-4
  [ "$(field 'd["threads"]["thr-4"]["error"]')" = "Killed: out of memory." ]
}

@test "an unknown thread is not failed" {
  turns thr-5 1:completed
  run python3 "$SCRIPT" --db "$DB" thr-none
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-none"]["failed"]')" = False ]
}

@test "a long error text is cut and kept to one line" {
  turns thr-6 1:failed
  error_item thr-6 1 failed "$(printf 'x%.0s' $(seq 1 400))
second line"
  run python3 "$SCRIPT" --db "$DB" thr-6
  [ "$(field 'len(d["threads"]["thr-6"]["error"]) <= 200 and "\n" not in d["threads"]["thr-6"]["error"]')" = True ]
}

@test "a missing state file is an error and prints no verdict" {
  run python3 "$SCRIPT" --db "$STUB/missing.sqlite" thr-1
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing.sqlite"* ]]
}

@test "the default state file is under T3CODE_HOME, and the database is opened read-only" {
  mkdir -p "$STUB/home/userdata"
  DB="$STUB/home/userdata/statev2.sqlite"
  turns thr-7 1:failed
  chmod 444 "$DB"
  T3CODE_HOME="$STUB/home" run python3 "$SCRIPT" thr-7
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-7"]["failed"]')" = True ]
}

@test "no thread id is a usage error" {
  run python3 "$SCRIPT" --db "$DB"
  [ "$status" -eq 64 ]
}

@test "a thread reports its latest turn's status, its end time and pending requests (example_conf#1910)" {
  turns thr-1 1:completed 2:completed
  run python3 "$SCRIPT" --db "$DB" thr-1
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-1"]["status"]')" = completed ]
  [ "$(field 'd["threads"]["thr-1"]["last_turn_end"]')" = "2026-11-23T10:02:00.000Z" ]
  [ "$(field 'd["threads"]["thr-1"]["pending_requests"]')" = 0 ]
}

@test "a running latest turn has no end time, and an unknown thread has no status (example_conf#1910)" {
  turns thr-run 1:completed 2:running
  run python3 "$SCRIPT" --db "$DB" thr-run thr-none
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-run"]["last_turn_end"]')" = None ]
  [ "$(field 'd["threads"]["thr-none"]["status"]')" = None ]
}

# snooze THREAD UNTIL: the thread row T3 projects, carrying `snoozedUntil` (example_conf#1770).
snooze() {
  python3 - "$DB" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, interaction_mode TEXT, active_provider_thread_id TEXT, created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT, provider_instance_id TEXT, fork_run_ids_json TEXT)")
db.execute("INSERT OR REPLACE INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
           (sys.argv[2], "p", "o/r#1 t", None, None, None, None, "2026-11-23T09:00:00.000Z",
            "2026-11-23T10:00:00.000Z", None, None, json.dumps({"snoozedUntil": sys.argv[3]}), None, None))
db.commit()
PY
}

@test "a thread carries its T3 snooze, null when it has none (example_conf#1770)" {
  turns thr-s 1:completed
  snooze thr-s "2026-11-30T10:00:00.000Z"
  run python3 "$SCRIPT" --db "$DB" thr-s thr-plain
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-s"]["snoozed_until"]')" = "2026-11-30T10:00:00.000Z" ]
  [ "$(field 'd["threads"]["thr-plain"]["snoozed_until"]')" = None ]
}

@test "a state with no thread table reports no snooze rather than failing (example_conf#1770)" {
  turns thr-s 1:completed
  run python3 "$SCRIPT" --db "$DB" thr-s
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-s"]["snoozed_until"]')" = None ]
  [ "$(field 'd["threads"]["thr-s"]["status"]')" = completed ]
}

@test "a failed turn shorter than 60 s is reported as short_run launch failure (config#2596)" {
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
    ("thr-short-1","thr-short","p","n",None,1,"failed","2026-11-23T10:00:00.000Z","2026-11-23T10:00:01.000Z","{}"))
payload={"type":"error","status":"failed","title":"Provider error","failure":{"class":"provider_error","message":"Variant unavailable for opencode/flint-v1.1-free: low"}}
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
    ("item-short","thr-short","r","n","p","thr-short-1",None,1000,"error","failed","2026-11-23T10:00:01.000Z",json.dumps(payload)))
db.commit()
PY
  run python3 "$SCRIPT" --db "$DB" thr-short
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-short"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-short"]["short_run"]')" = True ]
  [ "$(field 'd["threads"]["thr-short"]["run_seconds"]')" = 1 ]
}

@test "a failed turn of 60 s or more is not marked short_run (config#2596)" {
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
    ("thr-long-1","thr-long","p","n",None,1,"failed","2026-11-23T10:00:00.000Z","2026-11-23T10:01:00.000Z","{}"))
payload={"type":"error","status":"failed","title":"Provider error","failure":{"class":"provider_error","message":"Killed: out of memory."}}
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
    ("item-long","thr-long","r","n","p","thr-long-1",None,1000,"error","failed","2026-11-23T10:01:00.000Z",json.dumps(payload)))
db.commit()
PY
  run python3 "$SCRIPT" --db "$DB" thr-long
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-long"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-long"]["short_run"]')" = False ]
  [ "$(field 'd["threads"]["thr-long"]["run_seconds"]')" = 60 ]
}

# opencode_turn THREAD TURN_ID STATUS STARTED [COMPLETED] [PROVIDER_INSTANCE] [WORKTREE]
opencode_turn() {
  python3 - "$DB" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, interaction_mode TEXT, active_provider_thread_id TEXT, created_at TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT, provider_instance_id TEXT, fork_run_ids_json TEXT)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, run_id TEXT, node_id TEXT, provider_thread_id TEXT, provider_turn_id TEXT, parent_item_id TEXT, ordinal INTEGER NOT NULL, type TEXT NOT NULL, status TEXT NOT NULL, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, inline_work_output INTEGER NOT NULL DEFAULT 0)")
thread, turn_id, status, started = sys.argv[2:6]
completed = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] != "-" else None
instance = sys.argv[7] if len(sys.argv) > 7 and sys.argv[7] != "-" else "opencode"
worktree = sys.argv[8] if len(sys.argv) > 8 and sys.argv[8] != "-" else None
payload = {"worktreePath": worktree} if worktree else {}
db.execute("INSERT OR REPLACE INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
           (thread, "p", "o/r#1 t", instance, "full-access", "default", "pt", started, started, None, None,
            json.dumps(payload), instance, None))
ordinal = db.execute("SELECT COALESCE(MAX(ordinal), 0) + 1 FROM orchestration_v2_projection_provider_turns WHERE thread_id = ?", (thread,)).fetchone()[0]
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
           (turn_id, thread, "pt", "n", None, ordinal, status, started, completed, "{}"))
db.commit()
PY
}

@test "a running OpenCode turn refused in opencode.log (AI.Error) is reported failed with provider_refusal (config#2163)" {
  opencode_turn thr-oc "provider-turn:provider:opencode:native-turn:ses_abc123%3Aattempt%3A1" running "2026-12-09T06:59:28.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-12-09T06:59:28.500Z level=INFO run=b9f72d06 message=event event.type=model.updated event.location.directory=/worktrees/example_hub/t3-107 role=server
timestamp=2026-12-09T06:59:31.120Z level=ERROR run=b9f72d06 message="Failed to drain Session" cause="AI.Error: Free usage limit reached. Free models work in OpenCode (https://opencode.ai); subscribe to OpenCode Go to keep going\n    at LPH (/$bunfs/root/chunk.js:6:7069)" role=server sessionID=ses_abc123
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-oc
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-oc"]["failed"]')" = True ]
  [ "$(field '"Free usage limit reached" in d["threads"]["thr-oc"]["error"]')" = True ]
  [ "$(field '"\n" not in d["threads"]["thr-oc"]["error"]')" = True ]
  [ "$(field 'd["threads"]["thr-oc"]["failed_at"]')" = "2026-12-09T06:59:31.120Z" ]
  [ "$(field 'd["threads"]["thr-oc"]["run_seconds"]')" = 3 ]
  [ "$(field 'd["threads"]["thr-oc"]["short_run"]')" = True ]
  [ "$(field 'd["threads"]["thr-oc"]["provider_refusal"]["provider"]')" = "opencode" ]
  [ "$(field 'd["threads"]["thr-oc"]["provider_refusal"]["reason"]')" = "free_usage_limit" ]
  [ "$(field 'd["threads"]["thr-oc"]["provider_refusal"]["refused_at"]')" = "2026-12-09T06:59:31.120Z" ]
  [ "$(field 'd["threads"]["thr-oc"]["provider_refusal"]["retry_after_ms"]')" = None ]
  [ "$(field 'd["threads"]["thr-oc"]["provider_refusal"]["source"]')" = "opencode.log" ]
}

@test "a running OpenCode turn refused with AI_APICallError and retryAfterMs is detected (config#2163)" {
  opencode_turn thr-oc2 "provider-turn:provider:opencode:native-turn:ses_oldfmt%3Aattempt%3A1" running "2026-12-09T06:56:38.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
ERROR 2026-12-09T06:56:40.000Z service=session sessionID=ses_oldfmt AI_APICallError: Free usage limit reached retryAfterMs=1800000
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-oc2
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-oc2"]["failed"]')" = True ]
  [ "$(field '"AI_APICallError: Free usage limit reached" in d["threads"]["thr-oc2"]["error"]')" = True ]
  [ "$(field 'd["threads"]["thr-oc2"]["provider_refusal"]["retry_after_ms"]')" = 1800000 ]
}

@test "a running OpenCode turn without a session id matches opencode.log via run directory (config#2163)" {
  opencode_turn thr-dir "provider-turn:provider:opencode:native-turn:pending" running "2026-12-09T06:59:28.000Z" - opencode "/worktrees/example_hub/t3-107"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-12-09T06:59:29.000Z level=INFO run=ab12cd34 message=event event.location.directory=/worktrees/example_hub/t3-107 role=server
timestamp=2026-12-09T06:59:31.000Z level=ERROR run=ab12cd34 message="Failed to drain Session" cause="AI_APICallError: Free usage limit reached" role=server
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-dir
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-dir"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-dir"]["provider_refusal"]["provider"]')" = "opencode" ]
}

@test "an older running OpenCode session without a refusal stays healthy when another session is refused (config#2163)" {
  opencode_turn thr-alive "provider-turn:provider:opencode:native-turn:ses_alive1%3Aattempt%3A1" running "2026-12-09T06:30:00.000Z" - opencode "/worktrees/repo/alive"
  opencode_turn thr-dead "provider-turn:provider:opencode:native-turn:ses_dead01%3Aattempt%3A1" running "2026-12-09T06:59:28.000Z" - opencode "/worktrees/repo/dead"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-12-09T06:59:31.000Z level=ERROR run=deadbeef message="Failed to drain Session" cause="AI.Error: Free usage limit reached" role=server sessionID=ses_dead01
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-alive thr-dead
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-alive"]["failed"]')" = False ]
  [ "$(field 'd["threads"]["thr-dead"]["failed"]')" = True ]
}

@test "a refusal from an earlier turn does not flag a newer running turn on the same session (config#2163)" {
  opencode_turn thr-reuse "provider-turn:provider:opencode:native-turn:ses_reuse1%3Aattempt%3A2" running "2026-12-09T07:10:00.000Z"
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-12-09T06:59:31.000Z level=ERROR run=oldrun message="Failed to drain Session" cause="AI.Error: Free usage limit reached" role=server sessionID=ses_reuse1
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-reuse
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-reuse"]["failed"]')" = False ]
}

@test "a running OpenCode turn that produced a newer item after a log refusal is not flagged (config#2163)" {
  opencode_turn thr-rec "provider-turn:provider:opencode:native-turn:ses_recov1%3Aattempt%3A1" running "2026-12-09T07:00:00.000Z"
  python3 - "$DB" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
           ("item-rec-1", "thr-rec", "r", "n", "pt", "provider-turn:provider:opencode:native-turn:ses_recov1%3Aattempt%3A1",
            None, 100, "assistant_message", "completed", "2026-12-09T07:00:30.000Z", "{}"))
db.commit()
PY
  cat > "$STUB/opencode.log" <<'EOF'
timestamp=2026-12-09T07:00:05.000Z level=ERROR run=recrun message="Failed to drain Session" cause="AI.Error: Free usage limit reached" role=server sessionID=ses_recov1
EOF
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/opencode.log" --opencode-db "$STUB/missing.db" thr-rec
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-rec"]["failed"]')" = False ]
}

@test "a running OpenCode turn refused in opencode.db is detected even when opencode.log is absent (config#2163)" {
  opencode_turn thr-db "provider-turn:provider:opencode:native-turn:ses_db0001%3Aattempt%3A1" running "2026-12-09T06:59:28.000Z"
  python3 - "$STUB/opencode.db" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL)")
# 2026-12-09T06:59:31.000Z in epoch ms
ts_ms = 1796800771000
data = {"outcome": "failed", "error": {"type": "provider.free-limit", "message": "Free usage limit reached. Connect a provider."}}
db.execute("INSERT INTO session_message VALUES ('m1', 'ses_db0001', 'assistant', 1, ?, ?, ?)", (ts_ms, ts_ms, json.dumps(data)))
db.commit()
PY
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/missing.log" --opencode-db "$STUB/opencode.db" thr-db
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-db"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-db"]["provider_refusal"]["provider"]')" = "opencode" ]
  [ "$(field 'd["threads"]["thr-db"]["provider_refusal"]["source"]')" = "opencode.db" ]
}

@test "a T3-failed OpenCode turn on free usage limit also carries provider_refusal, but claude-api does not (config#2163)" {
  opencode_turn thr-t3f "provider-turn:provider:opencode:native-turn:ses_t3f001%3Aattempt%3A1" failed "2026-12-09T06:59:28.000Z" "2026-12-09T06:59:31.000Z" opencode
  opencode_turn thr-api "provider-turn:provider:opencode:native-turn:ses_api001%3Aattempt%3A1" failed "2026-12-09T06:59:28.000Z" "2026-12-09T06:59:31.000Z" claude-api
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for thr, turn in (("thr-t3f", "provider-turn:provider:opencode:native-turn:ses_t3f001%3Aattempt%3A1"),
                  ("thr-api", "provider-turn:provider:opencode:native-turn:ses_api001%3Aattempt%3A1")):
    payload = {"type": "error", "status": "failed", "failure": {"message": "Free usage limit reached."}}
    db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)",
               ("item-" + thr, thr, "r", "n", "pt", turn, None, 100, "error", "failed", "2026-12-09T06:59:31.000Z", json.dumps(payload)))
db.commit()
PY
  run python3 "$SCRIPT" --db "$DB" --opencode-log "$STUB/missing.log" --opencode-db "$STUB/missing.db" thr-t3f thr-api
  [ "$status" -eq 0 ]
  [ "$(field 'd["threads"]["thr-t3f"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-t3f"]["provider_refusal"]["provider"]')" = "opencode" ]
  [ "$(field 'd["threads"]["thr-t3f"]["provider_refusal"]["source"]')" = "t3" ]
  [ "$(field 'd["threads"]["thr-api"]["failed"]')" = True ]
  [ "$(field 'd["threads"]["thr-api"].get("provider_refusal")')" = None ]
}
