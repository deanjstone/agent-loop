#!/usr/bin/env bats
#
# scripts/slot-usage.py (example_conf#2099): reads this host's T3 state, read-only, for one slot's worker
# thread and prints the `Usage:` line its close comment carries: provider, model, tokens and elapsed time.
# Display only. The state is synthetic here: only the tables and columns the script reads are created.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/slot-usage.py"
  STUB="$(mktemp -d)"
  DB="$STUB/state.sqlite"
  python3 - "$DB" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL, requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL, provider_instance_id TEXT)")
db.execute("CREATE TABLE orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, provider_thread_id TEXT NOT NULL, node_id TEXT NOT NULL, run_attempt_id TEXT, ordinal INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT, completed_at TEXT, payload_json TEXT NOT NULL)")
db.execute("CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL, default_provider TEXT NOT NULL, runtime_mode TEXT NOT NULL, interaction_mode TEXT NOT NULL, active_provider_thread_id TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL, provider_instance_id TEXT, fork_run_ids_json TEXT)")
db.execute("CREATE TABLE orchestration_v2_projection_provider_sessions (provider_session_id TEXT PRIMARY KEY, thread_id TEXT, provider TEXT NOT NULL, status TEXT NOT NULL, model TEXT, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, driver TEXT, provider_instance_id TEXT)")
db.commit()
PY
}

teardown() { rm -rf "$STUB"; }

# run THREAD ORDINAL PROVIDER REQUESTED COMPLETED: one run of a thread.
run_row() {
  python3 - "$DB" "$@" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
thread, ordinal, provider, requested, completed = sys.argv[2:7]
db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?,?,?,?,?)",
           ("run-{}-{}".format(thread, ordinal), thread, int(ordinal), provider, "ptid-" + thread,
            "completed", requested, completed or None, "{}", None))
db.commit()
PY
}

# turn THREAD ORDINAL PROVIDER USAGE_JSON: one provider turn; USAGE_JSON is the turnTokenUsage object or `none`.
turn_row() {
  python3 - "$DB" "$@" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
thread, ordinal, usage = sys.argv[2], sys.argv[3], sys.argv[4]
payload = {} if usage == "none" else {"turnTokenUsage": json.loads(usage)}
db.execute("INSERT INTO orchestration_v2_projection_provider_turns VALUES (?,?,?,?,?,?,?,?,?,?)",
           ("turn-{}-{}".format(thread, ordinal), thread, "ptid-" + thread, "node", None, int(ordinal),
            "completed", None, "2026-12-08T01:0{}:00.000Z".format(ordinal), json.dumps(payload)))
db.commit()
PY
}

# session THREAD PROVIDER MODEL: the provider session of a thread, with its model.
session_row() {
  python3 - "$DB" "$@" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
thread, provider, model = sys.argv[2:5]
db.execute("INSERT INTO orchestration_v2_projection_provider_sessions VALUES (?,?,?,?,?,?,?,?,?)",
           ("sess-" + thread, thread, provider, "running", model, "2026-12-08T01:30:00.000Z", "{}", None, None))
db.commit()
PY
}

@test "a claude slot prints provider, model, summed tokens and elapsed time" {
  run_row thr-claude 1 claudeAgent 2026-12-08T01:00:00.000Z 2026-12-08T01:20:00.000Z
  run_row thr-claude 2 claudeAgent 2026-12-08T01:21:00.000Z 2026-12-08T01:42:30.000Z
  turn_row thr-claude 1 '{"inputTokens":1000,"outputTokens":200,"cachedInputTokens":50,"cacheCreationTokens":10,"usageStatus":"complete","usageScope":"main_agent","hasSubagents":false}'
  turn_row thr-claude 2 '{"inputTokens":300,"outputTokens":100,"cachedInputTokens":0,"cacheCreationTokens":0,"usageStatus":"complete","usageScope":"main_agent","hasSubagents":false}'
  session_row thr-claude claudeAgent claude-opus-fixture
  run python3 "$SCRIPT" --db "$DB" thr-claude
  [ "$status" -eq 0 ]
  [ "$output" = "Usage: provider claudeAgent, model claude-opus-fixture, tokens 1600, elapsed 42m30s" ]
}

@test "a codex slot with a partial turn marks its token total partial" {
  run_row thr-codex 1 codex 2026-12-08T02:00:00.000Z 2026-12-08T02:05:00.000Z
  turn_row thr-codex 1 '{"inputTokens":500,"outputTokens":50,"usageStatus":"partial","usageScope":"main_agent","hasSubagents":false}'
  session_row thr-codex codex gpt-fixture
  run python3 "$SCRIPT" --db "$DB" thr-codex
  [ "$status" -eq 0 ]
  [ "$output" = "Usage: provider codex, model gpt-fixture, tokens 550 (partial), elapsed 5m0s" ]
}

@test "an antigravity slot whose turns expose no count prints tokens n/a with its provider" {
  run_row thr-ag 1 antigravity 2026-12-08T03:00:00.000Z 2026-12-08T03:01:05.000Z
  turn_row thr-ag 1 '{"inputTokens":null,"outputTokens":null,"usageStatus":"unavailable","usageScope":"main_agent","hasSubagents":false}'
  session_row thr-ag antigravity gemini-fixture
  run python3 "$SCRIPT" --db "$DB" thr-ag
  [ "$status" -eq 0 ]
  [ "$output" = "Usage: provider antigravity, model gemini-fixture, tokens: n/a (antigravity), elapsed 1m5s" ]
}

@test "a slot with no provider turns at all is n/a, never an estimate" {
  run_row thr-empty 1 codex 2026-12-08T04:00:00.000Z 2026-12-08T04:00:30.000Z
  session_row thr-empty codex gpt-fixture
  run python3 "$SCRIPT" --db "$DB" thr-empty
  [ "$status" -eq 0 ]
  [ "$output" = "Usage: provider codex, model gpt-fixture, tokens: n/a (codex), elapsed 30s" ]
}

@test "a thread with no runs fails with the reason and prints no line" {
  run --separate-stderr python3 "$SCRIPT" --db "$DB" thr-missing
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"no runs"* ]]
}

@test "the database is opened read-only" {
  run_row thr-ro 1 codex 2026-12-08T05:00:00.000Z 2026-12-08T05:00:10.000Z
  before=$(sha256sum "$DB" | cut -d' ' -f1)
  run python3 "$SCRIPT" --db "$DB" thr-ro
  [ "$status" -eq 0 ]
  after=$(sha256sum "$DB" | cut -d' ' -f1)
  [ "$before" = "$after" ]
}

@test "a missing thread argument is a usage error" {
  run python3 "$SCRIPT" --db "$DB"
  [ "$status" -eq 2 ]
}

@test "the model comes from the thread's model selection when no provider session records one" {
  run_row thr-model 1 claudeAgent 2026-12-08T06:00:00.000Z 2026-12-08T06:00:20.000Z
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
payload = {"modelSelection": {"instanceId": "claudeAgent", "model": "claude-selected-fixture"}}
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("thr-model", "p", "t", "claudeAgent", "full-access", "default", None, "2026-12-08T06:00:00.000Z",
            "2026-12-08T06:00:00.000Z", None, None, json.dumps(payload), None, None))
db.commit()
PY
  run python3 "$SCRIPT" --db "$DB" thr-model
  [ "$status" -eq 0 ]
  [[ "$output" == *"model claude-selected-fixture,"* ]]
}
