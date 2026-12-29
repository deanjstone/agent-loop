#!/usr/bin/env bats
# scripts/t3-settle-thread.sh (example_conf#1687): stop and settle one T3 thread over the
# running server's orchestration socket, so a closed issue's worker thread is not left in the
# owner's list. T3 is the stub of t3_stub_helper.bash: a fake t3 binary, a fake curl serving
# the shell snapshot and a real local WebSocket server that records each request.

bats_require_minimum_version 1.5.0

load test_helper.bash
load t3_stub_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/t3-settle-thread.sh"
  setup_t3_stubs
}

teardown() {
  teardown_t3_stubs
}

snapshot_with() {
  # $1 = the worker thread's extra fields (comma-prefixed)
  cat > "$STUB_BIN/snapshot.json" <<JSON
{"projects": [{"id": "proj-1", "title": "example_conf", "workspaceRoot": "/x", "deletedAt": null}],
 "threads": [
   {"id": "t-other", "projectId": "proj-1", "title": "Other", "archivedAt": null, "deletedAt": null},
   {"id": "t-worker", "projectId": "proj-1", "title": "example_conf/1687 fix: x", "archivedAt": null, "deletedAt": null$1}]}
JSON
}

@test "stops the thread, then settles it, with distinct command ids, and prints settled" {
  snapshot_with ""
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  [ "$output" = $'settled\tt-worker' ]
  launched "
types = [(m['tag'], m['payload']['type'], m['payload']['threadId']) for m in msgs]
assert types == [('orchestration.dispatchCommand', 'thread.stop', 't-worker'), ('orchestration.dispatchCommand', 'thread.settle', 't-worker')], types
assert msgs[0]['payload']['stopDelegatedTasks'] is True
assert msgs[0]['payload']['commandId'] != msgs[1]['payload']['commandId']
"
  [ ! -e "$STUB_BIN/sessions" ]
}

@test "the bearer token never reaches a command line or the output" {
  snapshot_with ""
  run "$SCRIPT" t-worker
  [[ "$output" != *tok-SECRET* ]]
  ! grep -q "tok-SECRET" "$STUB_BIN/t3.log"
}

@test "a thread already settled by the owner is left alone" {
  snapshot_with ', "settledOverride": "settled", "settledAt": "2026-11-25T01:00:00Z"'
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  [ "$output" = $'already\tt-worker' ]
  [ ! -e "$STUB_BIN/launched.jsonl" ]
}

@test "a thread T3 auto-settled is left alone, and one unsettled by the owner is settled" {
  snapshot_with ', "settledAt": "2026-11-25T01:00:00Z"'
  run "$SCRIPT" t-worker
  [ "$output" = $'already\tt-worker' ]
  snapshot_with ', "settledOverride": "active", "settledAt": "2026-11-25T01:00:00Z"'
  run "$SCRIPT" t-worker
  [ "$output" = $'settled\tt-worker' ]
}

@test "an archived thread is left alone" {
  snapshot_with ', "archivedAt": "2026-11-25T01:00:00Z"'
  # the base object already has archivedAt null; a later key wins in the JSON parse
  run "$SCRIPT" t-worker
  [ "$output" = $'already\tt-worker' ]
  [ ! -e "$STUB_BIN/launched.jsonl" ]
}

@test "a thread not on this server exits 3 and changes nothing" {
  snapshot_with ""
  run --separate-stderr "$SCRIPT" t-homelab
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"t-homelab is not on this T3 server"* ]]
  [ ! -e "$STUB_BIN/launched.jsonl" ]
}

@test "a refused stop is a warning: the settle still goes through" {
  snapshot_with ""
  touch "$STUB_BIN/fail_stop"
  run --separate-stderr "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  [ "$output" = $'settled\tt-worker' ]
  [[ "$stderr" == *"thread.stop refused (thread is idle)"* ]]
  launched "assert [m['payload']['type'] for m in msgs] == ['thread.stop', 'thread.settle']"
}

@test "a refused settle exits 2 with T3's reason" {
  snapshot_with ""
  touch "$STUB_BIN/fail_settle"
  run --separate-stderr "$SCRIPT" t-worker
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"T3 rejected the settle (thread has a running turn)"* ]]
}

@test "a server that is down exits 1 and settles nothing" {
  snapshot_with ""
  touch "$STUB_BIN/curl_refuses"
  run --separate-stderr "$SCRIPT" t-worker
  [ "$status" -eq 1 ]
  [ ! -e "$STUB_BIN/launched.jsonl" ]
}

@test "no thread id is a usage error" {
  run --separate-stderr "$SCRIPT"
  [ "$status" -eq 64 ]
  [[ "$stderr" == usage:* ]]
}

ungroup_fixture() {
  cat > "$STUB_BIN/groups.json" <<JSON
{"waiting": "g-waiting", "needs_you": "g-needs"}
JSON
  export SLOT_WORKER_GROUPS_FILE="$STUB_BIN/groups.json"
}

@test "a thread in Waiting is ungrouped before it is stopped and settled" {
  ungroup_fixture
  snapshot_with ', "group": {"id": "g-waiting", "name": "Waiting", "icon": {"kind": "lucide", "name": "clock", "color": "amber"}}'
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  [ "$output" = $'settled\tt-worker' ]
  launched "
types = [(m['payload']['type'], m['payload'].get('group', 'absent'), m['payload'].get('expectedGroup', {}).get('id') if m['payload'].get('expectedGroup') else None) for m in msgs]
assert types == [('thread.group.set', None, 'g-waiting'), ('thread.stop', 'absent', None), ('thread.settle', 'absent', None)], types
"
}

@test "a thread in Needs you is ungrouped too" {
  ungroup_fixture
  snapshot_with ', "group": {"id": "g-needs", "name": "Needs you", "icon": {"kind": "lucide", "name": "hand", "color": "rose"}}'
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  launched "assert msgs[0]['payload']['type'] == 'thread.group.set' and msgs[0]['payload']['expectedGroup']['id'] == 'g-needs'"
}

@test "a thread in no group, or in the Workers group, is not ungrouped" {
  ungroup_fixture
  snapshot_with ""
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  snapshot_with ', "group": {"id": "g-workers", "name": "Workers", "icon": {"kind": "lucide", "name": "cog", "color": "blue"}}'
  rm -f "$STUB_BIN/launched.jsonl"
  run "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  launched "assert [m['payload']['type'] for m in msgs] == ['thread.stop', 'thread.settle'], [m['payload']['type'] for m in msgs]"
}

@test "a failed ungroup is a warning: the thread is still stopped and settled" {
  ungroup_fixture
  snapshot_with ', "group": {"id": "g-waiting", "name": "Waiting", "icon": {"kind": "lucide", "name": "clock", "color": "amber"}}'
  touch "$STUB_BIN/fail_ungroup"
  run --separate-stderr "$SCRIPT" t-worker
  [ "$status" -eq 0 ]
  [ "$output" = $'settled\tt-worker' ]
  [[ "$stderr" == *"thread.group.set refused (thread is idle)"* ]]
  launched "assert [m['payload']['type'] for m in msgs] == ['thread.group.set', 'thread.stop', 'thread.settle']"
}
