#!/usr/bin/env bats
# hooks/t3-unsettled-workers.py (example_conf#1687): the worker threads whose issue is closed
# and that T3 still shows unsettled, read from this host's T3 state (read-only) and the issue's
# state on GitHub (a stub gh). tick-read.sh runs it for its `unsettled_workers` key.

bats_require_minimum_version 1.5.0

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  HELPER="$REPO_ROOT/hooks/t3-unsettled-workers.py"
  STUB="$(mktemp -d)"
  DB="$STUB/state.sqlite"
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("""CREATE TABLE orchestration_v2_projection_threads (
  thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL, default_provider TEXT NOT NULL,
  runtime_mode TEXT NOT NULL, interaction_mode TEXT NOT NULL, active_provider_thread_id TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, archived_at TEXT, deleted_at TEXT,
  payload_json TEXT NOT NULL, provider_instance_id TEXT)""")
def add(tid, title, updated="2026-11-25T01:00:00.000Z", archived=None, deleted=None, **payload):
    db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
               (tid, "p", title, "claudeAgent", "full-access", "default", None, "2026-11-24T00:00:00Z", updated,
                archived, deleted, json.dumps(payload), None))
add("t-closed", "example_conf/1635 fix: a closed one")
add("t-open", "example_conf/1700 feat: still open")
add("t-settled", "sparky/16 fix: settled by the owner", settledOverride="settled", settledAt="2026-11-25T02:00:00Z")
add("t-auto", "email/7 fix: auto-settled", settledAt="2026-11-25T02:00:00Z")
add("t-unsettled-again", "ex_mem_svc/21 fix: unsettled by the owner", settledOverride="active", settledAt="2026-11-25T02:00:00Z")
add("t-archived", "example_conf/1600 fix: archived", archived="2026-11-25T03:00:00Z")
add("t-deleted", "example_conf/1601 fix: deleted", deleted="2026-11-25T03:00:00Z")
add("t-aquila", "Aquila 25 Nov")
add("t-title-only", "Fix the thing 12 times")
add("t-fresh", "example_conf/1702 fix: closed a moment ago", updated="2026-11-25T05:59:30.000Z")
add("t-dup", "example_conf/1635 fix: the resumed worker of the same issue")
db.commit()
PY
  # gh issue view <N> -R <owner/repo> --json state,closedAt: state per "<owner/repo>#<N>" fixture file
  cat >"$STUB/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/gh.log"
if [ -f "$STUB/fail-next" ] && [[ "\$*" == *1635* ]]; then n=\$(cat "$STUB/fail-next"); if [ "\$n" -gt 0 ]; then echo \$((n - 1)) >"$STUB/fail-next"; echo "transient" >&2; exit 1; fi; fi
if [ "\$1" = api ]; then
  repo=\$(echo "\$2" | cut -d/ -f2-3); n=\$(echo "\$2" | awk -F/ '{print \$NF}')
  f="$STUB/issue-\${repo//\\//_}#\$n"
  [ -f "\$f" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
  jq -r '[(.state | ascii_downcase), (.closedAt // "")] | @tsv' "\$f"
  exit 0
fi
[ "\$1 \$2" = "issue view" ] || { echo "unexpected: \$*" >&2; exit 99; }
n="\$3"; repo=""
while [ \$# -gt 0 ]; do [ "\$1" = -R ] && repo="\$2"; shift; done
if [ -f "$STUB/graphql-down-\${repo//\\//_}#\$n" ]; then echo "GraphQL: API rate limit exceeded" >&2; exit 1; fi
f="$STUB/issue-\${repo//\\//_}#\$n"
[ -f "\$f" ] || { echo "GraphQL: Could not resolve to an issue (repository.issue)" >&2; exit 1; }
cat "\$f"
SH
  chmod +x "$STUB/gh"
  export GH_BIN="$STUB/gh" T3_UNSETTLED_OWNERS="own-a own-b" T3_UNSETTLED_NOW="2026-11-25T06:00:00Z"
  echo "[]" >"$STUB/live.json"
  export T3_UNSETTLED_LIVE="$STUB/live.json"  # the live thread list (t3 thread list --json); empty by default
  closed() { echo '{"state":"CLOSED","closedAt":"'"${2:-2026-11-25T01:58:00Z}"'"}' >"$STUB/issue-${1//\//_}"; }
  open_issue() { echo '{"state":"OPEN","closedAt":null}' >"$STUB/issue-${1//\//_}"; }
  graphql_down() { touch "$STUB/graphql-down-${1//\//_}"; }
}

add_children_fixtures() {  # the threads of the children and held-close tests (example_conf#1699)
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
def add(tid, title, updated="2026-11-25T01:00:00.000Z", archived=None, deleted=None, **payload):
    db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
               (tid, "p", title, "claudeAgent", "full-access", "default", None, "2026-11-24T00:00:00Z", updated,
                archived, deleted, json.dumps(payload), None))
db.execute("""CREATE TABLE orchestration_v2_projection_runs (
  run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, ordinal INTEGER NOT NULL, provider TEXT NOT NULL,
  provider_thread_id TEXT, status TEXT NOT NULL, requested_at TEXT NOT NULL, completed_at TEXT,
  payload_json TEXT NOT NULL, provider_instance_id TEXT)""")
def run(tid, status, ordinal=1):
    db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?,?,?,?,?)",
               ("r-%s-%d" % (tid, ordinal), tid, ordinal, "claudeAgent", None, status, "2026-11-25T00:00:00Z", None, "{}", None))
add("mcp:launch:done", "proj/437 research: a finished child")
run("mcp:launch:done", "completed")
add("mcp:launch:running", "proj/438 research: a running child")
run("mcp:launch:running", "completed", 1); run("mcp:launch:running", "running", 2)
add("mcp:launch:closed", "proj/439 research: a closed child, never settled")
run("mcp:launch:closed", "completed")
add("mcp:launch:old", "proj/300 research: closed long ago, never settled")
run("mcp:launch:old", "completed")
add("mcp:launch:settled", "proj/440 research: finished, settled, ledger still open", settledOverride="settled", settledAt="2026-11-25T02:00:00Z")
run("mcp:launch:settled", "completed")
add("t-held", "proj/13 fix: close held, slot gone")
run("t-held", "completed")
add("t-slotted", "proj/1800 fix: a parked worker")
run("t-slotted", "completed")
add("t-busy", "proj/1801 fix: a worker still running")
run("t-busy", "running")
db.commit()
PY
}

teardown() {
  rm -rf "$STUB"
}

@test "lists the unsettled worker threads whose issue is closed, with the issue and its close time" {
  closed own-a/example_conf#1635
  open_issue own-a/example_conf#1700
  closed own-b/ex_mem_svc#21 2026-11-25T03:01:00Z
  run --separate-stderr python3 "$HELPER" --db "$DB"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.read' <<<"$output")" = true ]
  [ "$(jq -c '[.threads[] | [.thread_id, .issue, .closed_at]] | sort' <<<"$output")" = '[["t-closed","own-a/example_conf#1635","2026-11-25T01:58:00Z"],["t-dup","own-a/example_conf#1635","2026-11-25T01:58:00Z"],["t-unsettled-again","own-b/ex_mem_svc#21","2026-11-25T03:01:00Z"]]' ]
  [ "$(jq -c '.errors' <<<"$output")" = '[]' ]
}

@test "leaves settled, auto-settled, archived, deleted, non-worker and just-updated threads alone, and asks gh about none of them" {
  closed own-a/example_conf#1635
  run python3 "$HELPER" --db "$DB"
  [ "$status" -eq 0 ]
  [ -z "$(jq -r '.threads[].thread_id' <<<"$output" | grep -E 't-(settled|auto|archived|deleted|aquila|title-only|fresh)')" ]
  ! grep -qE 'sparky|email|1600|1601|1702' "$STUB/gh.log"
}

@test "asks gh once per issue, not once per thread" {
  closed own-a/example_conf#1635
  run python3 "$HELPER" --db "$DB"
  [ "$(grep -c ' 1635 ' "$STUB/gh.log")" -eq 1 ]
}

@test "an open issue lists nothing" {
  open_issue own-a/example_conf#1635
  open_issue own-a/example_conf#1700
  open_issue own-b/ex_mem_svc#21
  run python3 "$HELPER" --db "$DB"
  [ "$(jq -c '.threads' <<<"$output")" = '[]' ]
  [ "$(jq -c '.errors' <<<"$output")" = '[]' ]
}

@test "an issue gh cannot find under any owner is an error line, and the rest are still read" {
  closed own-a/example_conf#1635
  run python3 "$HELPER" --db "$DB"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.read' <<<"$output")" = true ]
  jq -e '.errors | any(test("ex_mem_svc#21: unknown"))' <<<"$output"
  jq -e '.threads | any(.thread_id == "t-closed")' <<<"$output"
}

@test "a closed issue whose GraphQL read is rate-limited is still listed, read over REST (example_conf#2062)" {
  closed own-a/example_conf#1635
  graphql_down own-a/example_conf#1635
  run --separate-stderr python3 "$HELPER" --db "$DB"
  [ "$status" -eq 0 ]
  jq -e '.threads | any(.thread_id == "t-closed" and .closed_at == "2026-11-25T01:58:00Z")' <<<"$output"
  jq -e '.errors | any(test("1635")) | not' <<<"$output"
  grep -q 'api repos/own-a/example_conf/issues/1635' "$STUB/gh.log"
}

@test "a GitHub read that fails once is retried before the closed issue is called unknown (example_conf#2234)" {
  closed own-a/example_conf#1635
  echo 2 >"$STUB/fail-next"
  run --separate-stderr python3 "$HELPER" --db "$DB"
  [ "$status" -eq 0 ]
  jq -e '.threads | any(.thread_id == "t-closed")' <<<"$output"
  jq -e '.errors | any(test("1635")) | not' <<<"$output"
  [ "$(grep -c ' 1635\|issues/1635' "$STUB/gh.log")" -eq 3 ]
}

@test "an open issue whose GraphQL read is rate-limited is read over REST and kept out of the list" {
  open_issue own-a/example_conf#1700
  graphql_down own-a/example_conf#1700
  run --separate-stderr python3 "$HELPER" --db "$DB"
  [ "$(jq -c '[.threads[].thread_id]' <<<"$output")" = '[]' ]
  jq -e '.errors | any(test("1700")) | not' <<<"$output"
  grep -q 'api repos/own-a/example_conf/issues/1700' "$STUB/gh.log"
}

@test "a missing state database is read false with the reason, exit 0" {
  run --separate-stderr python3 "$HELPER" --db "$STUB/none.sqlite"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.read' <<<"$output")" = false ]
  jq -e '.errors | any(test("does not exist"))' <<<"$output"
}

@test "the database is opened read-only" {
  closed own-a/example_conf#1635
  before=$(sha256sum "$DB")
  run python3 "$HELPER" --db "$DB"
  [ "$(sha256sum "$DB")" = "$before" ]
}

# ---- children and held closes (example_conf#1699) ----

ledger() {  # the ledger_read result: open children, one closed recently, one closed long ago, one whose thread is settled
  cat >"$STUB/ledger.json" <<'JSON'
{"owner":{},"children":[
 {"thread_id":"mcp:launch:done","purpose":"research","issue":"own-a/proj#437","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:running","purpose":"research","issue":"own-a/proj#438","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:closed","purpose":"research","issue":"own-a/proj#439","started_at":"2026-11-24T00:00:00Z","closed_at":"2026-11-25T03:00:00Z","outcome":"done","note":"verified"},
 {"thread_id":"mcp:launch:old","purpose":"research","issue":"own-a/proj#300","started_at":"2026-11-01T00:00:00Z","closed_at":"2026-11-02T03:00:00Z","outcome":"done","note":"verified"},
 {"thread_id":"mcp:launch:settled","purpose":"research","issue":"own-a/proj#440","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null}
],"since_you_left":[],"outage":null}
JSON
}
slots() {
  echo '{"slots":[{"issue":"own-a/proj#1800","state":"parked"},{"issue":"own-b/ex_mem_svc#21","state":"awaiting_ci"}]}' >"$STUB/slots.json"
}

@test "children: an open ledger child whose run is finished is listed to close and settle; a running one and an old closed one are not" {
  add_children_fixtures; ledger; slots
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.children[] | [.thread_id, .state, .issue, .settled]] | sort' <<<"$output")" = '[["mcp:launch:closed","closed_unsettled","own-a/proj#439",false],["mcp:launch:done","finished","own-a/proj#437",false],["mcp:launch:settled","finished","own-a/proj#440",true]]' ]
}

@test "children: a child's thread is not also listed as a worker thread or a held close" {
  add_children_fixtures; ledger; slots
  closed own-a/proj#437
  open_issue own-a/proj#437
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  ! jq -e '(.threads + .held)[] | select(.thread_id | startswith("mcp:launch:"))' <<<"$output"
}

@test "held: an unsettled worker thread whose issue is open, whose run is finished and that holds no slot is listed; a slotted, a running and a closed-issue one are not" {
  add_children_fixtures; ledger; slots
  open_issue own-a/proj#13
  open_issue own-a/proj#1800
  open_issue own-a/proj#1801
  open_issue own-a/example_conf#1700
  closed own-a/example_conf#1635
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.held[] | [.thread_id, .issue]] | sort' <<<"$output")" = '[["t-held","own-a/proj#13"],["t-open","own-a/example_conf#1700"]]' ]
  [ "$(jq -c '[.threads[].thread_id] | sort' <<<"$output")" = '["t-closed","t-dup"]' ]
}

@test "held: a thread whose T3 snooze is still ahead is waiting on purpose, not a held close (example_conf#1770)" {
  add_children_fixtures; ledger; slots
  open_issue own-a/proj#13
  open_issue own-a/proj#1800
  open_issue own-a/proj#1801
  open_issue own-a/example_conf#1700
  open_issue own-a/proj#1313
  closed own-a/example_conf#1635
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("t-snoozed", "p", "own-a/proj#1313 snooze", "claudeAgent", "full-access", "default", None,
            "2026-11-24T00:00:00Z", "2026-11-25T01:00:00.000Z", None, None,
            json.dumps({"snoozedUntil": "2099-01-01T00:00:00.000Z"}), None))
db.commit()
PY
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.held[].thread_id] | sort' <<<"$output")" = '["t-held","t-open"]' ]
}

@test "held: nothing is listed when the slots cannot be read, and the error says why" {  add_children_fixtures; ledger
  echo 'not json' >"$STUB/slots.json"
  open_issue own-a/proj#13
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.held' <<<"$output")" = '[]' ]
  jq -e '.errors | any(test("slot_list"))' <<<"$output"
}

@test "children: a ledger that cannot be read lists no children, and the error says why; threads are still listed" {
  add_children_fixtures; slots
  echo 'not json' >"$STUB/ledger.json"
  closed own-a/example_conf#1635
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.children' <<<"$output")" = '[]' ]
  jq -e '.errors | any(test("ledger"))' <<<"$output"
  jq -e '.threads | any(.thread_id == "t-closed")' <<<"$output"
}

@test "without --ledger, --slots or --loop the output carries empty children and held, and reads nothing from loop-state" {
  run python3 "$HELPER" --db "$DB"
  [ "$(jq -c '[.children, .held]' <<<"$output")" = '[[],[]]' ]
}

@test "held: a parked slot's thread is not held after its repo was renamed; the thread id matches the slot (example_conf#2014)" {
  add_children_fixtures; ledger
  open_issue own-a/example_conf#1727
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("t-renamed", "p", "example_conf/1727 fix: parked before the rename", "claudeAgent", "full-access", "default", None,
            "2026-11-24T00:00:00Z", "2026-11-25T01:00:00.000Z", None, None, json.dumps({}), None))
db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?,?,?,?,?)",
           ("r-t-renamed-1", "t-renamed", 1, "claudeAgent", None, "completed", "2026-11-25T00:00:00Z", None, "{}", None))
db.commit()
PY
  echo '{"slots":[{"issue":"acme-org/config#1727","thread_id":"t-renamed","state":"parked"}]}' >"$STUB/slots-renamed.json"
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots-renamed.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.held[].thread_id] | index("t-renamed")' <<<"$output")" = 'null' ]
}

@test "children: a child whose run ended but whose thread waits on an awaited background task is not listed as finished (example_conf/2145)" {
  add_children_fixtures; ledger; slots
  echo '[{"threadId":"mcp:launch:done","pendingBackgroundTasks":[{"kind":"monitor","description":"main CI run","awaited":true}]}]' >"$STUB/live.json"
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.children[].thread_id] | sort' <<<"$output")" = '["mcp:launch:closed","mcp:launch:settled"]' ]
}

@test "children: a background task that is not awaited does not hold a finished child back" {
  add_children_fixtures; ledger; slots
  echo '[{"threadId":"mcp:launch:done","pendingBackgroundTasks":[{"kind":"monitor","description":"x","awaited":false}]}]' >"$STUB/live.json"
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  jq -e '.children | any(.thread_id == "mcp:launch:done" and .state == "finished")' <<<"$output"
}

@test "children: when the live thread list cannot be read, no child is listed and the error says why" {
  add_children_fixtures; ledger; slots
  echo 'not json' >"$STUB/live.json"
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.children' <<<"$output")" = '[]' ]
  jq -e '.errors | any(test("live thread state"))' <<<"$output"
}

@test "live list: a project id the threads table still holds but T3 no longer matches is skipped, not an error" {
  cat >"$STUB/t3" <<'SH'
#!/usr/bin/env bash
if [ "$4" = gone ]; then echo "No T3 Code project matches 'gone'. Pass a project id or a path inside a project." >&2; exit 1; fi
echo '[{"threadId":"t-live","pendingBackgroundTasks":[{"kind":"monitor","awaited":true}]}]'
SH
  chmod +x "$STUB/t3"
  python3 -c '
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("UPDATE orchestration_v2_projection_threads SET project_id = ? WHERE thread_id = ?", ("live", "t-closed"))
db.execute("UPDATE orchestration_v2_projection_threads SET project_id = ? WHERE thread_id = ?", ("gone", "t-open"))
db.commit()' "$DB"
  unset T3_UNSETTLED_LIVE
  T3_BIN="$STUB/t3" run python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("h", sys.argv[1]); h = importlib.util.module_from_spec(spec); spec.loader.exec_module(h)
print(sorted(h.read_live_threads(sys.argv[2])))' "$HELPER" "$DB"
  [ "$status" -eq 0 ]
  [ "$output" = "['t-live']" ]
}

@test "children: open children whose latest run is interrupted or failed, or whose thread is snoozed, are listed as paused, not finished (config#2167)" {
  add_children_fixtures; slots
  python3 - "$DB" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
def add(tid, title, **payload):
    db.execute("INSERT INTO orchestration_v2_projection_threads VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
               (tid, "p", title, "opencode", "full-access", "default", None, "2026-11-24T00:00:00Z",
                "2026-11-25T01:00:00.000Z", None, None, json.dumps(payload), None))
def run(tid, status, ordinal=1):
    db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?,?,?,?,?,?)",
               ("r-%s-%d" % (tid, ordinal), tid, ordinal, "opencode", None, status, "2026-11-25T00:00:00Z", None, "{}", None))
add("mcp:launch:interrupted", "research/68 interrupted")
run("mcp:launch:interrupted", "interrupted")
add("mcp:launch:failed", "research/69 failed")
run("mcp:launch:failed", "completed", 1); run("mcp:launch:failed", "failed", 2)
add("mcp:launch:snoozed", "research/70 snoozed", snoozedUntil="2099-01-01T00:00:00.000Z")
run("mcp:launch:snoozed", "completed")
add("mcp:launch:interrupted-snoozed", "research/71 interrupted and snoozed", snoozedUntil="2099-01-01T00:00:00.000Z")
run("mcp:launch:interrupted-snoozed", "interrupted")
add("mcp:launch:interrupted-expired", "research/72 interrupted, snooze expired", snoozedUntil="2026-11-25T05:00:00.000Z")
run("mcp:launch:interrupted-expired", "interrupted")
add("mcp:launch:recovered", "research/73 interrupted then completed")
run("mcp:launch:recovered", "interrupted", 1); run("mcp:launch:recovered", "completed", 2)
add("mcp:launch:snooze-expired", "research/74 completed, snooze expired", snoozedUntil="2026-11-25T05:00:00.000Z")
run("mcp:launch:snooze-expired", "completed")
add("mcp:launch:closed-failed", "research/75 closed after failure")
run("mcp:launch:closed-failed", "failed")
db.commit()
PY
  cat >"$STUB/ledger-paused.json" <<'JSON'
{"owner":{},"children":[
 {"thread_id":"mcp:launch:interrupted","purpose":"research","issue":"own-a/research#68","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:failed","purpose":"research","issue":"own-a/research#69","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:snoozed","purpose":"research","issue":"own-a/research#70","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:interrupted-snoozed","purpose":"research","issue":"own-a/research#71","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:interrupted-expired","purpose":"research","issue":"own-a/research#72","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:recovered","purpose":"research","issue":"own-a/research#73","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:snooze-expired","purpose":"research","issue":"own-a/research#74","started_at":"2026-11-25T00:00:00Z","closed_at":null,"outcome":null,"note":null},
 {"thread_id":"mcp:launch:closed-failed","purpose":"research","issue":"own-a/research#75","started_at":"2026-11-25T00:00:00Z","closed_at":"2026-11-25T03:00:00Z","outcome":"failed","note":"retired"}
],"since_you_left":[],"outage":null}
JSON
  run python3 "$HELPER" --db "$DB" --ledger "$STUB/ledger-paused.json" --slots "$STUB/slots.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.children[] | [.thread_id, .state]] | sort' <<<"$output")" = '[["mcp:launch:closed-failed","closed_unsettled"],["mcp:launch:failed","paused"],["mcp:launch:interrupted","paused"],["mcp:launch:interrupted-expired","paused"],["mcp:launch:interrupted-snoozed","paused"],["mcp:launch:recovered","finished"],["mcp:launch:snooze-expired","finished"],["mcp:launch:snoozed","paused"]]' ]
}

@test "a closed-issue thread whose slot is parked or awaiting CI is not listed, and a thread with no slot still is (example_conf/2888)" {
  closed own-a/example_conf#1635
  echo '{"slots":[{"issue":"own-a/example_conf#1635","thread_id":"t-closed","state":"parked"},{"issue":"own-a/example_conf#1635","thread_id":"t-dup","state":"awaiting_ci"}]}' >"$STUB/slots-2888.json"
  run python3 "$HELPER" --db "$DB" --slots "$STUB/slots-2888.json"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.threads[].thread_id] | sort' <<<"$output")" = '[]' ]
  echo '{"slots":[{"issue":"own-a/example_conf#1635","thread_id":"t-closed","state":"parked"}]}' >"$STUB/slots-2888.json"
  run python3 "$HELPER" --db "$DB" --slots "$STUB/slots-2888.json"
  [ "$(jq -c '[.threads[].thread_id] | sort' <<<"$output")" = '["t-dup"]' ]
}
