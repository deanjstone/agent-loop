#!/usr/bin/env bats
# scripts/settle-finished-threads.sh (example_conf#2062): settles the closed-issue threads the
# sweep lists, checks each in the T3 state, and reports what it could not read. The sweep and
# the settle are stubs; the stub settle really rewrites the thread's payload in a state db.

bats_require_minimum_version 1.5.0

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/settle-finished-threads.sh"
  STUB="$(mktemp -d)"
  export T3CODE_HOME="$STUB/t3"
  mkdir -p "$T3CODE_HOME/userdata"
  DB="$T3CODE_HOME/userdata/statev2.sqlite"
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("""CREATE TABLE orchestration_v2_projection_threads (
  thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL, default_provider TEXT NOT NULL,
  runtime_mode TEXT NOT NULL, interaction_mode TEXT NOT NULL, active_provider_thread_id TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT,
  payload_json TEXT NOT NULL, provider_instance_id TEXT)""")
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("t-closed", "p", "example_conf/1635 fix: closed", "codex", "full-access", "default", None,
            "2026-11-24T00:00:00Z", "2026-11-25T01:00:00.000Z", None, None, json.dumps({}), None))
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("t-other", "p", "ex_mem_svc/21 fix: closed too", "codex", "full-access", "default", None,
            "2026-11-24T00:00:00Z", "2026-11-25T01:00:00.000Z", None, None, json.dumps({}), None))
db.commit()
PY
  # The sweep stub prints $STUB/sweep.json; the settle stub settles the thread in the state db
  # (or fails, per marker files), so the post-settle check reads what a real settle would leave.
  cat >"$STUB/sweep.sh" <<SH
#!/usr/bin/env bash
cat "$STUB/sweep.json"
SH
  cat >"$STUB/settle.sh" <<SH
#!/usr/bin/env bash
echo "\$1" >>"$STUB/settle.log"
if [ -f "$STUB/settle-refuse-\$1" ]; then echo "T3 rejected the settle (boom)" >&2; exit 2; fi
if [ -f "$STUB/settle-silent-\$1" ]; then printf 'settled\t%s\n' "\$1"; exit 0; fi
python3 - "$DB" "\$1" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
payload, = db.execute("SELECT payload_json FROM orchestration_v2_projection_threads WHERE thread_id = ?", (sys.argv[2],)).fetchone()
data = json.loads(payload)
data["settledOverride"] = "settled"
db.execute("UPDATE orchestration_v2_projection_threads SET payload_json = ? WHERE thread_id = ?", (json.dumps(data), sys.argv[2]))
db.commit()
PY
printf 'settled\t%s\n' "\$1"
SH
  chmod +x "$STUB/sweep.sh" "$STUB/settle.sh"
  export T3_UNSETTLED_BIN="$STUB/sweep.sh" T3_SETTLE_BIN="$STUB/settle.sh"
  sweep_with '{"read":true,"threads":[{"thread_id":"t-closed","title":"example_conf/1635 fix: closed","issue":"own-a/example_conf#1635","closed_at":"2026-11-25T01:58:00Z"},{"thread_id":"t-other","title":"ex_mem_svc/21 fix: closed too","issue":"own-b/ex_mem_svc#21","closed_at":"2026-11-25T03:01:00Z"}],"children":[],"held":[],"errors":[]}'
}

teardown() {
  rm -rf "$STUB"
}

sweep_with() {
  printf '%s' "$1" >"$STUB/sweep.json"
}

settled_in_state() {
  python3 - "$DB" "$1" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
payload, = db.execute("SELECT payload_json FROM orchestration_v2_projection_threads WHERE thread_id = ?", (sys.argv[2],)).fetchone()
print(json.loads(payload).get("settledOverride", ""))
PY
}

@test "--dry-run lists each closed-issue thread and settles none" {
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [ "$(grep -c '^would settle' <<<"$output")" -eq 2 ]
  grep -q '^would settle own-a/example_conf#1635 t-closed$' <<<"$output"
  [ ! -f "$STUB/settle.log" ]
  [ "$(settled_in_state t-closed)" = "" ]
}

@test "settles every listed thread and reports it settled only when T3 reads it settled" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q '^settled own-a/example_conf#1635 t-closed$' <<<"$output"
  grep -q '^settled own-b/ex_mem_svc#21 t-other$' <<<"$output"
  [ "$(settled_in_state t-closed)" = "settled" ]
  [ "$(settled_in_state t-other)" = "settled" ]
  tail -n 1 <<<"$output" | grep -q '2 listed, 2 settled, 0 failed, 0 unread'
}

@test "a refused settle is FAILED with its reason, the other thread still settles, and the exit is 1" {
  touch "$STUB/settle-refuse-t-closed"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  grep -q '^FAILED own-a/example_conf#1635 t-closed: settle exit 2: T3 rejected the settle (boom)$' <<<"$output"
  grep -q '^settled own-b/ex_mem_svc#21 t-other$' <<<"$output"
  [ "$(settled_in_state t-other)" = "settled" ]
}

@test "a settle that exits 0 but leaves the thread unsettled is FAILED, not settled" {
  touch "$STUB/settle-silent-t-closed"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  grep -q '^FAILED own-a/example_conf#1635 t-closed: the settle returned 0 but T3 still reads the thread unsettled$' <<<"$output"
}

@test "an issue the sweep could not read is printed as unread, never skipped silently" {
  sweep_with '{"read":true,"threads":[],"children":[],"held":[],"errors":["ex_mem_svc#21: unknown, not settled this sweep: no read of it answered under own-a, own-b (gh issue view and the REST read both failed)"]}'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q '^unread: ex_mem_svc#21: unknown' <<<"$output"
  tail -n 1 <<<"$output" | grep -q '0 listed, 0 settled, 0 failed, 1 unread'
}

@test "a sweep that cannot read T3 settles nothing and exits 1" {
  sweep_with '{"read":false,"threads":[],"children":[],"held":[],"errors":["the T3 state does not exist"]}'
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ ! -f "$STUB/settle.log" ]
}

@test "an unknown argument is a usage error" {
  run bash "$SCRIPT" --yes
  [ "$status" -eq 2 ]
}
