#!/usr/bin/env bats
# t3-open-thread.sh — open a T3 Code thread in a project and start its first turn with a
# prompt, via the running server's orchestration shell snapshot (HTTP) and its
# orchestration.launchThread RPC (WebSocket).

bats_require_minimum_version 1.5.0

load test_helper.bash
load t3_stub_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/envs/exhosta/scripts/t3-open-thread.sh"
  setup_t3_stubs
  PROMPT_FILE="$STUB_BIN/prompt.txt"
  printf 'Pick up deanjstone/exhosta#117.\nSecond line.' > "$PROMPT_FILE"
}

teardown() {
  teardown_t3_stubs
}

snapshot_with() {
  # $1 = extra thread JSON objects (comma-prefixed) appended to the thread list
  cat > "$STUB_BIN/snapshot.json" <<JSON
{"projects": [
   {"id": "proj-old", "title": "exhosta", "workspaceRoot": "/home/example/repos/exhosta", "deletedAt": "2026-01-01T00:00:00Z"},
   {"id": "proj-hl", "title": "exhosta", "workspaceRoot": "/home/example/repos/exhosta", "deletedAt": null}],
 "threads": [
   {"id": "t-1", "projectId": "proj-other", "title": "Something", "createdAt": "2026-09-30T00:00:00Z",
    "modelSelection": {"instanceId": "claudeAgent", "model": "claude-opus-5-6"}, "archivedAt": null, "deletedAt": null}$1]}
JSON
}

@test "creates a thread in the matching project and starts a turn with the prompt" {
  snapshot_with ""
  run "$SCRIPT" --project /home/example/repos/exhosta --title "exhosta#117 — rebuild" --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ]
  [[ "$output" == "created"$'\t'"exhosta#117 — rebuild"$'\t'* ]]
  thread_id="${output##*$'\t'}"
  launched "
assert len(msgs) == 1 and msgs[0]['_tag'] == 'Request' and msgs[0]['tag'] == 'orchestration.launchThread', msgs
assert launch['projectId'] == 'proj-hl', 'live project chosen, deleted one skipped'
assert launch['title'] == 'exhosta#117 — rebuild'
assert launch['threadId'] == '$thread_id'
assert launch['modelSelection'] == {'instanceId': 'claudeAgent', 'model': 'claude-opus-5-6'}, 'copied from latest thread'
assert launch['runtimeMode'] == 'full-access' and launch['interactionMode'] == 'default'
assert launch['workspaceStrategy'] == {'type': 'root'}
assert launch['initialMessage']['attachments'] == []
assert launch['initialMessage']['text'] == 'Pick up deanjstone/exhosta#117.\nSecond line.'
assert launch['commandId'] != launch['threadId']
"
}

@test "reads the prompt from stdin with --prompt-file -, matches a project with a trailing slash, and --model overrides the model copied from the latest thread" {
  snapshot_with ""
  run bash -c "printf 'from stdin' | '$SCRIPT' --project /home/example/repos/exhosta --title T --prompt-file -"
  [ "$status" -eq 0 ]
  launched "assert launch['initialMessage']['text'] == 'from stdin'"

  rm -f "$STUB_BIN/launched.jsonl"
  run "$SCRIPT" --project /home/example/repos/exhosta/ --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ] || { echo "case: trailing slash on --project" >&2; return 1; }
  launched "assert launch['projectId'] == 'proj-hl'"

  rm -f "$STUB_BIN/launched.jsonl"
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE" \
    --model '{"instanceId": "claudeAgent", "model": "claude-sonnet-5"}'
  [ "$status" -eq 0 ] || { echo "case: --model override" >&2; return 1; }
  launched "assert launch['modelSelection']['model'] == 'claude-sonnet-5'"
}

@test "never puts the bearer token on a command line and always revokes it" {
  snapshot_with ""
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE" --label "my label"
  if grep -q "INLINE-AUTH" "$STUB_BIN/headers.log"; then return 1; fi
  grep -q "Authorization: Bearer tok-SECRET" "$STUB_BIN/headers.log"
  grep -q "^Authorization: Bearer tok-SECRET" "$STUB_BIN/ws_headers.log"
  if grep -q "^GET .*tok-SECRET" "$STUB_BIN/ws_headers.log"; then return 1; fi
  [[ "$output" != *"tok-SECRET"* ]]
  grep -q "^auth session issue --ttl 5m --label my label" "$STUB_BIN/t3.log"
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "--dedup-prefix skips when an unarchived thread with that prefix is open" {
  snapshot_with ', {"id": "t-2", "projectId": "proj-hl", "title": "exhosta#117 — earlier", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": null, "deletedAt": null}'
  run "$SCRIPT" --project /home/example/repos/exhosta --title "exhosta#117 — rebuild" --prompt-file "$PROMPT_FILE" --dedup-prefix "exhosta#117"
  [ "$status" -eq 10 ]
  [ "$output" = "open"$'\t'"exhosta#117 — earlier" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "--dedup-prefix ignores archived threads and other projects" {
  snapshot_with ', {"id": "t-2", "projectId": "proj-hl", "title": "exhosta#117 — old", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": "2026-09-30T05:00:00Z", "deletedAt": null}, {"id": "t-3", "projectId": "proj-other", "title": "exhosta#117 — elsewhere", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": null, "deletedAt": null}'
  run "$SCRIPT" --project /home/example/repos/exhosta --title "exhosta#117 — rebuild" --prompt-file "$PROMPT_FILE" --dedup-prefix "exhosta#117"
  [ "$status" -eq 0 ]
  [[ "$output" == created* ]]
}

@test "--dedup-prefix ignores threads settled in T3, but not ones marked active" {
  snapshot_with ', {"id": "t-2", "projectId": "proj-hl", "title": "exhosta#117 — settled", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": null, "settledOverride": "settled", "settledAt": "2026-09-30T05:00:00Z", "deletedAt": null}'
  run "$SCRIPT" --project /home/example/repos/exhosta --title "exhosta#117 — rebuild" --prompt-file "$PROMPT_FILE" --dedup-prefix "exhosta#117"
  [ "$status" -eq 0 ]
  [[ "$output" == created* ]]

  rm -f "$STUB_BIN/launched.jsonl"
  snapshot_with ', {"id": "t-2", "projectId": "proj-hl", "title": "exhosta#117 — reopened", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": null, "settledOverride": "active", "settledAt": null, "deletedAt": null}'
  run "$SCRIPT" --project /home/example/repos/exhosta --title "exhosta#117 — rebuild" --prompt-file "$PROMPT_FILE" --dedup-prefix "exhosta#117"
  [ "$status" -eq 10 ]
  [ "$output" = "open"$'\t'"exhosta#117 — reopened" ]
}

@test "without --dedup-prefix an open thread with the same title does not block" {
  snapshot_with ', {"id": "t-2", "projectId": "proj-hl", "title": "T", "createdAt": "2026-09-30T01:00:00Z", "archivedAt": null, "deletedAt": null}'
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ]
}

@test "exits 1 with a reason when the T3 server has no runtime state" {
  rm "$T3CODE_HOME/userdata/server-runtime.json"
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 1 ]
  [ "$stderr" = "T3 server not found" ]
}

@test "exits 1 with a reason when the project is not registered in T3" {
  snapshot_with ""
  run --separate-stderr "$SCRIPT" --project /nowhere --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 1 ]
  [ "$stderr" = "no live T3 project for /nowhere" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
}

@test "speaks orchestration protocol 2 on both the snapshot and the socket" {
  snapshot_with ""
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ]
  grep -qx "x-t3-orchestration-protocol: 2" "$STUB_BIN/headers.log"
  grep -q "^GET /ws?orchestrationProtocol=2 HTTP/1.1" "$STUB_BIN/ws_headers.log"
}

@test "exits 1 naming the cause when the snapshot is not JSON" {
  touch "$STUB_BIN/html_snapshot"
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 1 ]
  [ "$stderr" = "T3 snapshot is not JSON (has the server API changed?)" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "exits 1 when the T3 socket cannot be reached" {
  snapshot_with ""
  kill "$WS_STUB_PID"; wait "$WS_STUB_PID" 2>/dev/null || true
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 1 ]
  [[ "$stderr" == "could not reach the T3 socket ("* ]]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "exits 2 with the server's reason and still revokes when the launch fails" {
  snapshot_with ""
  touch "$STUB_BIN/fail_launch"
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 2 ]
  [ "$stderr" = "T3 rejected the thread (project is archived)" ]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "exits 64 without touching the server when a required option is missing or the prompt is empty" {
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T
  [ "$status" -eq 64 ]
  [[ "$stderr" == *"usage:"* ]]
  [ ! -f "$STUB_BIN/t3.log" ]

  : > "$PROMPT_FILE"
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 64 ] || { echo "case: empty prompt" >&2; return 1; }
  [ ! -f "$STUB_BIN/t3.log" ] || { echo "case: empty prompt" >&2; return 1; }
}

@test "with no service state, uses the running server's binary (desktop layout) or the one T3_BIN names" {
  snapshot_with ""
  rm "$T3CODE_HOME/runtime/service-state.json"
  mkdir -p "$STUB_BIN/proc/1"
  ln -s "$T3CODE_HOME/runtime/versions/9.9.9/t3" "$STUB_BIN/proc/1/exe"
  T3_PROC_ROOT="$STUB_BIN/proc" run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ]
  grep -q "auth session issue" "$STUB_BIN/t3.log"
  grep -q "auth session revoke sess-1" "$STUB_BIN/t3.log"

  rm -f "$STUB_BIN/t3.log"
  T3_BIN="$T3CODE_HOME/runtime/versions/9.9.9/t3" run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 0 ] || { echo "case: T3_BIN" >&2; return 1; }
  grep -q "auth session issue" "$STUB_BIN/t3.log" || { echo "case: T3_BIN" >&2; return 1; }
}

@test "--worktree-branch and --base-ref launch into a new worktree, not from origin by default" {
  snapshot_with ""
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE" \
    --worktree-branch "t3/email-7" --base-ref main
  [ "$status" -eq 0 ]
  launched "assert launch['workspaceStrategy'] == {'type': 'worktree', 'baseRef': 'main', 'branch': 't3/email-7', 'startFromOrigin': False}, launch['workspaceStrategy']"
}

@test "--from-origin sets startFromOrigin, and quotes in a ref survive as JSON" {
  snapshot_with ""
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE" \
    --worktree-branch 'feature/"odd"' --base-ref 'origin\main' --from-origin
  [ "$status" -eq 0 ]
  launched "assert launch['workspaceStrategy'] == {'type': 'worktree', 'baseRef': 'origin\\\\main', 'branch': 'feature/\"odd\"', 'startFromOrigin': True}, launch['workspaceStrategy']"
}

@test "a worktree launch needs --base-ref; a branch is optional, but an empty one is refused (config#2238)" {
  snapshot_with ""
  for args in "--worktree-branch b" "--from-origin" "--worktree-branch b --from-origin" "--worktree-branch '' --base-ref main"; do
    eval "run --separate-stderr \"\$SCRIPT\" --project /home/example/repos/exhosta --title T --prompt-file \"\$PROMPT_FILE\" $args"
    [ "$status" -eq 64 ]
    [[ "$stderr" == *"--base-ref is required for a worktree launch"* ]] || [[ "$stderr" == *"--worktree-branch must not be empty"* ]]
  done
  [ ! -f "$STUB_BIN/t3.log" ]
  run "$SCRIPT" --project /home/example/repos/exhosta --title T --prompt-file "$PROMPT_FILE" --base-ref main --from-origin
  [ "$status" -eq 0 ]
  launched "assert launch['workspaceStrategy'] == {'type': 'worktree', 'baseRef': 'main', 'startFromOrigin': True}, launch['workspaceStrategy']"
}

# ── --keep-thread and --reuse (example_conf#1556) ─────────────────────────────
# The exhosta standby's thread is looked up by id (kept when live) and by title (reused,
# unsettled if need be), and a new thread is launched only when neither answers.

# rpc_tags: one "<tag> <command type or ->" line per RPC the stub recorded, in order.
rpc_tags() {
  python3 - "$STUB_BIN/launched.jsonl" <<'PY'
import json, sys
try:
    msgs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
except OSError:
    msgs = []
for m in msgs:
    print(m["tag"], m["payload"].get("type", "-"))
PY
}

# rpc_payload <n> <key>: a field of the nth recorded RPC's payload.
rpc_payload() {
  python3 - "$STUB_BIN/launched.jsonl" "$1" "$2" <<'PY'
import json, sys
msgs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(msgs[int(sys.argv[2])]["payload"].get(sys.argv[3], "<absent>"))
PY
}

standby_thread() {
  # $1 id, $2 title, $3 extra JSON fields (comma-prefixed), $4 createdAt (default 2026-11-20T00:00:00Z).
  # archivedAt and deletedAt are absent unless $3 sets them: absent means not archived, not deleted.
  printf ', {"id": "%s", "projectId": "proj-hl", "title": "%s", "createdAt": "%s"%s}' \
    "$1" "$2" "${4:-2026-11-20T00:00:00Z}" "${3:-}"
}

SETTLED=', "settledOverride": "settled", "settledAt": "2026-11-21T00:00:00Z"'
AQ='Aquila 🏠 22 Nov'

@test "--keep-thread leaves a live thread alone: no RPC, nothing created" {
  snapshot_with "$(standby_thread live-1 'Aquila' ', "settledOverride": "active", "settledAt": null')"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --keep-thread live-1 --reuse
  [ "$status" -eq 0 ]
  [ "$output" = "live"$'\t'"Aquila"$'\t'"live-1" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "--keep-thread counts a thread with no settled fields at all as live" {
  snapshot_with "$(standby_thread live-1 'Aquila')"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --keep-thread live-1 --reuse
  [ "$status" -eq 0 ]
  [ "$output" = "live"$'\t'"Aquila"$'\t'"live-1" ]
}

@test "--reuse unsettles the settled thread whose title matches, and creates nothing" {
  snapshot_with "$(standby_thread old-1 'Aquila' "$SETTLED" 2026-11-21T00:00:00Z)$(standby_thread today-1 "$AQ" "$SETTLED")"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --keep-thread old-1 --reuse
  [ "$status" -eq 0 ]
  [ "$output" = "reused"$'\t'"$AQ"$'\t'"today-1" ]
  [ "$(rpc_tags)" = "orchestration.dispatchCommand thread.unsettle" ]
  [ "$(rpc_payload 0 threadId)" = "today-1" ]
  [ "$(rpc_payload 0 reason)" = "user" ]
  [ -n "$(rpc_payload 0 commandId)" ]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "--reuse unarchives, then unsettles, then unsnoozes, in that order" {
  snapshot_with "$(standby_thread today-1 "$AQ" ', "archivedAt": "2026-11-22T01:00:00Z", "settledOverride": "settled", "settledAt": "2026-11-21T00:00:00Z", "snoozedUntil": "2099-01-01T00:00:00Z"')"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$status" -eq 0 ]
  [ "$output" = "reused"$'\t'"$AQ"$'\t'"today-1" ]
  [ "$(rpc_tags)" = "$(printf 'orchestration.dispatchCommand thread.unarchive\norchestration.dispatchCommand thread.unsettle\norchestration.dispatchCommand thread.unsnooze')" ]
}

@test "--reuse sends nothing for a matching thread that is already live" {
  snapshot_with "$(standby_thread today-1 "$AQ" ', "settledOverride": "active", "settledAt": null')"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$status" -eq 0 ]
  [ "$output" = "reused"$'\t'"$AQ"$'\t'"today-1" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
}

@test "--reuse launches exactly one new thread, carrying the prompt, when no title matches" {
  snapshot_with "$(standby_thread old-1 'Aquila' "$SETTLED")$(standby_thread other-1 'Aquila 🏠 21 Nov' "$SETTLED")"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --keep-thread old-1 --reuse
  [ "$status" -eq 0 ]
  [[ "$output" == "created"$'\t'"$AQ"$'\t'* ]]
  [ "$(rpc_tags)" = "orchestration.launchThread -" ]
  launched "assert launch['title'] == 'Aquila 🏠 22 Nov' and launch['projectId'] == 'proj-hl'"
  launched "assert launch['initialMessage']['text'] == 'Pick up deanjstone/exhosta#117.\nSecond line.'"
}

@test "--reuse matches the whole title, in this project only, and skips deleted threads" {
  snapshot_other=', {"id": "elsewhere-1", "projectId": "proj-other", "title": "'"$AQ"'", "createdAt": "2026-11-20T00:00:00Z", "archivedAt": null, "deletedAt": null}'
  snapshot_with "$(standby_thread prefix-1 "$AQ extra" "$SETTLED")$(standby_thread del-1 "$AQ" "$SETTLED, \"deletedAt\": \"2026-11-22T00:00:00Z\"")$snapshot_other"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$status" -eq 0 ]
  [[ "$output" == "created"$'\t'* ]]
  [ "$(rpc_tags)" = "orchestration.launchThread -" ]
}

@test "--reuse prefers a live match, then the newest" {
  snapshot_with "$(standby_thread newest-1 "$AQ" "$SETTLED" 2026-11-22T03:00:00Z)$(standby_thread live-1 "$AQ" ', "settledOverride": "active", "settledAt": null' 2026-11-22T01:00:00Z)"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$output" = "reused"$'\t'"$AQ"$'\t'"live-1" ]
  [ ! -f "$STUB_BIN/launched.jsonl" ]

  snapshot_with "$(standby_thread older-1 "$AQ" "$SETTLED" 2026-11-22T01:00:00Z)$(standby_thread newest-1 "$AQ" "$SETTLED" 2026-11-22T03:00:00Z)"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$output" = "reused"$'\t'"$AQ"$'\t'"newest-1" ]
  [ "$(rpc_payload 0 threadId)" = "newest-1" ]
}

@test "--keep-thread alone launches a new thread when the named one is gone, and reuses nothing" {
  snapshot_with "$(standby_thread today-1 "$AQ" "$SETTLED")"
  run "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --keep-thread gone-1
  [ "$status" -eq 0 ]
  [[ "$output" == "created"$'\t'* ]]
  [ "$(rpc_tags)" = "orchestration.launchThread -" ]
}

@test "exits 2 with the server's reason when an unsettle is refused" {
  snapshot_with "$(standby_thread today-1 "$AQ" "$SETTLED")"
  touch "$STUB_BIN/fail_launch"
  run --separate-stderr "$SCRIPT" --project /home/example/repos/exhosta --title "$AQ" --prompt-file "$PROMPT_FILE" --reuse
  [ "$status" -eq 2 ]
  [[ "$stderr" == "T3 rejected the thread ("* ]]
  grep -q "^auth session revoke sess-1" "$STUB_BIN/t3.log"
}

@test "--project-id launches into the live project with that id, without a workspace root (config#2238)" {
  snapshot_with ""
  run "$SCRIPT" --project-id proj-hl --title T --prompt-file "$PROMPT_FILE" --base-ref main --from-origin
  [ "$status" -eq 0 ]
  launched "assert launch['projectId'] == 'proj-hl', launch['projectId']"
}

@test "--project-id with no live project with that id refuses and creates nothing (config#2238)" {
  snapshot_with ""
  run --separate-stderr "$SCRIPT" --project-id proj-old --title T --prompt-file "$PROMPT_FILE"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no live T3 project with id proj-old"* ]]
  [ ! -f "$STUB_BIN/launched.jsonl" ]
}
