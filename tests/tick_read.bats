#!/usr/bin/env bats
#
# scripts/tick-read.sh (example_conf#1558): the tick's first call. One fixed JSON line for what step 1
# of the Tick checklist and the loop-wake files hold: the freshness of direction.json, afk.json and
# work-order.json, the tick_gate inputs of both roles, the effective slot_cap and host_caps, the
# load, I/O, memory, disk and quiet-window gate verdicts, and the work order's item counts. A missing
# or stale (over 15 min) direction.json or afk.json makes it re-run step 1's reads itself.
#
# Every external is a stub: the deploy-copy sync, budget-signals and the needs:owner lister are
# scripts the test writes, the directives come from a saved result (directives_effective.py --file),
# /proc is a fixture directory, the clock and the Sydney time are set by the test. Nothing here
# reaches loop-state, GitHub or the real /proc.

load test_helper.bash

NOW_ISO="2026-11-20T22:00:00Z"
FRESH_ISO="2026-11-20T21:55:00Z"
STALE_ISO="2026-11-20T21:30:00Z"

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/tick-read.sh"
  setup_fake_home
  STUB="$(mktemp -d)"
  export STUB
  DIR="$STUB/loop-wake"
  mkdir -p "$DIR" "$STUB/hooks" "$STUB/proc/pressure"
  ln -s "$REPO_ROOT/hooks/directives_effective.py" "$STUB/hooks/directives_effective.py"
  ln -s "$REPO_ROOT/hooks/owner_answered.py" "$STUB/hooks/owner_answered.py"

  # The step-1 externals, each logging its call.
  cat > "$STUB/sync.sh" <<'EOF'
#!/usr/bin/env bash
echo sync >> "$STUB/calls.log"
[ ! -f "$STUB/sync_fails" ] || { echo "sync: boom" >&2; exit 1; }
EOF
  cat > "$STUB/budget-signals" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--check-credits" ]; then cat "$STUB/credit.json"; exit "$(cat "$STUB/credit_rc" 2>/dev/null || echo 0)"; fi
echo budget >> "$STUB/calls.log"
[ ! -f "$STUB/budget_fails" ] || exit 1
cat "$STUB/budget.json"
EOF
  cat > "$STUB/hooks/backlog-labels.py" <<'EOF'
import os, sys
with open(os.path.join(os.environ["STUB"], "calls.log"), "a") as log:
    log.write("needs-owner\n")
if sys.argv[1:] != ["needs-owner"]:
    sys.exit("unexpected: %s" % sys.argv[1:])
if os.path.exists(os.path.join(os.environ["STUB"], "needs_fails")):
    sys.exit("gh: boom")
sys.stdout.write(open(os.path.join(os.environ["STUB"], "needs.json")).read())
EOF
  # Never the real claude: a stub that logs, fails on claude_fails, and on claude_heals swaps in a
  # budget-signals reply without the 401 (the refreshed token).
  cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "$STUB/calls.log"
[ ! -f "$STUB/claude_fails" ] || { echo "claude: boom" >&2; exit 3; }
[ ! -f "$STUB/claude_heals" ] || cp "$STUB/budget_healed.json" "$STUB/budget.json"
echo ok
EOF
  # The slot reader (directives_effective.py --slots <state>): one JSON file per state, empty by default.
  # --slots all prefers slots-all.json and falls back to slots-ready.json, so an older fixture still feeds ready slots.
  cat > "$STUB/slots" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/slots.log"
[ ! -f "$STUB/slots_fail" ] || { echo "loop-state unreachable" >&2; exit 1; }
state="${2:-}"
if [ -f "$STUB/slots-$state.json" ]; then cat "$STUB/slots-$state.json"
elif [ "$state" = all ] && [ -f "$STUB/slots-ready.json" ]; then cat "$STUB/slots-ready.json"
else echo '{"slots":[]}'; fi
EOF
  # The server's status read (directives_effective.py --status): prints $STUB/status.json, unreadable by default.
  cat > "$STUB/status" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$STUB/status.log"
if [ -f "$STUB/status.json" ]; then cat "$STUB/status.json"; else echo "loop-state unreachable" >&2; exit 1; fi
EOF2
  # The settle step (scripts/settle-finished-threads.sh, example_conf#2234): logs its args, prints $STUB/settle_out
  # (its summary line by default), prints $STUB/settle_err to stderr and exits $STUB/settle_rc (0 by default).
  cat > "$STUB/settle" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$STUB/settle.log"
if [ -f "$STUB/settle_out" ]; then cat "$STUB/settle_out"; else echo "settle-finished-threads: 0 listed, 0 settled, 0 failed, 0 unread"; fi
[ ! -f "$STUB/settle_err" ] || cat "$STUB/settle_err" >&2
[ ! -f "$STUB/settle_rc" ] || exit "$(cat "$STUB/settle_rc")"
EOF2
  # The sweep's read (hooks/t3-unsettled-workers.py): prints $STUB/unsettled.json, empty by default.
  cat > "$STUB/unsettled" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/unsettled.log"
[ ! -f "$STUB/unsettled_fail" ] || { echo "t3 state unreadable" >&2; exit 1; }
if [ -f "$STUB/unsettled.json" ]; then cat "$STUB/unsettled.json"; else echo '{"read":true,"threads":[],"errors":[]}'; fi
EOF
  # The priority reader (hooks/backlog-labels.py priority <ref>...): prints $STUB/priority.json, empty by default.
  cat > "$STUB/priority" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/priority.log"
[ ! -f "$STUB/priority_fail" ] || { echo "gh: rate limited" >&2; exit 1; }
if [ -f "$STUB/priority.json" ]; then cat "$STUB/priority.json"; else echo '{"paused":false,"waiting":false,"priority":{}}'; fi
EOF
  chmod +x "$STUB/sync.sh" "$STUB/budget-signals" "$STUB/claude" "$STUB/slots" "$STUB/status" "$STUB/unsettled" "$STUB/settle" "$STUB/priority"
  echo '{"window_used_percent": 31.5, "weekly_used_percent": 22, "weekly_resets_at": "2026-11-25T21:00:00+00:00", "weekly_pace": 0.8, "errors": ["window: stale"]}' > "$STUB/budget.json"
  echo '[{"repository": {"nameWithOwner": "deanjstone/argus"}, "number": 12, "title": "t", "url": "u"}]' > "$STUB/needs.json"

  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []'

  # A quiet, healthy host.
  printf '0.50 0.60 0.70 1/200 123\n' > "$STUB/proc/loadavg"
  proc_pressure io "0.00" "1.00"
  proc_pressure memory "2.00" "0.00"

  export TICK_READ_DIR="$DIR" TICK_READ_HOOKS="$STUB/hooks" TICK_READ_SYNC="$STUB/sync.sh"
  export TICK_READ_LOCK="$STUB/deploy.lock" TICK_READ_BUDGET_BIN="$STUB/budget-signals"
  export TICK_READ_DIRECTIVES_FILE="$STUB/directives.json" TICK_READ_PROC_DIR="$STUB/proc"
  export TICK_READ_NOW="$NOW_ISO" TICK_READ_SYDNEY_TIME="14:00" TICK_READ_SYDNEY_ZONE="AEDT"
  export TICK_READ_HOST="exhosta" TICK_READ_DISK_USE="40"
  export TICK_READ_UNSETTLED="$STUB/unsettled" TICK_READ_SETTLE="$STUB/settle"
  export TICK_READ_SLOTS="$STUB/slots" TICK_READ_STATUS="$STUB/status" TICK_READ_CLAUDE_BIN="$STUB/claude" BUDGET_SIGNALS_STATE_DIR="$STUB/budget-state"
  export TICK_READ_PRIORITY="$STUB/priority"
  # loop-state's lease_read, stubbed: it answers $STUB/lease.json, and fails when that file is absent.
  cat > "$STUB/lease" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB/lease.calls"
[ "$1" = --lease ] || exit 64
[ -f "$STUB/lease.json" ] || { echo "lease: unreadable" >&2; exit 1; }
cat "$STUB/lease.json"
EOF
  chmod +x "$STUB/lease"
  export TICK_READ_LEASE="$STUB/lease"
  unset TICK_READ_OWNER_QUIET_HOURS
  : > "$STUB/calls.log"
}

teardown() {
  teardown_fake_home
  [ -n "${STUB:-}" ] && rm -rf "$STUB"
}

directives() {  # directives <record YAML with a version: line>
  directives_result "$1" > "$STUB/directives.json"
}

priority_directives() {  # directives with the priority class configured (config#2462)
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []\npriority:\n  maps:\n    - acme-org/tracker#1\n  labels:\n    - efficiency:orchestrator\n  paused: false'
}

paused_priority_directives() {  # same, with off-priority work paused (config#2462)
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []\npriority:\n  maps:\n    - acme-org/tracker#1\n  labels:\n    - efficiency:orchestrator\n  paused: true'
}

# proc_pressure <io|memory> <some avg60> <full avg60>
proc_pressure() {
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=%s avg300=0.00 total=1\n' "$2" "$3" > "$STUB/proc/pressure/$1"
}

# write_direction <gathered_at>, write_afk <gathered_at>: the loop-wake files as loop-wake writes them.
write_direction() {
  cat > "$DIR/direction.json" <<EOF
{"role":"direction","host":"exhosta","thread_id":"t-1","directives_version":"7","needs_owner":["deanjstone/argus#12"],"window_used_percent":34,"weekly_used_percent":27,"weekly_resets_at":"2026-11-25T21:00:00+00:00","reserve_percent":5,"errors":[],"gathered_at":"$1","weekly_pace":0.93,"context_tokens":1000,"answer":{"wake":false,"reason":"primary_alive","recorded":false}}
EOF
}

write_afk() {
  cat > "$DIR/afk.json" <<EOF
{"role":"afk","host":"exhosta","thread_id":"t-1","directives_version":"7","needs_owner":["deanjstone/argus#12"],"window_used_percent":34,"weekly_used_percent":27,"weekly_resets_at":"2026-11-25T21:00:00+00:00","reserve_percent":5,"takeable":146,"takeable_exempt":3,"host_gates_ok":true,"errors":["window: stale"],"gathered_at":"$1","weekly_pace":0.93,"slot_cap":3,"host_caps":{"exhosta":1,"hstb":2},"answer":{"wake":false,"reason":"primary_alive","recorded":false}}
EOF
}

write_order() {  # write_order <gathered_at>
  cat > "$DIR/work-order.json" <<EOF
{"version":1,"gathered_at":"$1","map_close":{"candidates":[{"ref":"a/b#1"}],"held":[],"truncated":0},
 "wave_check":{"issues":[{"ref":"a/b#2"},{"ref":"a/b#3"}]},
 "trunk_health":[{"repo":"a/x","verdict":"ok"},{"repo":"a/y","verdict":"fail","new":true},{"repo":"a/z","verdict":"soft","new":true}],
 "flags":{"open":[{"repo":"a/b"}],"queued":[{"repo":"a/d"}],"promoted":[{"repo":"a/b"},{"repo":"a/c"}],"decision_queue_lines":["l1"],"decision_queue_keys":["k1"]},
 "t3_link":{"skipped":"exhosta"},
 "awaiting_ci":{"waiting":1,"done":[{"issue":"a/b#4","result":"green","new":true}]},
 "approval_cleared":{"waiting":0,"cleared":[]},
 "worker_failed":{"checked":2,"failed":[{"issue":"a/b#5","thread_id":"t","error":"Killed: out of memory.","new":true}]},
 "unflagged":{"repos":[{"repo":"a/z","new":false}],"ahead_no_flag":[{"repo":"a/z","sha":"20c97eb00000000000000000000000000000000","short_sha":"20c97eb","ahead_by":2}]},
 "stale_flag":{"repos":[{"repo":"a/b"}]},
 "settings_drift":[{"env":"hstb","verdict":"drift","keys":["x"],"line":"drift"},{"env":"windows","verdict":"ok"}],
 "ghost_assignments":{"unassigned":["a/b#9"],"found":1,"remaining":0},
 "hygiene_due":true,"errors":["tick-prep: one"],"needs_model":true,"reasons":["wave_check","awaiting_ci_done"]}
EOF
}

all_fresh() {
  write_direction "$FRESH_ISO"
  write_afk "$FRESH_ISO"
  write_order "$FRESH_ISO"
}

read_tick() { run bash "$SCRIPT"; }

@test "tick-read: fresh files are read in place and step 1 is not re-run" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed' <<<"$output")" = false ]
  [ "$(jq -r '[.files.direction.fresh, .files.afk.fresh, .files.work_order.fresh] | @csv' <<<"$output")" = "true,true,true" ]
  [ "$(jq -r '.files.afk.age_seconds' <<<"$output")" = 300 ]
  [ ! -s "$STUB/calls.log" ]
}

@test "tick-read: the output is one compact JSON line with a fixed set of top-level keys" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output")" -eq 1 ]
  [ "$(jq -r 'keys_unsorted | join(",")' <<<"$output")" = "host,read_at,refreshed,files,tick_gate,tick_gate_json,weekly_resets_local,slot_cap,host_caps,limits,gates,owner_thread_id,owner_quiet_hours,owner_quiet,morning_digest_due,claude_api_credit,usage_refreshed,work_order,order_regenerated,slot_cap_bonus,exhosta,start_order,launch_blockers,owner_relays,standing_orders,priority_exempt,budget_rung,budget_item,budget_lift_scope,budget_rung_without_override,lift_scope_in_ordering,unsettled_workers,provider_probe,capped_slots,hygiene" ]
  [ "$(jq -r '.tick_gate | keys_unsorted | join(",")' <<<"$output")" = "direction,afk" ]
}

@test "tick-read: hygiene is one line from scripts/hygiene_gate's decision, unreadable without a work order (config#2618)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [[ "$(jq -r '.hygiene' <<<"$output")" == "hygiene: "* ]]
}

@test "tick-read: weekly_resets_local is the Sydney date and time, so a UTC value after 13:00Z lands on the next day (example_conf#1589)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.weekly_resets_local' <<<"$output")" = "Thu 26 Nov 2026, 08:00 AEDT" ]
  echo '{"window_used_percent": 31.5, "weekly_used_percent": 22, "weekly_resets_at": "2026-11-25T20:59:59Z", "weekly_pace": 0.8, "errors": []}' > "$STUB/budget.json"
  rm -f "$DIR/afk.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.weekly_resets_local' <<<"$output")" = "Thu 26 Nov 2026, 07:59 AEDT" ]
  echo '{"window_used_percent": 31.5, "weekly_used_percent": 22, "weekly_resets_at": "2026-06-24T14:00:00Z", "weekly_pace": 0.8, "errors": []}' > "$STUB/budget.json"
  rm -f "$DIR/afk.json"
  read_tick
  [ "$(jq -r '.weekly_resets_local' <<<"$output")" = "Thu 25 Jun 2026, 00:00 AEST" ]
}

@test "tick-read: weekly_resets_local is null with no weekly pair, an unparseable time or an ignore_weekly_budget override (example_conf#1589)" {
  rm -f "$DIR/afk.json"
  echo '{"window_used_percent": 10, "weekly_used_percent": 22, "errors": []}' > "$STUB/budget.json"
  read_tick
  [ "$(jq -c '.weekly_resets_local' <<<"$output")" = null ]
  echo '{"window_used_percent": 10, "weekly_used_percent": 22, "weekly_resets_at": "next week", "errors": []}' > "$STUB/budget.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.weekly_resets_local' <<<"$output")" = null ]
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: ignore"'
  all_fresh
  read_tick
  [ "$(jq -c '.weekly_resets_local' <<<"$output")" = null ]
}

@test "tick-read: tick_gate_json is each role's exact tick_gate argument text, weekly_resets_at untouched (example_conf#1683)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_gate_json | keys_unsorted | join(",")' <<<"$output")" = "direction,afk" ]
  [ "$(jq -c '.tick_gate_json.direction | fromjson' <<<"$output")" = "$(jq -c '.tick_gate.direction' <<<"$output")" ]
  [ "$(jq -c '.tick_gate_json.afk | fromjson' <<<"$output")" = "$(jq -c '.tick_gate.afk' <<<"$output")" ]
  [[ "$(jq -r '.tick_gate_json.afk' <<<"$output")" == *'"weekly_resets_at":"2026-11-25T21:00:00+00:00"'* ]]
}

@test "tick-read: --thread-id puts the thread id first in each tick_gate_json, so the tick types no argument (example_conf#1683)" {
  all_fresh
  run bash "$SCRIPT" --thread-id "thread:project:abc"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_gate_json.direction | fromjson | .thread_id' <<<"$output")" = "thread:project:abc" ]
  [ "$(jq -r '.tick_gate_json.afk | fromjson | keys_unsorted | first' <<<"$output")" = "thread_id" ]
  [ "$(jq -c '.tick_gate_json.afk | fromjson | del(.thread_id)' <<<"$output")" = "$(jq -c '.tick_gate.afk' <<<"$output")" ]
  [ "$(jq -c '.tick_gate' <<<"$output")" = "$(jq -c '.tick_gate' <<<"$(bash "$SCRIPT")")" ]
}

@test "tick-read: the weekly pair is left out of tick_gate_json when tick_gate leaves it out (example_conf#1683)" {
  rm -f "$DIR/afk.json"
  echo '{"window_used_percent": 10, "weekly_used_percent": 22, "errors": []}' > "$STUB/budget.json"
  read_tick
  [ "$status" -eq 0 ]
  [[ "$(jq -r '.tick_gate_json.afk' <<<"$output")" != *weekly* ]]
}

@test "tick-read: the tick_gate inputs of both roles come from the fresh files" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.tick_gate.direction' <<<"$output")" = '{"directives_version":"7","needs_owner":["deanjstone/argus#12"],"window_used_percent":34,"weekly_used_percent":27,"weekly_resets_at":"2026-11-25T21:00:00+00:00","reserve_percent":5,"errors":[]}' ]
  [ "$(jq -r '.tick_gate.afk | [.directives_version, .slot_cap, (.host_caps | tojson), .reserve_percent, .window_used_percent, (.errors | join("|"))] | join(";")' <<<"$output")" = '7;3;{"hstb":2,"exhosta":1};5;34;window: stale' ]
}

@test "tick-read: a stale direction.json re-runs step 1 once and builds the inputs from it" {
  write_direction "$STALE_ISO"
  write_afk "$FRESH_ISO"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed' <<<"$output")" = true ]
  [ "$(jq -r '.files.direction.fresh' <<<"$output")" = false ]
  [ "$(jq -r '.files.direction.age_seconds' <<<"$output")" = 1800 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner" ]
  [ "$(jq -c '.tick_gate.direction' <<<"$output")" = '{"directives_version":"7","needs_owner":["deanjstone/argus#12"],"window_used_percent":31.5,"weekly_used_percent":22,"weekly_resets_at":"2026-11-25T21:00:00+00:00","reserve_percent":5,"errors":["window: stale"]}' ]
  [ "$(jq -r '.tick_gate.afk | [.slot_cap, .window_used_percent, .weekly_used_percent] | join(";")' <<<"$output")" = "3;31.5;22" ]
}

@test "tick-read: a missing afk.json re-runs step 1" {
  write_direction "$FRESH_ISO"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed, .files.afk.present, .files.afk.fresh' <<<"$output" | paste -sd, -)" = "true,false,false" ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner" ]
}

@test "tick-read: a file with unreadable JSON counts as missing" {
  all_fresh
  echo '{"gathered_at":' > "$DIR/direction.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed, .files.direction.present' <<<"$output" | paste -sd, -)" = "true,false" ]
}

@test "tick-read: the deploy-copy sync runs under the shared flock" {
  rm -f "$DIR/direction.json"
  write_afk "$FRESH_ISO"
  cat > "$STUB/sync.sh" <<'EOF'
#!/usr/bin/env bash
# Holds the lock for the whole call: a second flock -n on the same file must fail.
if flock -n "$TICK_READ_LOCK" true; then echo "lock-not-held" >> "$STUB/calls.log"; else echo "lock-held" >> "$STUB/calls.log"; fi
EOF
  read_tick
  [ "$status" -eq 0 ]
  [ "$(head -n1 "$STUB/calls.log")" = "lock-held" ]
}

@test "tick-read: a failed deploy-copy sync is GATE-STOP, no JSON, exit 1" {
  rm -f "$DIR/afk.json"
  touch "$STUB/sync_fails"
  read_tick
  [ "$status" -eq 1 ]
  [ "$output" = "GATE-STOP: deploy copy update failed" ]
}

@test "tick-read: an unreadable directives record is GATE-STOP even with fresh files" {
  all_fresh
  rm -f "$STUB/directives.json"
  read_tick
  [ "$status" -eq 1 ]
  [ "$output" = "GATE-STOP: directives read from loop-state failed" ]
}

@test "tick-read: a failed needs:owner listing is GATE-STOP" {
  rm -f "$DIR/afk.json"
  touch "$STUB/needs_fails"
  read_tick
  [ "$status" -eq 1 ]
  [ "$output" = "GATE-STOP: needs:owner listing failed" ]
}

@test "tick-read: unreadable budget-signals leaves the window null and says so in errors" {
  rm -f "$DIR/afk.json"
  touch "$STUB/budget_fails"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_gate.direction | [.window_used_percent, (has("weekly_used_percent")), (.errors | join("|"))] | map(tostring) | join(";")' <<<"$output")" = "null;false;budget-signals: no readable output" ]
}

@test "tick-read: the weekly fields go together or not at all" {
  rm -f "$DIR/afk.json"
  echo '{"window_used_percent": 10, "weekly_used_percent": 22, "errors": []}' > "$STUB/budget.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_gate.afk | has("weekly_used_percent"), has("weekly_resets_at")' <<<"$output" | paste -sd, -)" = "false,false" ]
}

@test "tick-read: a live ignore_weekly_budget override drops the weekly pair from both roles, read from fresh files or re-run (example_conf#1573)" {
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner, 21 Nov 2026 07:23 AEDT: ignore the weekly ladder"'
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.tick_gate.direction, .tick_gate.afk | has("weekly_used_percent"), has("weekly_resets_at")] | map(tostring) | join(",")' <<<"$output")" = "false,false,false,false" ]
  [ "$(jq -r '.tick_gate.afk.window_used_percent' <<<"$output")" = 34 ]
  [ "$(jq -r '.tick_gate.afk.errors | map(select(startswith("override: ignore_weekly_budget"))) | length' <<<"$output")" = 1 ]
  rm -f "$DIR/afk.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.tick_gate.direction, .tick_gate.afk | has("weekly_used_percent"), has("weekly_resets_at")] | map(tostring) | join(",")' <<<"$output")" = "false,false,false,false" ]
  [ "$(jq -r '.tick_gate.afk.window_used_percent' <<<"$output")" = 31.5 ]
}

@test "tick-read: an expired ignore_weekly_budget override leaves the weekly pair in place (example_conf#1573)" {
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2026-11-20T00:00:00+11:00"\n    reason: "Owner: old order"'
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_gate.afk | [.weekly_used_percent, .weekly_resets_at] | map(tostring) | join(",")' <<<"$output")" = "27,2026-11-25T21:00:00+00:00" ]
}

@test "tick-read: a live override sets the effective slot_cap and adds an override line to the afk errors" {
  all_fresh
  directives $'version: 8\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\noverrides:\n  - key: max_slots\n    value: 1\n    until: \"2099-01-01T00:00:00+11:00\"\n    reason: "Owner, 21 Nov 2026 07:23 AEDT: one slot"\nrepo_holds: []\ntake_next: []\nordering: []'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slot_cap' <<<"$output")" = 1 ]
  [ "$(jq -c '.host_caps' <<<"$output")" = '{"hstb":2,"exhosta":1}' ]
  [ "$(jq -r '.tick_gate.afk.slot_cap, .tick_gate.afk.directives_version' <<<"$output" | paste -sd, -)" = "1,8" ]
  [ "$(jq -r '.tick_gate.afk.errors[]' <<<"$output" | grep -c '^override: max_slots 1 until 2099-01-01T00:00:00+11:00')" = 1 ]
}

@test "tick-read: host_caps and slot_cap are null when the directives set none" {
  all_fresh
  directives $'version: 9\nrepo_holds: []\ntake_next: []\nordering: []'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.slot_cap, .host_caps] | map(tostring) | join(",")' <<<"$output")" = "null,null" ]
  [ "$(jq -r '.tick_gate.afk | has("slot_cap"), has("host_caps")' <<<"$output" | paste -sd, -)" = "false,false" ]
}

@test "tick-read: budget_exempt_repos and the other limits come from the effective directives" {
  all_fresh
  directives $'version: 10\nmax_slots: 3\nmax_load: 4\nmax_io_pressure: 40\nmax_memory_pressure: 20\nmax_disk_percent: 90\nbudget_exempt_repos: [a/b]\nrepo_holds: [{repo: a/h, reason: held}]\ntake_next: []\nordering: []'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.tick_gate.afk.budget_exempt_repos' <<<"$output")" = '["a/b"]' ]
  [ "$(jq -c '.limits | {max_load, max_io_pressure, max_memory_pressure, max_disk_percent, repo_holds}' <<<"$output")" = '{"max_load":4,"max_io_pressure":40,"max_memory_pressure":20,"max_disk_percent":90,"repo_holds":[{"repo":"a/h","reason":"held"}]}' ]
}

@test "tick-read: a healthy host passes every gate" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.gates | [.ok, .load.verdict, .io.verdict, .memory.verdict, .disk.verdict, .quiet_window.verdict, (.errors | length)] | map(tostring) | join(",")' <<<"$output")" = "true,ok,skipped,ok,skipped,ok,0" ]
  [ "$(jq -r '.gates.load.load5, .gates.load.max_load, .gates.memory.some_avg60, .gates.quiet_window.sydney_time' <<<"$output" | paste -sd, -)" = "0.60,6,2.00,14:00" ]
}

@test "tick-read: load5 at max_load blocks, in the charter's wording" {
  all_fresh
  printf '7.40 7.40 7.40 1/200 123\n' > "$STUB/proc/loadavg"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.load.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "false,blocked,load gate: load5 7.40 >= max_load 6" ]
}

@test "tick-read: io pressure takes over from the load when max_io_pressure is set" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_io_pressure: 40\nrepo_holds: []\ntake_next: []\nordering: []'
  printf '9.00 9.00 9.00 1/200 123\n' > "$STUB/proc/loadavg"
  proc_pressure io "50.00" "47.30"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.io.verdict, .gates.load.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "false,blocked,skipped,io gate: full avg60 47.30 >= max_io_pressure 40" ]
}

@test "tick-read: io pressure below the limit does not gate and the high load is ignored" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_io_pressure: 40\nrepo_holds: []\ntake_next: []\nordering: []'
  printf '9.00 9.00 9.00 1/200 123\n' > "$STUB/proc/loadavg"
  proc_pressure io "50.00" "3.00"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.io.verdict, .gates.load.verdict, (.gates.errors | length)' <<<"$output" | paste -sd, -)" = "true,ok,skipped,0" ]
}

@test "tick-read: a missing io pressure file falls back to load5 and says so" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_io_pressure: 40\nrepo_holds: []\ntake_next: []\nordering: []'
  rm "$STUB/proc/pressure/io"
  printf '4.20 4.20 4.20 1/200 123\n' > "$STUB/proc/loadavg"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.io.verdict, .gates.load.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "true,missing,ok,io gate: /proc/pressure/io missing, falling back to load5 4.20 vs max_load 6" ]
}

@test "tick-read: an unreadable loadavg says so and does not block" {
  all_fresh
  rm "$STUB/proc/loadavg"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.load.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "true,unread,load gate: /proc/loadavg unreadable, not gating" ]
}

@test "tick-read: memory pressure above the limit blocks" {
  all_fresh
  proc_pressure memory "31.20" "0.00"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.memory.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "false,blocked,memory gate: some avg60 31.20 > max_memory_pressure 20" ]
}

@test "tick-read: memory pressure exactly at the limit does not block" {
  all_fresh
  proc_pressure memory "20.00" "0.00"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.memory.verdict' <<<"$output" | paste -sd, -)" = "true,ok" ]
}

@test "tick-read: a missing memory pressure file says so and does not block" {
  all_fresh
  rm "$STUB/proc/pressure/memory"
  read_tick
  [ "$(jq -r '.gates.ok, .gates.memory.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "true,missing,memory gate: /proc/pressure/memory missing, not gating" ]
}

@test "tick-read: disk use above max_disk_percent blocks on exhosta, naming /" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_disk_percent: 90\nrepo_holds: []\ntake_next: []\nordering: []'
  TICK_READ_DISK_USE=92 read_tick
  [ "$(jq -r '.gates.ok, .gates.disk.verdict, .gates.disk.use_percent, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "false,blocked,92,disk gate: / 92% > max_disk_percent 90" ]
}

@test "tick-read: on hstb the disk gate reads C: and names it" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_disk_percent: 90\nrepo_holds: []\ntake_next: []\nordering: []'
  TICK_READ_HOST=hstb TICK_READ_DISK_USE=92 read_tick
  [ "$(jq -r '.host, .gates.disk.path, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "hstb,/mnt/c,disk gate: C: 92% > max_disk_percent 90" ]
}

@test "tick-read: an unreadable disk reading says so and does not block" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nmax_disk_percent: 90\nrepo_holds: []\ntake_next: []\nordering: []'
  TICK_READ_DISK_USE="" read_tick
  [ "$(jq -r '.gates.ok, .gates.disk.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "true,unread,disk gate: df / unreadable, not gating" ]
}

@test "tick-read: the quiet window 00:30-05:00 Sydney blocks, and its edges hold" {
  all_fresh
  TICK_READ_SYDNEY_TIME="02:10" read_tick
  [ "$(jq -r '.gates.ok, .gates.quiet_window.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "false,blocked,load gate: 02:10 AEDT, quiet window 00:30–05:00 (load5 0.60)" ]
  TICK_READ_SYDNEY_TIME="00:29" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict' <<<"$output")" = ok ]
  TICK_READ_SYDNEY_TIME="00:30" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict' <<<"$output")" = blocked ]
  TICK_READ_SYDNEY_TIME="04:59" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict' <<<"$output")" = blocked ]
  TICK_READ_SYDNEY_TIME="05:00" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict' <<<"$output")" = ok ]
}

@test "tick-read: the quiet window is the host's host_gates quiet_window, default 00:30-05:00" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nhost_gates:\n  hstb:\n    quiet_window: "04:00-05:00"\nrepo_holds: []\ntake_next: []\nordering: []'
  TICK_READ_HOST=hstb TICK_READ_SYDNEY_TIME="02:00" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict, .gates.quiet_window.window' <<<"$output" | paste -sd, -)" = "ok,04:00-05:00" ]
  TICK_READ_HOST=hstb TICK_READ_SYDNEY_TIME="04:00" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict, .gates.errors[0]' <<<"$output" | paste -sd, -)" = "blocked,load gate: 04:00 AEDT, quiet window 04:00–05:00 (load5 0.60)" ]
  TICK_READ_HOST=exhosta TICK_READ_SYDNEY_TIME="02:00" read_tick
  [ "$(jq -r '.gates.quiet_window.verdict, .gates.quiet_window.window' <<<"$output" | paste -sd, -)" = "blocked,00:30-05:00" ]
}

@test "tick-read: the gate lines are in the afk errors on a refresh, not doubled on a fresh read" {
  rm -f "$DIR/afk.json"
  printf '7.40 7.40 7.40 1/200 123\n' > "$STUB/proc/loadavg"
  read_tick
  [ "$(jq -r '.tick_gate.afk.errors[]' <<<"$output" | grep -c 'load gate: load5 7.40')" = 1 ]
  write_afk "$FRESH_ISO"
  jq '.errors = ["load gate: load5 7.40 >= max_load 6"]' "$DIR/afk.json" > "$STUB/afk.tmp" && mv "$STUB/afk.tmp" "$DIR/afk.json"
  read_tick
  [ "$(jq -r '.tick_gate.afk.errors[]' <<<"$output" | grep -c 'load gate: load5 7.40')" = 1 ]
}

@test "tick-read: the work order's counts and needs_model reasons are summarised" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.work_order | [.present, .fresh, .needs_model, (.reasons | join("+"))] | map(tostring) | join(",")' <<<"$output")" = "true,true,true,wave_check+awaiting_ci_done" ]
  [ "$(jq -c '.work_order.counts' <<<"$output")" = '{"wave_check":2,"map_close":1,"map_close_held":0,"trunk_health_fail":1,"trunk_health_soft":1,"flags_open":1,"flags_queued":1,"flags_promoted":2,"decision_queue":1,"awaiting_ci_waiting":1,"awaiting_ci_done":1,"approval_cleared":0,"worker_failed":1,"worker_idle":null,"unflagged":1,"unflagged_ahead":1,"stale_flag":1,"settings_drift":1,"ghost_unassigned":1,"hygiene_due":true,"t3_link_problem":null}' ]
  [ "$(jq -r '.work_order.errors[0]' <<<"$output")" = "tick-prep: one" ]
  [ "$(jq -r '.work_order.ahead_no_flag_line' <<<"$output")" = "Ahead of deploy, no flag: a/z@20c97eb (2 ahead)" ]
}

@test "tick-read: ahead_no_flag_line is null with no ahead repo, and the count is 0 (config#2609)" {
  all_fresh
  jq '.unflagged = {"repos": []}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -r '.work_order.ahead_no_flag_line' <<<"$output")" = null ]
  [ "$(jq -r '.work_order.counts.unflagged_ahead' <<<"$output")" = null ]
  jq '.unflagged = {"repos": [], "ahead_no_flag": []}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -r '.work_order.ahead_no_flag_line' <<<"$output")" = null ]
  [ "$(jq -r '.work_order.counts.unflagged_ahead' <<<"$output")" = 0 ]
}

@test "tick-read: a work order with an open worker or card row is never a quiet exit, a handed-over row included (config#2474)" {
  all_fresh
  read_tick
  [ "$(jq -c '.work_order | [.quiet_exit, .open_items]' <<<"$output")" = '[false,["worker_failed a/b#5","awaiting_ci_done a/b#4"]]' ]
  jq '.worker_failed = {checked: 0, failed: []} | .awaiting_ci = {waiting: 0, done: []}
      | .worker_idle = {checked: 2, idle: [
          {issue: "a/b#2467", thread_id: "t1", actionable: "pr_merged", new: false},
          {issue: "a/b#2462", thread_id: "t2", actionable: null, new: false}]}
      | .flags = {open: [{repo: "a/b", sha: "d5b00a5ffff", card_kind: "new", new: true}, {repo: "a/c", sha: "e1e1e1e1", card_kind: "standing", new: false}]}' \
    "$DIR/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.work_order | [.quiet_exit, .open_items]' <<<"$output")" = '[false,["worker_idle a/b#2467 (pr_merged)","worker_idle a/b#2462","flag_new a/b d5b00a5"]]' ]
}

@test "tick-read: a work order with nothing open is a quiet exit, and a missing one says nothing (config#2474)" {
  all_fresh
  jq '.worker_failed = {checked: 0, failed: []} | .awaiting_ci = {waiting: 0, done: []}' "$DIR/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.work_order | [.quiet_exit, .open_items]' <<<"$output")" = '[true,[]]' ]
  rm -f "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.work_order | [.quiet_exit, .open_items]' <<<"$output")" = '[null,null]' ]
}

@test "tick-read: the work order's gh quota is carried, and a skipped step counts null, not 0 (example_conf#1610)" {
  all_fresh
  read_tick
  [ "$(jq -c '.work_order.rate_limit' <<<"$output")" = null ]
  jq '.rate_limit = {"remaining": 120, "limit": 5000, "reset": "2026-11-22T00:37:00Z", "floor": 500, "low": true, "skipped": ["map_close"], "line": "GitHub core quota low: 120 of 5000 left"} | .map_close = {"skipped": "rate_limit"}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.work_order.rate_limit' <<<"$output")" = '{"remaining":120,"limit":5000,"reset":"2026-11-22T00:37:00Z","low":true,"line":"GitHub core quota low: 120 of 5000 left"}' ]
  [ "$(jq -r '.work_order.counts.map_close' <<<"$output")" = null ]
}

@test "tick-read: a link problem in the work order is carried" {
  all_fresh
  jq '.t3_link = {"ok": false, "problem": "expired"}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -r '.work_order.counts.t3_link_problem' <<<"$output")" = expired ]
}

@test "tick-read: a missing work order is reported, not regenerated, and does not refresh step 1" {
  write_direction "$FRESH_ISO"
  write_afk "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed, .files.work_order.present, .files.work_order.fresh, .work_order.present, .work_order.needs_model, .work_order.counts' <<<"$output" | paste -sd, -)" = "false,false,false,false,null,null" ]
  [ ! -s "$STUB/calls.log" ]
}

@test "tick-read: a stale work order is summarised and marked not fresh" {
  write_direction "$FRESH_ISO"
  write_afk "$FRESH_ISO"
  write_order "$STALE_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed, .files.work_order.fresh, .work_order.present, .work_order.fresh, .work_order.needs_model' <<<"$output" | paste -sd, -)" = "false,false,true,false,true" ]
}

@test "tick-read: a work order with a step error carries it and keeps counting what it can" {
  all_fresh
  jq 'del(.wave_check) | .awaiting_ci = {"error": "gh: boom"}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.work_order.counts | [.wave_check, .awaiting_ci_waiting, .awaiting_ci_done, .flags_open] | map(tostring) | join(",")' <<<"$output")" = "null,null,null,1" ]
}

@test "tick-read: the host defaults to exhosta when the machine is called exhosta, else hstb" {
  all_fresh
  cat > "$STUB/hostname" <<'EOF'
#!/usr/bin/env bash
echo HOST-HSTC
EOF
  chmod +x "$STUB/hostname"
  unset TICK_READ_HOST
  PATH="$STUB:$PATH" read_tick
  [ "$(jq -r '.host' <<<"$output")" = hstb ]
  printf '#!/usr/bin/env bash\necho exhosta\n' > "$STUB/hostname"
  PATH="$STUB:$PATH" read_tick
  [ "$(jq -r '.host' <<<"$output")" = exhosta ]
}

# ── example_conf#1569: one tick at a time, and never on a stale work order ──────────────────────────
# tick-read.sh is the tick's first call. It marks the tick started (clears tick-queued and the merged
# wakes, sets tick-running), regenerates a missing or stale work order with tick-prep, and `--end`, the
# last call, clears tick-running and reports the wakes that merged while the tick ran, so the same turn
# runs the checklist again instead of a second run.

# A tick-prep stand-in: writes a fresh work order to --out from the arguments it was given.
prep_stub() {
  cat > "$STUB/tick-prep.py" <<'EOF'
import json, os, sys
args = sys.argv[1:]
with open(os.path.join(os.environ["STUB"], "prep.log"), "a") as log:
    log.write(" ".join(args) + "\n")
if os.path.exists(os.path.join(os.environ["STUB"], "prep_fails")):
    sys.exit("tick-prep: gh exploded")
out = args[args.index("--out") + 1]
json.dump({"version": 1, "gathered_at": "2026-11-20T21:59:00Z", "needs_model": True, "reasons": ["regenerated"],
           "wave_check": {"issues": []}, "map_close": {"candidates": []}, "flags": {"open": [], "promoted": []}, "errors": []}, open(out, "w"))
EOF
  export TICK_READ_TICK_PREP="$STUB/tick-prep.py"
}

@test "tick-read: a stale work order is regenerated with tick-prep, and the output carries the fresh one" {
  write_direction "$FRESH_ISO"; write_afk "$FRESH_ISO"; write_order "$STALE_ISO"
  prep_stub
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.order_regenerated, .files.work_order.fresh, .work_order.reasons[0]' <<<"$output" | paste -sd, -)" = "true,true,regenerated" ]
  [ "$(jq -r .gathered_at "$DIR/work-order.json")" = "2026-11-20T21:59:00Z" ]
  grep -q -- "--state-dir $DIR" "$STUB/prep.log"
  grep -q -- "--host exhosta" "$STUB/prep.log"
  grep -q -- "--directives $STUB/directives.json" "$STUB/prep.log"
}

@test "tick-read: a missing work order is regenerated too" {
  write_direction "$FRESH_ISO"; write_afk "$FRESH_ISO"
  prep_stub
  read_tick
  [ "$(jq -r '.order_regenerated, .work_order.present, .work_order.fresh' <<<"$output" | paste -sd, -)" = "true,true,true" ]
}

@test "tick-read: a fresh work order is left alone" {
  all_fresh
  prep_stub
  read_tick
  [ "$(jq -r '.order_regenerated' <<<"$output")" = false ]
  [ ! -e "$STUB/prep.log" ]
  [ "$(jq -r .gathered_at "$DIR/work-order.json")" = "$FRESH_ISO" ]
}

@test "tick-read: a failing tick-prep leaves the stale order as it was, reported as before, and is no GATE-STOP" {
  write_direction "$FRESH_ISO"; write_afk "$FRESH_ISO"; write_order "$STALE_ISO"
  prep_stub
  touch "$STUB/prep_fails"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.order_regenerated, .files.work_order.fresh, .work_order.present' <<<"$output" | paste -sd, -)" = "false,false,true" ]
  [ "$(jq -r .gathered_at "$DIR/work-order.json")" = "$STALE_ISO" ]
}

@test "tick-read: starting the tick clears tick-queued and the merged wakes and sets tick-running" {
  all_fresh
  date +%s > "$DIR/tick-queued"
  printf '1\n2\n' > "$DIR/tick-wake.merged"
  read_tick
  [ "$status" -eq 0 ]
  [ ! -e "$DIR/tick-queued" ]
  [ ! -e "$DIR/tick-wake.merged" ]
  [ "$(cat "$DIR/tick-running")" -gt 1700000000 ]
}

@test "tick-read: a GATE-STOP still leaves the tick marked started, so wakes merge into it" {
  rm -f "$DIR/direction.json"
  touch "$STUB/sync_fails"
  read_tick
  [ "$status" -eq 1 ]
  [ -s "$DIR/tick-running" ]
}

@test "tick-read --end: clears tick-running and reports no merged wakes when none came" {
  date +%s > "$DIR/tick-running"
  run bash "$SCRIPT" --end
  [ "$status" -eq 0 ]
  [ "$output" = '{"merged_wakes":0,"rerun":false}' ]
  [ ! -e "$DIR/tick-running" ]
}

@test "tick-read --end: wakes that merged during the tick are reported, cleared, and ask for another pass" {
  date +%s > "$DIR/tick-running"
  printf '1\n2\n3\n' > "$DIR/tick-wake.merged"
  run bash "$SCRIPT" --end
  [ "$output" = '{"merged_wakes":3,"rerun":true}' ]
  [ ! -e "$DIR/tick-wake.merged" ]
  [ ! -e "$DIR/tick-running" ]
  run bash "$SCRIPT" --end
  [ "$output" = '{"merged_wakes":0,"rerun":false}' ]
}

@test "tick-read: after --end asks for a rerun, the next read still sees a relay queued during the tick (config#2587)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays | length' <<<"$output")" = 0 ]
  printf '{"at":"2026-12-20T21:44:00Z","text":"relay queued mid-tick"}\n' > "$DIR/owner-relay.queue"
  date +%s > "$DIR/tick-wake.merged"
  run bash "$SCRIPT" --end
  [ "$output" = '{"merged_wakes":1,"rerun":true}' ]
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays[0].text' <<<"$output")" = "relay queued mid-tick" ]
}

@test "tick-read: another argument is a usage error" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 64 ]
}

# ---- owner chat, quiet hours, morning digest and the usage self-heal (example_conf#1622) ----

# at_sydney <ISO UTC>: run the read at that instant (AEDT is UTC+11 in November).
at_sydney() { export TICK_READ_NOW="$1"; all_fresh; read_tick; }

@test "tick-read: owner_thread_id is owner.thread trimmed, null when it is missing or empty (example_conf#1622)" {
  printf '  thread-abc-123 \n\n' > "$DIR/owner.thread"
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = '"thread-abc-123"' ]
  : > "$DIR/owner.thread"
  read_tick
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = null ]
  rm -f "$DIR/owner.thread"
  read_tick
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = null ]
}

@test "tick-read: owner_thread_id is this host's owner_threads entry, and owner.thread is rewritten to it when it differs (example_conf#2631)" {
  printf 'thread-old-chat\n' > "$DIR/owner.thread"
  echo '{"owner_threads": {"hstb": "thread-hstb-chat", "exhosta": "thread-exhosta-chat"}}' > "$STUB/lease.json"
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = '"thread-exhosta-chat"' ]
  [ "$(cat "$DIR/owner.thread")" = thread-exhosta-chat ]
  grep -qx -- '--lease' "$STUB/lease.calls"
}

@test "tick-read: owner.thread is created from owner_threads when it is missing (example_conf#2631)" {
  echo '{"owner_threads": {"exhosta": "thread-exhosta-chat"}}' > "$STUB/lease.json"
  all_fresh
  read_tick
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = '"thread-exhosta-chat"' ]
  [ "$(cat "$DIR/owner.thread")" = thread-exhosta-chat ]
}

@test "tick-read: a host with no owner_threads entry has no owner chat, so owner.thread is emptied and owner_thread_id is null (example_conf#2631)" {
  printf 'thread-old-chat\n' > "$DIR/owner.thread"
  echo '{"owner_threads": {"hstb": "thread-hstb-chat", "exhosta": null}}' > "$STUB/lease.json"
  all_fresh
  read_tick
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = null ]
  [ ! -s "$DIR/owner.thread" ]
}

@test "tick-read: with loop-state unreadable, owner_thread_id stays the owner.thread file's id and the file is left alone (example_conf#2631)" {
  printf 'thread-old-chat\n' > "$DIR/owner.thread"
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.owner_thread_id' <<<"$output")" = '"thread-old-chat"' ]
  [ "$(cat "$DIR/owner.thread")" = thread-old-chat ]
}

@test "tick-read: owner_quiet is true at 23:30 and 03:00 Sydney, false at 12:00, with the 22:00-05:00 default (example_conf#1622)" {
  at_sydney "2026-11-20T12:30:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_quiet' <<<"$output")" = true ]
  at_sydney "2026-11-20T16:00:00Z"
  [ "$(jq -r '.owner_quiet' <<<"$output")" = true ]
  at_sydney "2026-11-20T01:00:00Z"
  [ "$(jq -r '.owner_quiet' <<<"$output")" = false ]
}

@test "tick-read: TICK_READ_OWNER_QUIET_HOURS sets another window (example_conf#1622)" {
  export TICK_READ_OWNER_QUIET_HOURS="11:00-13:00"
  at_sydney "2026-11-20T01:00:00Z"
  [ "$(jq -r '.owner_quiet' <<<"$output")" = true ]
  at_sydney "2026-11-20T12:30:00Z"
  [ "$(jq -r '.owner_quiet' <<<"$output")" = false ]
}

@test "tick-read: the morning digest is due at 05:05 with no marker, and not after --digest-sent (example_conf#1622)" {
  at_sydney "2026-11-20T18:05:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = "false,true" ]
  echo "2026-11-20" > "$DIR/digest.last"
  read_tick
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = true ]
  : > "$STUB/calls.log"
  run bash "$SCRIPT" --digest-sent
  [ "$status" -eq 0 ]
  [ "$output" = '{"digest_sent":"2026-11-21"}' ]
  [ "$(cat "$DIR/digest.last")" = "2026-11-21" ]
  [ ! -s "$STUB/calls.log" ]
  read_tick
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = false ]
}

@test "tick-read: the morning digest is due only inside its window, so a standby failing over at 17:48 sends none (example_conf#1789)" {
  # 2026-11-27 17:48 AEDT = 06:48 UTC, with no digest.last for the day (a standby's state).
  at_sydney "2026-11-27T06:48:00Z"
  [ "$(jq -r '[.owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = "false,false" ]
  # 10:59 AEDT is the last due minute (window 05:00 + 6 h); 11:00 is past it.
  at_sydney "2026-11-26T23:59:00Z"
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = true ]
  at_sydney "2026-11-27T00:00:00Z"
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = false ]
}

@test "tick-read: TICK_READ_DIGEST_WINDOW_HOURS moves the window's end (example_conf#1789)" {
  export TICK_READ_DIGEST_WINDOW_HOURS=12
  at_sydney "2026-11-27T04:00:00Z"
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = true ]
  export TICK_READ_DIGEST_WINDOW_HOURS=1
  at_sydney "2026-11-26T19:10:00Z"
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = false ]
}

@test "tick-read: --digest-sent marks nothing else, not even the tick started (example_conf#1622)" {
  run bash "$SCRIPT" --digest-sent
  [ "$status" -eq 0 ]
  [ ! -e "$DIR/tick-running" ]
}

@test "tick-read: the morning digest is not due during quiet hours (example_conf#1622)" {
  at_sydney "2026-11-20T16:00:00Z"
  [ "$(jq -r '[.owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = "true,false" ]
  at_sydney "2026-11-20T12:30:00Z"
  [ "$(jq -r '.morning_digest_due' <<<"$output")" = false ]
}

UNAUTH='window: usage endpoint unreadable (HTTPError: 401)'

budget_401() {
  echo "{\"window_used_percent\": null, \"errors\": [\"$UNAUTH\"]}" > "$STUB/budget.json"
  echo '{"window_used_percent": 41, "weekly_used_percent": 22, "weekly_resets_at": "2026-11-25T21:00:00+00:00", "errors": []}' > "$STUB/budget_healed.json"
}

@test "tick-read: a 401 from budget-signals runs claude once, re-reads, and reports usage_refreshed true (example_conf#1622)" {
  budget_401
  touch "$STUB/claude_heals"
  mkdir -p "$BUDGET_SIGNALS_STATE_DIR"
  echo '{"retry_until": 9999999999, "failures": 1, "last_error": "HTTPError: 401", "body": {"x": 1}}' > "$BUDGET_SIGNALS_STATE_DIR/usage.json"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner,claude -p reply with ok,budget" ]
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = true ]
  [ "$(jq -r '.tick_gate.direction.window_used_percent' <<<"$output")" = 41 ]
  [ "$(jq -c '.tick_gate.direction.errors' <<<"$output")" = '[]' ]
  [ "$(cat "$DIR/usage-refresh.last")" = "$(date -d "$NOW_ISO" +%s)" ]
  # The refreshed token gets its one re-read: budget-signals' backoff from the 401 is dropped, the rest kept.
  [ "$(jq -c '[has("retry_until"), .failures, .body.x]' "$BUDGET_SIGNALS_STATE_DIR/usage.json")" = '[false,1,1]' ]
}

@test "tick-read: a 401 that survives the refresh reports usage_refreshed false (example_conf#1622)" {
  budget_401
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner,claude -p reply with ok,budget" ]
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = false ]
  jq -e --arg line "$UNAUTH" '.tick_gate.afk.errors | index($line)' <<<"$output"
}

@test "tick-read: a 401 in the fresh files' errors is healed too (example_conf#1622)" {
  all_fresh
  budget_401
  touch "$STUB/claude_heals"
  sed -i "s/\"errors\":\[\"window: stale\"\]/\"errors\":[\"$UNAUTH\"]/" "$DIR/afk.json"
  grep -qF "$UNAUTH" "$DIR/afk.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "claude -p reply with ok,budget" ]
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = true ]
}

@test "tick-read: the self-heal is skipped inside the hour after the last one (example_conf#1622)" {
  budget_401
  write_order "$FRESH_ISO"
  echo "$(( $(date -d "$NOW_ISO" +%s) - 600 ))" > "$DIR/usage-refresh.last"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner" ]
  [ "$(jq -c '.usage_refreshed' <<<"$output")" = null ]
  echo "$(( $(date -d "$NOW_ISO" +%s) - 3700 ))" > "$DIR/usage-refresh.last"
  : > "$STUB/calls.log"
  read_tick
  grep -qF "claude -p" "$STUB/calls.log"
}

@test "tick-read: no 401, no self-heal (example_conf#1622)" {
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed' <<<"$output")" = true ]
  ! grep -qF "claude" "$STUB/calls.log"
  [ "$(jq -c '.usage_refreshed' <<<"$output")" = null ]
  [ ! -e "$DIR/usage-refresh.last" ]
}

@test "tick-read: a claude that fails is an errors line, not a stop (example_conf#1622)" {
  budget_401
  touch "$STUB/claude_fails"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = false ]
  jq -e '.tick_gate.afk.errors | map(select(startswith("usage-refresh: claude -p failed (exit 3)"))) | length == 1' <<<"$output"
  jq -e '.tick_gate.direction.errors | map(select(startswith("usage-refresh:"))) | length == 1' <<<"$output"
  [ -s "$DIR/usage-refresh.last" ]
}

@test "tick-read: a missing claude is an errors line, not a stop (example_conf#1622)" {
  budget_401
  export TICK_READ_CLAUDE_BIN="$STUB/no-such-claude"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = false ]
  jq -e '.tick_gate.afk.errors | map(select(startswith("usage-refresh: "))) | length == 1' <<<"$output"
}

@test "tick-read: an OAuth token past its expiry is healed like a 401 (example_conf#1622)" {
  echo '{"errors": ["window: OAuth token expired at 2026-11-20T21:00:00Z; a Claude Code session on this host refreshes it"]}' > "$STUB/budget.json"
  write_order "$FRESH_ISO"
  read_tick
  [ "$status" -eq 0 ]
  grep -qF "claude -p" "$STUB/calls.log"
  [ "$(jq -r '.usage_refreshed' <<<"$output")" = false ]
}

# ---- the pace-gated third slot (example_conf#1679) ----
# pace_slot_bonus raises the cap the tick sends while the week's pace is below `below_pace`. The tick used to
# rest this on an `ordering` line, passed slot_cap 2 for 12 hours at pace 0.11 and left a slot empty.

BONUS=$'pace_slot_bonus:\n  below_pace: 1\n  total_cap: 3'

@test "tick-read: pace below below_pace raises slot_cap to total_cap in the output and in the afk tick_gate (example_conf#1679)" {
  directives $'version: 7\nmax_slots: 2\n'"$BONUS"
  all_fresh   # the files carry weekly_pace 0.93
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slot_cap' <<<"$output")" = 3 ]
  [ "$(jq -r '.tick_gate.afk.slot_cap' <<<"$output")" = 3 ]
  [ "$(jq -c '.slot_cap_bonus' <<<"$output")" = '{"applied":true,"weekly_pace":0.93,"below_pace":1,"total_cap":3,"max_slots":2,"suspended_by_override":false}' ]
}

@test "tick-read: the pace of a step-1 re-run (budget-signals) gates the bonus too, at pace 0.11 (example_conf#1679)" {
  directives $'version: 7\nmax_slots: 2\n'"$BONUS"
  echo '{"window_used_percent": 31.5, "weekly_used_percent": 22, "weekly_resets_at": "2026-11-25T21:00:00+00:00", "weekly_pace": 0.11, "errors": []}' > "$STUB/budget.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.refreshed' <<<"$output")" = true ]
  [ "$(jq -r '.tick_gate.afk.slot_cap' <<<"$output")" = 3 ]
  [ "$(jq -r '.slot_cap_bonus.weekly_pace' <<<"$output")" = 0.11 ]
}

@test "tick-read: pace at or above below_pace, or no pace, leaves slot_cap at max_slots (example_conf#1679)" {
  directives $'version: 7\nmax_slots: 2\n'"$BONUS"
  all_fresh
  sed -i 's/"weekly_pace":0.93/"weekly_pace":1.0/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.slot_cap' <<<"$output")" = 2 ]
  [ "$(jq -r '.slot_cap_bonus.applied' <<<"$output")" = false ]
  sed -i 's/"weekly_pace":1.0,//g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.slot_cap' <<<"$output")" = 2 ]
  [ "$(jq -c '.slot_cap_bonus.weekly_pace' <<<"$output")" = null ]
}

@test "tick-read: no pace_slot_bonus directive means no bonus and a null slot_cap_bonus (example_conf#1679)" {
  all_fresh
  read_tick
  [ "$(jq -r '.slot_cap' <<<"$output")" = 3 ]
  [ "$(jq -c '.slot_cap_bonus' <<<"$output")" = null ]
}

@test "tick-read: a live max_slots override suspends the bonus (example_conf#1679)" {
  directives $'version: 7\nmax_slots: 3\n'"$BONUS"$'\noverrides:\n  - key: max_slots\n    value: 1\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: one slot"'
  all_fresh
  read_tick
  [ "$(jq -r '.slot_cap' <<<"$output")" = 1 ]
  [ "$(jq -c '.slot_cap_bonus | [.applied, .suspended_by_override]' <<<"$output")" = '[false,true]' ]
}

@test "tick-read: an ignore_weekly_budget override leaves no pace, so no bonus (example_conf#1679)" {
  directives $'version: 7\nmax_slots: 2\n'"$BONUS"$'\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: ignore"'
  all_fresh
  read_tick
  [ "$(jq -r '.slot_cap' <<<"$output")" = 2 ]
  [ "$(jq -r '.slot_cap_bonus.applied' <<<"$output")" = false ]
}

# ---- exhosta's gates read by the HSTB tick itself (example_conf#1679) ----

stub_ssh() {  # stub_ssh <exit code> <stdout>
  cat > "$STUB/ssh" <<EOF
#!/usr/bin/env bash
echo "ssh \$*" >> "\$STUB/calls.log"
printf '%s' '$2'
exit $1
EOF
  chmod +x "$STUB/ssh"
  export TICK_READ_SSH="$STUB/ssh"
}

EXHOSTA_OK='{"host":"exhosta","slot_cap":3,"host_caps":null,"gates":{"ok":true,"errors":[]}}'

@test "tick-read: on HSTB it reads exhosta's gates over ssh with --gates, so the tick need not (example_conf#1679)" {
  export TICK_READ_HOST=hstb
  all_fresh
  stub_ssh 0 "$EXHOSTA_OK"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.exhosta | [.read, .start_ok, .errors]' <<<"$output")" = '[true,true,[]]' ]
  grep -q 'ssh .* exhosta bash ~/repos/config/scripts/tick-read.sh --gates' "$STUB/calls.log"
}

@test "tick-read: a blocked exhosta gate gives start_ok false and its lines, prefixed (example_conf#1679)" {
  export TICK_READ_HOST=hstb
  all_fresh
  stub_ssh 0 '{"host":"exhosta","gates":{"ok":false,"errors":["memory gate: some avg60 31 > max_memory_pressure 20"]}}'
  read_tick
  [ "$(jq -c '.exhosta | [.read, .start_ok, .errors]' <<<"$output")" = '[true,false,["exhosta gates: memory gate: some avg60 31 > max_memory_pressure 20"]]' ]
}

@test "tick-read: a failed ssh read blocks only the exhosta start and says so (example_conf#1679)" {
  export TICK_READ_HOST=hstb
  all_fresh
  stub_ssh 255 ''
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.exhosta | [.read, .start_ok, .gates]' <<<"$output")" = '[false,false,null]' ]
  [[ "$(jq -r '.exhosta.errors[0]' <<<"$output")" == "exhosta gates: ssh read failed"*"no exhosta start" ]]
  [ "$(jq -r '.gates.ok' <<<"$output")" = true ]
}

@test "tick-read: a exhosta deploy copy that predates --gates (exit 64) is named, not a silent skip (example_conf#1679)" {
  export TICK_READ_HOST=hstb
  all_fresh
  stub_ssh 64 ''
  read_tick
  [[ "$(jq -r '.exhosta.errors[0]' <<<"$output")" == *"predates --gates"* ]]
  [ "$(jq -r '.exhosta.start_ok' <<<"$output")" = false ]
}

@test "tick-read: on exhosta the exhosta key is null and no ssh runs (example_conf#1679)" {
  all_fresh
  stub_ssh 0 "$EXHOSTA_OK"
  read_tick
  [ "$(jq -c '.exhosta' <<<"$output")" = null ]
  ! grep -q '^ssh' "$STUB/calls.log"
}

@test "tick-read --gates: prints this host's gates only and marks no tick, syncs nothing, reads no budget (example_conf#1679)" {
  printf 'x\n' > "$DIR/tick-queued"
  run bash "$SCRIPT" --gates
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output")" -eq 1 ]
  [ "$(jq -r 'keys_unsorted | join(",")' <<<"$output")" = "host,read_at,slot_cap,host_caps,gates" ]
  [ "$(jq -r '.gates.ok' <<<"$output")" = true ]
  [ ! -e "$DIR/tick-running" ]
  [ -e "$DIR/tick-queued" ]
  [ ! -s "$STUB/calls.log" ]
}

@test "tick-read --gates: a blocked host reports gates.ok false with its lines (example_conf#1679)" {
  proc_pressure memory "45.00" "0.00"
  run bash "$SCRIPT" --gates
  [ "$status" -eq 0 ]
  [ "$(jq -r '.gates.ok' <<<"$output")" = false ]
  [[ "$(jq -r '.gates.errors[0]' <<<"$output")" == "memory gate:"* ]]
}

# ---- start_order (example_conf#1681): resumes of ready and CI-finished slots come before any new launch ----

@test "tick-read: start_order lists the ready slots first, then the finished awaiting-CI slots, and holds new launches until they are done (example_conf#1681)" {
  all_fresh
  printf '%s' '{"slots":[{"issue":"acme-org/exhosta#505","thread_id":"thr-505","state":"ready","host":"exhosta","note":"checks green"},{"issue":"deanjstone/argus#75","thread_id":"thr-75","state":"ready","host":"hstb","note":"owner answered: c"}]}' > "$STUB/slots-ready.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.start_order | [.read, .new_launches] | map(tostring) | join(",")' <<<"$output")" = "true,after_entries" ]
  [ "$(jq -c '[.start_order.entries[] | [.kind, .issue]]' <<<"$output")" = '[["ready","acme-org/exhosta#505"],["ready","deanjstone/argus#75"],["ci_done","a/b#4"]]' ]
  [ "$(jq -r '.start_order.entries | map(.step) | join(",")' <<<"$output")" = "1,2,3" ]
  [ "$(jq -r '.start_order.entries[0] | [.thread_id, .host, .note] | join("|")' <<<"$output")" = "thr-505|exhosta|checks green" ]
  [ "$(jq -r '.start_order.entries[2].result' <<<"$output")" = green ]
}

@test "tick-read: a ready slot that came from CI, an approval or a dead worker keeps its thread; the others get a new worker (example_conf#1681)" {
  all_fresh
  printf '%s' '{"slots":[{"issue":"a/b#1","thread_id":"t1","state":"ready","host":"hstb","note":"checks red: Lint"},{"issue":"a/b#2","thread_id":"t2","state":"ready","host":"hstb","note":"approval cleared"},{"issue":"a/b#3","thread_id":"t3","state":"ready","host":"hstb","note":"worker died: thread t3 on hstb, oom"},{"issue":"a/b#6","thread_id":"t6","state":"ready","host":"hstb","note":"owner answered: c"}]}' > "$STUB/slots-ready.json"
  read_tick
  [ "$(jq -r '.start_order.entries[0:4] | map(.same_thread) | map(tostring) | join(",")' <<<"$output")" = "true,true,true,false" ]
}

@test "tick-read: with nothing ready and nothing finished, start_order is empty and new launches are open (example_conf#1681)" {
  all_fresh
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.start_order' <<<"$output")" = '{"read":true,"entries":[],"new_launches":"open","errors":[]}' ]
}

@test "tick-read: a finished CI slot whose wake is spent is still listed, with its failing jobs (example_conf#1681)" {
  all_fresh
  jq '.awaiting_ci.done[0].new = false | .awaiting_ci.done[0].failing = [{"name":"Lint","url":"u"}] | .awaiting_ci.done[0].result = "red"' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -r '.start_order.entries[0] | [.kind, .result, .failing[0].name] | join(",")' <<<"$output")" = "ci_done,red,Lint" ]
}

@test "tick-read: a stale work order leaves the CI list unread and says so, ready slots are still listed (example_conf#1681)" {
  write_direction "$FRESH_ISO"
  write_afk "$FRESH_ISO"
  write_order "$STALE_ISO"
  printf '%s' '{"slots":[{"issue":"a/b#1","thread_id":"t1","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.start_order.entries | map(.kind) | join(",")' <<<"$output")" = ready ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = after_entries ]
  jq -e '.start_order.errors | any(test("awaiting_ci"))' <<<"$output"
}

@test "tick-read: an unreadable ready list is an error line and nothing else (example_conf#1681)" {
  all_fresh
  touch "$STUB/slots_fail"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.start_order.read' <<<"$output")" = false ]
  jq -e '.start_order.errors | any(test("ready slots"))' <<<"$output"
  [ "$(jq -r '.start_order.entries | map(.kind) | join(",")' <<<"$output")" = ci_done ]
}

@test "tick-read --gates reads no slots (example_conf#1681)" {
  all_fresh
  run bash "$SCRIPT" --gates
  [ "$status" -eq 0 ]
  [ ! -s "$STUB/slots.log" ]
}

# ---- priority start order (config#2462): resumes and new launches follow the directives' priority class ----

@test "tick-read: priority_exempt prints the live issues applied from priority.issues, ignoring an expired until (config#2616)" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []\npriority:\n  labels:\n    - efficiency:orchestrator\n  issues:\n    - deanjstone/ex_mem_svc#198\n    - {issue: acme-org/config#2611, until: "2026-11-21T12:00:00+11:00"}\n    - {issue: deanjstone/agent-guardrails#8, until: "2026-11-20T01:00:00+11:00"}\n  paused: true'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.priority_exempt' <<<"$output")" = '["deanjstone/ex_mem_svc#198","acme-org/config#2611"]' ]
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []'
  all_fresh
  read_tick
  [ "$(jq -c '.priority_exempt' <<<"$output")" = '[]' ]
}

@test "tick-read: start_order orders priority entries first, marks every entry priority, and holds new launches to priority (config#2462)" {
  all_fresh
  priority_directives
  printf '%s' '{"slots":[{"issue":"deanjstone/argus#259","thread_id":"t-259","state":"ready","host":"hstb","note":"checks green"},{"issue":"acme-org/tracker#67","thread_id":"t-67","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  printf '%s' '{"paused":false,"waiting":false,"priority":{"acme-org/tracker#67":true,"deanjstone/argus#259":false}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | [.kind, .issue, .priority, .paused]]' <<<"$output")" = '[["ready","acme-org/tracker#67",true,false],["ready","deanjstone/argus#259",false,false],["ci_done","a/b#4",false,false]]' ]
  [ "$(jq -r '.start_order.entries | map(.step) | join(",")' <<<"$output")" = "1,2,3" ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = priority ]
  grep -q 'acme-org/tracker#67' "$STUB/priority.log"
}

@test "tick-read: 10:39 AEDT replay: non-priority ready chores moved to a paid provider are marked priority false and new launches are priority only (config#2462)" {
  all_fresh
  priority_directives
  printf '%s' '{"slots":[{"issue":"deanjstone/argus#259","thread_id":"t-259","state":"ready","host":"hstb","note":"checks red: Lint"},{"issue":"acme-org/argus#291","thread_id":"t-291","state":"ready","host":"hstb","note":"checks red: Lint"}]}' > "$STUB/slots-ready.json"
  printf '%s' '{"paused":false,"waiting":true,"priority":{"deanjstone/argus#259":false,"acme-org/argus#291":false}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | select(.kind == "ready") | [.issue, .priority, .paused]]' <<<"$output")" = '[["deanjstone/argus#259",false,false],["acme-org/argus#291",false,false]]' ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = priority ]
  [ "$(jq -c '.start_order.errors' <<<"$output")" = '[]' ]
}

@test "tick-read: 10:55 AEDT replay: a ready chore is non-priority while priority work waits, so priority work is started first (config#2462)" {
  all_fresh
  priority_directives
  printf '%s' '{"slots":[{"issue":"acme-org/config#1406","thread_id":"t-1406","state":"ready","host":"hstb","note":"checks green"},{"issue":"acme-org/tracker#67","thread_id":"t-67","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  printf '%s' '{"paused":false,"waiting":true,"priority":{"acme-org/config#1406":false,"acme-org/tracker#67":true}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | select(.kind == "ready") | [.step, .issue, .priority]]' <<<"$output")" = '[[1,"acme-org/tracker#67",true],[2,"acme-org/config#1406",false]]' ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = priority ]
}

@test "tick-read: 11:18 AEDT replay: with no entries and priority work waiting, new launches are priority only (config#2462)" {
  all_fresh
  priority_directives
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"paused":false,"waiting":true,"priority":{}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.start_order | [(.entries | length), .new_launches] | map(tostring) | join(",")' <<<"$output")" = "0,priority" ]
  [ "$(jq -c '.start_order.errors' <<<"$output")" = '[]' ]
}

@test "tick-read: nothing to resume and off-priority work paused reads the priority class with no refs and no error (config#2480)" {
  all_fresh
  paused_priority_directives
  jq '.awaiting_ci = {"waiting":0,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"paused":true,"waiting":false,"priority":{}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.start_order | [(.entries | length), .new_launches] | map(tostring) | join(",")' <<<"$output")" = "0,priority" ]
  [ "$(jq -c '.start_order.errors' <<<"$output")" = '[]' ]
}

@test "tick-read: when off-priority work is paused, non-priority entries are listed as paused, not as work to start (config#2462)" {
  all_fresh
  paused_priority_directives
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"slots":[{"issue":"acme-org/config#1406","thread_id":"t-1406","state":"ready","host":"hstb","note":"checks green"},{"issue":"acme-org/tracker#67","thread_id":"t-67","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  printf '%s' '{"paused":true,"waiting":false,"priority":{"acme-org/config#1406":false,"acme-org/tracker#67":true}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | [.step, .issue, .priority, .paused]]' <<<"$output")" = '[[1,"acme-org/tracker#67",true,false],[2,"acme-org/config#1406",false,true]]' ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = priority ]
}

@test "tick-read: a priority reader failure is an error line and leaves entries non-priority (config#2462)" {
  all_fresh
  priority_directives
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"slots":[{"issue":"deanjstone/argus#259","thread_id":"t-259","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  touch "$STUB/priority_fail"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | [.issue, .priority, .paused]]' <<<"$output")" = '[["deanjstone/argus#259",false,false]]' ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = after_entries ]
  jq -e '.start_order.errors | any(test("priority"))' <<<"$output"
}

@test "tick-read: with no priority directive, start_order keeps today's order and calls no priority reader (config#2462)" {
  all_fresh
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"slots":[{"issue":"a/b#1","thread_id":"t1","state":"ready","host":"hstb","note":"checks green"},{"issue":"a/b#2","thread_id":"t2","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.start_order.entries[] | [.issue, .priority, .paused]]' <<<"$output")" = '[["a/b#1",false,false],["a/b#2",false,false]]' ]
  [ "$(jq -r '.start_order.new_launches' <<<"$output")" = after_entries ]
  [ ! -e "$STUB/priority.log" ]
}

# ---- launch_blockers (config#2614): per-provider launch verdict, code-derived reasons, code-built errors ----

@test "tick-read: gate_only blocks Claude with its budget-rung reason and allows every other provider (config#2614)" {
  all_fresh
  echo '{"role":"afk","pressure":{"budget_rung":"gate_only"}}' > "$STUB/status.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers.claude.status' <<<"$output")" = blocked ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason' <<<"$output")" = "budget rung gate_only" ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason_code' <<<"$output")" = budget_rung ]
  [ "$(jq -r '.launch_blockers.providers.claude.summary' <<<"$output")" = "blocked (budget rung gate_only)" ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | select(.key != "claude") | .value.status] | unique | join(",")' <<<"$output")" = allowed ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | select(.key != "claude") | .value.summary' <<<"$output" | sort -u)" = allowed ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = true ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '[]' ]
  jq -e '.launch_blockers.errors | any(test("claude blocked \\(budget rung gate_only\\)"))' <<<"$output"
  run bash "$REPO_ROOT/scripts/tick-launch-errors.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[] | select(test("budget rung gate_only")) | length > 0' <<<"$output")" = true ]
  [ "$(jq -r '[.[] | select(test("gate_only"))] | length' <<<"$output")" -eq 1 ]
}

@test "tick-read: priority pause with no takeable priority row blocks every provider and notes that none can start (config#2614, config#2625)" {
  all_fresh
  paused_priority_directives
  printf '%s' '{"paused":true,"waiting":false,"priority":{}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.status' <<<"$output" | sort -u)" = blocked ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason' <<<"$output" | sort -u)" = "priority pause" ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.summary' <<<"$output" | sort -u)" = "blocked (priority pause)" ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason_code' <<<"$output" | sort -u)" = priority_pause ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = false ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["priority_pause"]' ]
  jq -e '.launch_blockers.notes | any(test("non-priority queue"))' <<<"$output"
  jq -e '.launch_blockers.notes | any(test("priority pause: no takeable priority row"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("priority pause: no takeable priority row"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("non-priority queue"))' <<<"$output"
  ! jq -e '.launch_blockers.errors | any(test("gate_only"))' <<<"$output"
  run bash "$REPO_ROOT/scripts/tick-launch-errors.sh"
  [ "$status" -eq 0 ]
  jq -e 'any(test("priority pause: no takeable priority row"))' <<<"$output"
  jq -e 'any(test("non-priority queue"))' <<<"$output"
  ! jq -e 'any(test("gate_only"))' <<<"$output"
}

@test "tick-read: priority pause with no takeable priority row and free slots lists finished maps blocking priority work and why they are held (config#2728)" {
  all_fresh
  paused_priority_directives
  jq '.map_close = {"candidates":[],"held":[{"ref":"acme-org/config#2672","open":["deanjstone/example_memory#610"]}],"truncated":0}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"paused":true,"waiting":false,"waiting_count":0,"priority":{},"finished_maps":["acme-org/config#2672"]}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  jq -e '.launch_blockers.notes | any(test("priority pause: no takeable priority row"))' <<<"$output"
  jq -e '.launch_blockers.notes | any(test("finished map\\(s\\) blocking priority work: acme-org/config#2672 \\(held: open deanjstone/example_memory#610\\)"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("finished map\\(s\\) blocking priority work: acme-org/config#2672"))' <<<"$output"
}

@test "tick-read: priority pause with takeable priority rows allows providers for priority work and notes the count (config#2625)" {
  all_fresh
  paused_priority_directives
  printf '%s' '{"paused":true,"waiting":true,"waiting_count":3,"priority":{}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.status' <<<"$output" | sort -u)" = allowed ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.summary' <<<"$output" | sort -u)" = allowed ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = true ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '[]' ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | .value.reason_code // "" | select(. == "priority_pause")] | length' <<<"$output")" -eq 0 ]
  jq -e '.launch_blockers.notes | any(test("non-priority queue paused"))' <<<"$output"
  jq -e '.launch_blockers.notes | any(test("priority pause: 3 takeable priority row\\(s\\) can start"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("priority pause: 3 takeable priority row\\(s\\) can start"))' <<<"$output"
  ! jq -e '.launch_blockers.errors | any(test("priority pause: no takeable priority row"))' <<<"$output"
  ! jq -e '.launch_blockers.errors | any(test("blocked .*priority pause"))' <<<"$output"
  run bash "$REPO_ROOT/scripts/tick-launch-errors.sh"
  [ "$status" -eq 0 ]
  jq -e 'any(test("priority pause: 3 takeable priority row\\(s\\) can start"))' <<<"$output"
  ! jq -e 'any(test("blocked .*priority pause"))' <<<"$output"
}

@test "tick-read: priority pause with a priority entry and no waiting priority row allows providers (config#2625)" {
  all_fresh
  paused_priority_directives
  jq '.awaiting_ci = {"waiting":1,"done":[]}' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  printf '%s' '{"slots":[{"issue":"acme-org/tracker#67","thread_id":"t-67","state":"ready","host":"hstb","note":"checks green"}]}' > "$STUB/slots-ready.json"
  printf '%s' '{"paused":true,"waiting":false,"waiting_count":0,"priority":{"acme-org/tracker#67":true}}' > "$STUB/priority.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.status' <<<"$output" | sort -u)" = allowed ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = true ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '[]' ]
  jq -e '.launch_blockers.notes | any(test("priority pause: 1 takeable priority row\\(s\\) can start"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("priority pause: 1 takeable priority row\\(s\\) can start"))' <<<"$output"
}

@test "tick-read: real provider blocks keep their own codes while a priority pause has takeable priority rows (config#2625)" {
  all_fresh
  paused_priority_directives
  printf '%s' '{"paused":true,"waiting":true,"waiting_count":4,"priority":{}}' > "$STUB/priority.json"
  echo '{"role":"afk","pressure":{"budget_rung":"gate_only","providers":{"claude":{"in_routing":false,"out_reason":"full_stop","rung":"gate_only","line":"gate_only"},"codex":{"in_routing":false,"out_reason":"retry_after","out_until":"2027-01-04T22:57:00.000Z"},"opencode":{"in_routing":true}}}}' > "$STUB/status.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason' <<<"$output")" = "budget rung gate_only" ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason_code' <<<"$output")" = budget_rung ]
  [ "$(jq -r '.launch_blockers.providers.codex.reason' <<<"$output")" = "provider out (retry_after until 2027-01-04T22:57:00.000Z)" ]
  [ "$(jq -r '.launch_blockers.providers.codex.reason_code' <<<"$output")" = provider_out ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | select(.key != "claude" and .key != "codex") | .value.status] | unique | join(",")' <<<"$output")" = allowed ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = true ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '[]' ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | .value.reason_code // "" | select(. == "priority_pause")] | length' <<<"$output")" -eq 0 ]
  jq -e '.launch_blockers.errors | any(test("claude blocked \\(budget rung gate_only\\)"))' <<<"$output"
  jq -e '.launch_blockers.errors | any(test("codex blocked \\(provider out \\(retry_after"))' <<<"$output"
  ! jq -e '.launch_blockers.errors | any(test("blocked .*priority pause"))' <<<"$output"
}

@test "tick-read: slot cap and host gate holds keep their own codes while a priority pause has takeable priority rows (config#2625)" {
  all_fresh
  paused_priority_directives
  printf '%s' '{"paused":true,"waiting":true,"waiting_count":2,"priority":{}}' > "$STUB/priority.json"
  printf '%s' '{"slots":[{"issue":"a/b#1","thread_id":"t1","state":"running","host":"hstb","budget_exempt":false,"holds_place":false},{"issue":"a/b#2","thread_id":"t2","state":"running","host":"hstb","budget_exempt":false,"holds_place":false},{"issue":"a/b#3","thread_id":"t3","state":"running","host":"hstb","budget_exempt":false,"holds_place":false}]}' > "$STUB/slots-all.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason_code' <<<"$output" | sort -u)" = slot_cap ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["slot_cap"]' ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = false ]
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nmax_load: 0.1\nrepo_holds: []\ntake_next: []\nordering: []\npriority:\n  maps:\n    - acme-org/tracker#1\n  labels:\n    - efficiency:orchestrator\n  paused: true'
  rm -f "$STUB/slots-all.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.gates.load.verdict' <<<"$output")" = blocked ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason_code' <<<"$output" | sort -u)" = hold ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["hold"]' ]
}

@test "tick-read: today's state fixture (rung gate_only and priority pause, no takeable priority row) blames priority pause for every non-Claude provider and never prints gate_only there (config#2614, config#2625)" {
  all_fresh
  paused_priority_directives
  printf '%s' '{"paused":true,"waiting":false,"priority":{}}' > "$STUB/priority.json"
  echo '{"role":"afk","pressure":{"budget_rung":"gate_only","providers":{"claude":{"in_routing":false,"out_reason":"full_stop","rung":"gate_only","line":"gate_only"},"codex":{"in_routing":true,"rung":"normal"},"opencode":{"in_routing":true}}}}' > "$STUB/status.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers.codex.reason' <<<"$output")" = "priority pause" ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason' <<<"$output")" = "priority pause; budget rung gate_only" ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | select(.key != "claude") | .value.reason_code] | unique | join(",")' <<<"$output")" = priority_pause ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = false ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["priority_pause"]' ]
  [ "$(jq -r '[.launch_blockers.providers | to_entries[] | select(.key != "claude") | .value.reason] | map(select(test("gate_only"))) | length' <<<"$output")" -eq 0 ]
  run bash "$REPO_ROOT/scripts/tick-launch-errors.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.[] | select(test("^(launch: )?(codex|antigravity|opencode|claude-api|vercel) blocked")) | select(test("gate_only"))] | length' <<<"$output")" -eq 0 ]
  jq -e 'any(test("priority pause"))' <<<"$output"
}

@test "tick-read: a full slot cap blocks every provider with its own slot_cap reason code (config#2614)" {
  all_fresh
  printf '%s' '{"slots":[{"issue":"a/b#1","thread_id":"t1","state":"running","host":"hstb","budget_exempt":false,"holds_place":false},{"issue":"a/b#2","thread_id":"t2","state":"running","host":"hstb","budget_exempt":false,"holds_place":false},{"issue":"a/b#3","thread_id":"t3","state":"running","host":"hstb","budget_exempt":false,"holds_place":false}]}' > "$STUB/slots-all.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.status' <<<"$output" | sort -u)" = blocked ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason_code' <<<"$output" | sort -u)" = slot_cap ]
  [ "$(jq -r '.launch_blockers.providers.claude.reason' <<<"$output")" = "slot cap reached (3/3)" ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = false ]
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["slot_cap"]' ]
  jq -e '.launch_blockers.errors | any(test("slot cap reached"))' <<<"$output"
}

@test "tick-read: a host gate hold blocks every provider with its own hold reason code (config#2614)" {
  all_fresh
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nmax_load: 0.1\nrepo_holds: []\ntake_next: []\nordering: []'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.gates.load.verdict' <<<"$output")" = blocked ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.status' <<<"$output" | sort -u)" = blocked ]
  [ "$(jq -r '.launch_blockers.providers | to_entries[] | .value.reason_code' <<<"$output" | sort -u)" = hold ]
  jq -e '.launch_blockers.providers.claude.reason | test("load gate")' <<<"$output"
  [ "$(jq -c '.launch_blockers.blocking_reasons' <<<"$output")" = '["hold"]' ]
  jq -e '.launch_blockers.errors | any(test("load gate"))' <<<"$output"
}

@test "tick-read: a provider over its headroom line is blocked with the headroom reason while the others stay allowed (config#2614)" {
  all_fresh
  echo '{"role":"afk","pressure":{"budget_rung":"normal","providers":{"claude":{"in_routing":true,"rung":"normal"},"codex":{"in_routing":true,"rung":"normal"},"antigravity":{"in_routing":false,"out_reason":"headroom","rung":"no_new_slots","line":"no_new_slots"},"opencode":{"in_routing":true}}}}' > "$STUB/status.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.launch_blockers.providers.antigravity.status' <<<"$output")" = blocked ]
  [ "$(jq -r '.launch_blockers.providers.antigravity.reason' <<<"$output")" = "headroom line no_new_slots" ]
  [ "$(jq -r '.launch_blockers.providers.antigravity.reason_code' <<<"$output")" = headroom ]
  [ "$(jq -r '.launch_blockers.providers.claude.status' <<<"$output")" = allowed ]
  [ "$(jq -r '.launch_blockers.can_start_any' <<<"$output")" = true ]
  jq -e '.launch_blockers.errors | any(test("headroom line no_new_slots"))' <<<"$output"
}

# example_conf#1682: owner relays arrive as a webhook POST plus a line in <dir>/owner-relay.queue
# (hooks/tick-webhook-post.sh --relay), so the tick runs in a fresh session. tick-read hands the
# queued texts to the tick and moves the file aside.

@test "tick-read: owner_relays lists the queued relays, oldest first, and moves the queue aside" {
  all_fresh
  printf '%s\n' '{"at":"2026-11-20T21:58:00Z","text":"directives: x"}' '{"at":"2026-11-20T21:59:00Z","text":"handover give"}' > "$DIR/owner-relay.queue"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays | map(.text) | @csv' <<<"$output")" = '"directives: x","handover give"' ]
  [ "$(jq -r '.owner_relays[0].at' <<<"$output")" = "2026-11-20T21:58:00Z" ]
  [ ! -e "$DIR/owner-relay.queue" ]
  [ "$(wc -l < "$DIR/owner-relay.handled")" -eq 2 ]
}

@test "tick-read: owner_relays is an empty list when nothing is queued" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c .owner_relays <<<"$output")" = "[]" ]
}

@test "tick-read: a malformed queue line is skipped, not fatal" {
  all_fresh
  printf '%s\n' 'not json' '{"at":"2026-11-20T21:59:00Z","text":"ok"}' > "$DIR/owner-relay.queue"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays | map(.text) | @csv' <<<"$output")" = '"ok"' ]
}

@test "tick-read --gates leaves the relay queue alone" {
  all_fresh
  printf '%s\n' '{"at":"2026-11-20T21:59:00Z","text":"keep"}' > "$DIR/owner-relay.queue"
  run bash "$SCRIPT" --gates
  [ -e "$DIR/owner-relay.queue" ]
}

@test "tick-read: budget_rung is the rung the week's headroom puts the loop on, and is written to budget-rung for the report guard (example_conf#1635)" {
  all_fresh
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  [ "$(cat "$DIR/budget-rung")" = no_new_slots ]
}

@test "tick-read: budget_rung takes loop-state's own rung when it reads, so a headroom of +12 with a released projected week end is normal (example_conf#1817)" {
  all_fresh
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  echo '{"role":"afk","pressure":{"level":"normal","weekly_pace":1.36,"budget_rung":"normal","budget_rung_released":true,"projected_week_end_percent":91.3}}' > "$STUB/status.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = normal ]
  [ "$(cat "$DIR/budget-rung")" = normal ]
  [ "$(jq -r '.budget_item' <<<"$output")" = "budget:normal:2026-11-27" ]
  grep -qx -- '--status' "$STUB/status.log"
}

@test "tick-read: budget_rung is loop-state's rung in the other direction too, and the pace does not override it (example_conf#1817)" {
  all_fresh
  echo '{"role":"afk","pressure":{"budget_rung":"no_opus","budget_rung_released":false}}' > "$STUB/status.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_opus ]
  [ "$(cat "$DIR/budget-rung")" = no_opus ]
}

@test "tick-read: budget_rung falls back to the pace when loop-state's status is unreadable, or carries no known rung (example_conf#1817)" {
  all_fresh
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  echo '{"role":"afk","pressure":{"budget_rung":null}}' > "$STUB/status.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  echo '{"role":"afk","pressure":{"budget_rung":"bogus"}}' > "$STUB/status.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  echo 'not json' > "$STUB/status.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
}

@test "tick-read: a live ignore_weekly_budget override keeps budget_rung null whatever loop-state's rung is (example_conf#1817)" {
  all_fresh
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: lift"'
  echo '{"role":"afk","pressure":{"budget_rung":"no_new_slots"}}' > "$STUB/status.json"
  read_tick
  [ "$(jq -c '.budget_rung' <<<"$output")" = null ]
  [ ! -e "$DIR/budget-rung" ]
}

@test "tick-read: budget_rung is normal at 22% used and 49 h in (headroom -2.2), and null (the file removed) when the weekly figures are unknown" {
  all_fresh
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = normal ]
  [ "$(cat "$DIR/budget-rung")" = normal ]
  sed -i 's/"weekly_used_percent":27,//g; s/"weekly_resets_at":"[^"]*",//g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -c '.budget_rung' <<<"$output")" = null ]
  [ ! -e "$DIR/budget-rung" ]
}

@test "tick-read: budget_rung is no_new_slots at 23% used 21.6 h into the week: headroom counts from hour 0, no first-day exemption (example_conf#247)" {
  all_fresh
  # The week started 21.6 h before NOW_ISO (2026-11-20T22:00Z): headroom 23 - 12.86 = +10.14.
  sed -i 's/"weekly_used_percent":27/"weekly_used_percent":23/g; s/2026-11-25T21:00:00+00:00/2026-11-27T00:24:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  [ "$(cat "$DIR/budget-rung")" = no_new_slots ]
}

@test "tick-read: budget_rung is normal at 3% used 2 h into the week: headroom +1.8 is under the +5 line (example_conf#247)" {
  all_fresh
  # The week started 2 h before NOW_ISO: headroom 3 - 1.19 = +1.81.
  sed -i 's/"weekly_used_percent":27/"weekly_used_percent":3/g; s/2026-11-25T21:00:00+00:00/2026-11-27T20:00:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = normal ]
}

@test "tick-read: budget_rung is gate_only inside the first day once the allowance is spent (example_conf#1740)" {
  all_fresh
  sed -i 's/"weekly_pace":0.93/"weekly_pace":3.0/g; s/"weekly_used_percent":27/"weekly_used_percent":96/g; s/2026-11-25T21:00:00+00:00/2026-11-27T19:00:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -r '.budget_rung' <<<"$output")" = gate_only ]
}

@test "tick-read: a scoped budget lift keeps the rung as if the lift were absent and reports the scope; an unscoped lift leaves the rung null (example_conf#1772)" {
  all_fresh
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: lift"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.budget_rung' <<<"$output")" = null ]
  [ "$(jq -c '.budget_lift_scope' <<<"$output")" = null ]
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: lift"\n  - key: budget_lift_scope\n    value: {maps: ["acme-org/example_conf#1763"], issues: ["acme-org/example_conf#1772"]}\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = no_new_slots ]
  [ "$(cat "$DIR/budget-rung")" = no_new_slots ]
  [ "$(jq -c '.budget_lift_scope' <<<"$output")" = '{"maps":["acme-org/example_conf#1763"],"issues":["acme-org/example_conf#1772"]}' ]
  # The weekly pair still stays out of every tick_gate input, scoped or not.
  [ "$(jq -r '.tick_gate.afk.errors | map(select(startswith("override: ignore_weekly_budget"))) | length' <<<"$output")" = 1 ]
}

@test "tick-read: a budget_lift_scope with no live lift is reported as null (example_conf#1772)" {
  all_fresh
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: budget_lift_scope\n    value: {issues: ["acme-org/example_conf#1772"]}\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scope only"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.budget_lift_scope' <<<"$output")" = null ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = normal ]
}

@test "tick-read: budget_rung_without_override is null with no lift, and reads budget-signals pace when ignore_weekly_budget or lift_budget_rung is live (config#1965)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.budget_rung_without_override' <<<"$output")" = null ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = false ]

  # Under ignore_weekly_budget, loop-wake strips weekly fields from afk.json and direction.json;
  # budget-signals still has the real figures (weekly 36%, 40.3 h in: headroom +12 -> no_new_slots).
  sed -i 's/"weekly_used_percent":27,//g; s/"weekly_resets_at":"[^"]*",//g; s/"weekly_pace":0.93,//g' "$DIR/afk.json" "$DIR/direction.json"
  echo '{"window_used_percent": 31.5, "weekly_used_percent": 36.0, "weekly_resets_at": "2026-11-26T05:40:00+00:00", "errors": []}' > "$STUB/budget.json"
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped lift"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.budget_rung' <<<"$output")" = null ]
  [ "$(jq -r '.budget_rung_without_override' <<<"$output")" = no_new_slots ]
  [ "$(jq -r '.tick_gate.afk | has("weekly_used_percent")' <<<"$output")" = false ]

  # Under lift_budget_rung too.
  all_fresh
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  directives $'version: 8\nmax_slots: 3\noverrides:\n  - key: lift_budget_rung\n    value: {slots: 2, models: [haiku], weekly_ceiling_percent: 90}\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: lift"'
  sed -i 's/2026-11-25T21:00:00+00:00/2026-11-26T20:48:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung_without_override' <<<"$output")" = no_new_slots ]
}

@test "tick-read: lift_scope_in_ordering is true when ordering names a scoped lift or override restriction while budget_lift_scope is null (config#1965)" {
  all_fresh
  # 5 Dec shape: "Scoped budget lift for security, until ..."
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "Scoped budget lift for security, until 2026-12-09T21:00:00Z"\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped lift"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = true ]

  # 7 Dec shape: model restriction "under this override"
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "do NOT start or resume Claude (haiku/sonnet/opus) slot workers under this override"\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: codex only"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = true ]

  # Explicit "start new slots only for" shape
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "start new slots only for: acme-org/argus#156"\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = true ]

  # False when budget_lift_scope is already set
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "Scoped budget lift for security, until 2026-12-09T21:00:00Z"\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped"\n  - key: budget_lift_scope\n    value: {issues: ["acme-org/argus#156"]}\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: scoped"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = false ]

  # False for ordinary ordering lines (including an issue gate lifted)
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "argus before example_app_6"\n  - "example_hub#59: gate lifted by owner"\noverrides:\n  - key: ignore_weekly_budget\n    value: true\n    until: "2099-01-01T00:00:00+11:00"\n    reason: "Owner: unscoped lift"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = false ]

  # False when no lift override is live
  directives $'version: 8\nmax_slots: 3\nordering:\n  - "Scoped budget lift for security, until 2026-12-09T21:00:00Z"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.lift_scope_in_ordering' <<<"$output")" = false ]
}

# ---- unsettled_workers (example_conf#1687): closed issues whose worker thread T3 still shows unsettled ----

@test "tick-read: unsettled_workers passes on the closed-but-unsettled worker threads for the sweep" {
  all_fresh
  echo '{"read":true,"threads":[{"thread_id":"thr-9","title":"sparky/16 fix: x","issue":"deanjstone/sparky#16","closed_at":"2026-11-24T09:23:00Z"}],"errors":[]}' > "$STUB/unsettled.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.unsettled_workers' <<<"$output")" = '{"read":true,"threads":[{"thread_id":"thr-9","title":"sparky/16 fix: x","issue":"deanjstone/sparky#16","closed_at":"2026-11-24T09:23:00Z"}],"children":[],"held":[],"errors":[],"settle":{"ran":true,"exit":0,"settled":0,"failed":0,"unread":0,"problems":[]}}' ]
}

@test "tick-read: the settle script runs before the sweep is read, and its summary is reported (example_conf#2234)" {
  all_fresh
  printf 'settled deanjstone/sparky#16 thr-9\nsettle-finished-threads: 1 listed, 1 settled, 0 failed, 0 unread\n' > "$STUB/settle_out"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.unsettled_workers.settle' <<<"$output")" = '{"ran":true,"exit":0,"settled":1,"failed":0,"unread":0,"problems":[]}' ]
  [ "$(wc -l < "$STUB/settle.log")" -eq 1 ]
}

@test "tick-read: a settle that fails is listed as a problem, never dropped (example_conf#2234)" {
  all_fresh
  printf 'FAILED deanjstone/sparky#16 thr-9: settle exit 1: boom\nsettle-finished-threads: 1 listed, 0 settled, 1 failed, 0 unread\n' > "$STUB/settle_out"
  echo 1 > "$STUB/settle_rc"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.unsettled_workers.settle' <<<"$output")" = '{"ran":true,"exit":1,"settled":0,"failed":1,"unread":0,"problems":["FAILED deanjstone/sparky#16 thr-9: settle exit 1: boom"]}' ]
}

@test "tick-read: an unread issue from the settle sweep is a problem line (example_conf#2234)" {
  all_fresh
  printf 'unread: deanjstone/sparky#16: no read answered\nsettle-finished-threads: 0 listed, 0 settled, 0 failed, 1 unread\n' > "$STUB/settle_out"
  read_tick
  [ "$(jq -c '.unsettled_workers.settle.problems' <<<"$output")" = '["unread: deanjstone/sparky#16: no read answered"]' ]
  [ "$(jq -r '.unsettled_workers.settle.unread' <<<"$output")" = 1 ]
}

@test "tick-read: a settle sweep that cannot be read reports its reason, and the tick still reads (example_conf#2234)" {
  all_fresh
  : > "$STUB/settle_out"
  echo 'settle-finished-threads: the sweep could not be read (exit 1); no thread was settled' > "$STUB/settle_err"
  echo 1 > "$STUB/settle_rc"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.unsettled_workers.settle.ran' <<<"$output")" = true ]
  [ "$(jq -r '.unsettled_workers.settle.exit' <<<"$output")" = 1 ]
  jq -e '.unsettled_workers.settle.problems | any(test("could not be read"))' <<<"$output"
  [ "$(jq -r '.unsettled_workers.read' <<<"$output")" = true ]
}

@test "tick-read: with nothing to sweep, unsettled_workers is read true with no threads" {
  all_fresh
  read_tick
  [ "$(jq -c '.unsettled_workers' <<<"$output")" = '{"read":true,"threads":[],"children":[],"held":[],"errors":[],"settle":{"ran":true,"exit":0,"settled":0,"failed":0,"unread":0,"problems":[]}}' ]
}

@test "tick-read: unsettled_workers carries the finished children and the held closes (example_conf#1699)" {
  all_fresh
  echo '{"read":true,"threads":[],"children":[{"thread_id":"mcp:launch:a","state":"finished","issue":"acme-org/exhosta#437","settled":false}],"held":[{"thread_id":"thr-13","title":"example_app_4-discovery/13 fix: x","issue":"acme-org/example_app_4-discovery#13"}],"errors":[]}' > "$STUB/unsettled.json"
  read_tick
  [ "$(jq -r '.unsettled_workers.children[0].state' <<<"$output")" = finished ]
  [ "$(jq -r '.unsettled_workers.held[0].thread_id' <<<"$output")" = thr-13 ]
}

@test "tick-read: the default sweep command is asked to read the ledger and slots from loop-state with --loop (example_conf#1699)" {
  grep -qF 'python3 {} --loop' "$SCRIPT"
}

@test "tick-read: a sweep read that fails is read false with an error line, never a failed tick" {
  all_fresh
  touch "$STUB/unsettled_fail"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.unsettled_workers.read' <<<"$output")" = false ]
  jq -e '.unsettled_workers.errors | any(test("unsettled workers.*t3 state unreadable"))' <<<"$output"
}

@test "tick-read: a sweep read that is not JSON is read false too" {
  all_fresh
  echo 'not json' > "$STUB/unsettled.json"
  read_tick
  [ "$(jq -r '.unsettled_workers.read' <<<"$output")" = false ]
  [ "$(jq -c '.unsettled_workers.threads' <<<"$output")" = '[]' ]
}

@test "tick-read: --gates and --end do not run the sweep read" {
  all_fresh
  run bash "$SCRIPT" --gates
  run bash "$SCRIPT" --end
  [ ! -e "$STUB/unsettled.log" ]
}

@test "tick-read: budget_item is budget:<rung>:<Sydney date of the reset>, written to budget-item for the report guard, and null (file removed) with no rung (example_conf#1794)" {
  all_fresh
  sed -i 's/"weekly_used_percent":27/"weekly_used_percent":96/g; s/2026-11-25T21:00:00+00:00/2026-11-26T10:00:00+00:00/g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.budget_rung' <<<"$output")" = gate_only ]
  [ "$(jq -r '.budget_item' <<<"$output")" = "budget:gate_only:2026-11-26" ]
  [ "$(cat "$DIR/budget-item")" = "budget:gate_only:2026-11-26" ]
  sed -i 's/"weekly_used_percent":96,//g; s/"weekly_resets_at":"[^"]*",//g' "$DIR/afk.json" "$DIR/direction.json"
  read_tick
  [ "$(jq -c '.budget_item' <<<"$output")" = null ]
  [ ! -e "$DIR/budget-item" ]
}

# example_conf#1838: the needs:owner set in direction.json and afk.json is up to 15 minutes old, so a tick
# that an owner answer woke (the label already gone) read the old set, the gate saw no change and step 13b
# never un-parked the slot. tick-webhook-post.sh leaves needs-owner.stale; the next read re-lists once.
@test "tick-read: with no needs-owner.stale marker the fresh files' needs:owner set is used and not re-listed (example_conf#1838)" {
  all_fresh
  echo '[]' > "$STUB/needs.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.tick_gate.afk.needs_owner' <<<"$output")" = '["deanjstone/argus#12"]' ]
  [ ! -s "$STUB/calls.log" ]
}

@test "tick-read: a needs-owner.stale marker re-lists needs:owner over fresh files, for both roles (example_conf#1838)" {
  all_fresh
  echo '[]' > "$STUB/needs.json"
  touch "$DIR/needs-owner.stale"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.tick_gate.direction.needs_owner, .tick_gate.afk.needs_owner]' <<<"$output")" = '[[],[]]' ]
  [ "$(jq -r '.refreshed' <<<"$output")" = false ]
  [ "$(paste -sd, "$STUB/calls.log")" = "needs-owner" ]
  [ ! -e "$DIR/needs-owner.stale" ]
}

@test "tick-read: the re-listed set is written back, so a later read within 15 minutes does not bring the answered issue back (example_conf#1838)" {
  all_fresh
  echo '[]' > "$STUB/needs.json"
  touch "$DIR/needs-owner.stale"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.needs_owner' "$DIR/direction.json")" = '[]' ]
  [ "$(jq -c '.needs_owner' "$DIR/afk.json")" = '[]' ]
  [ "$(jq -r '.gathered_at' "$DIR/afk.json")" = "$FRESH_ISO" ]
  : > "$STUB/calls.log"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.tick_gate.afk.needs_owner' <<<"$output")" = '[]' ]
  [ ! -s "$STUB/calls.log" ]
}

@test "tick-read: the marker over a stale file re-lists once, not twice (example_conf#1838)" {
  write_direction "$STALE_ISO"
  write_afk "$FRESH_ISO"
  write_order "$FRESH_ISO"
  touch "$DIR/needs-owner.stale"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(paste -sd, "$STUB/calls.log")" = "sync,budget,needs-owner" ]
  [ ! -e "$DIR/needs-owner.stale" ]
}

@test "tick-read: a failed re-list is GATE-STOP and keeps the marker for the next read (example_conf#1838)" {
  all_fresh
  touch "$STUB/needs_fails" "$DIR/needs-owner.stale"
  read_tick
  [ "$status" -eq 1 ]
  [ "$output" = "GATE-STOP: needs:owner listing failed" ]
  [ -e "$DIR/needs-owner.stale" ]
}

@test "tick-read --gates leaves the marker alone (example_conf#1838)" {
  all_fresh
  touch "$DIR/needs-owner.stale"
  run bash "$SCRIPT" --gates
  [ "$status" -eq 0 ]
  [ -e "$DIR/needs-owner.stale" ]
  [ ! -s "$STUB/calls.log" ]
}

# example_conf#1727: while the shared gh quota gate holds, the status card carries a `quota:` error.
@test "tick-read: a held gh quota puts a quota: line in both roles' errors; a free or unreadable one adds nothing" {
  all_fresh
  cat > "$STUB/quota" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$STUB/quota.log"
[ ! -f "$STUB/quota_fails" ] || exit 1
[ ! -f "$STUB/quota_held" ] || echo "quota: GitHub core quota held: 0 of 5000 left, under the reserve of 500; hold GitHub calls until 07:44 AEDT"
SH
  chmod +x "$STUB/quota"
  export TICK_READ_QUOTA="$STUB/quota"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.tick_gate.direction.errors[], .tick_gate.afk.errors[]] | map(select(startswith("quota:"))) | length' <<<"$output")" = 0 ]
  touch "$STUB/quota_held"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB/quota.log" | head -1)" = "status --line" ]
  for role in direction afk; do
    [ "$(jq -r --arg role "$role" '.tick_gate[$role].errors | map(select(startswith("quota: GitHub core quota held: 0 of 5000 left"))) | length' <<<"$output")" = 1 ]
  done
  touch "$STUB/quota_fails"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.tick_gate.direction.errors[], .tick_gate.afk.errors[]] | map(select(startswith("quota:"))) | length' <<<"$output")" = 0 ]
}

# ---- standing_orders and owner_quiet_hours from directives (argus#72, example_conf#1623) ----

@test "tick-read: standing_orders is empty when absent and prints only unexpired entries in order (example_conf#1623)" {
  all_fresh
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '.standing_orders' <<<"$output")" = '[]' ]
  directives $'version: 8\nmax_slots: 3\nstanding_orders:\n  - order: "Permanent rule"\n    owner_quote: "Always do X"\n    at: "2026-11-20T05:33:00+11:00"\n  - order: "Expired rule"\n    owner_quote: "Just until now"\n    at: "2026-11-20T05:33:00+11:00"\n    until: "2026-11-20T22:00:00Z"\n  - order: "Active timed rule"\n    owner_quote: "Until tomorrow"\n    at: "2026-11-20T05:33:00+11:00"\n    until: "2026-11-21T22:00:00Z"\n  - order: "Malformed without quote"\n    at: "2026-11-20T05:33:00+11:00"'
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.standing_orders[].order]' <<<"$output")" = '["Permanent rule","Active timed rule"]' ]
  [ "$(jq -r '.standing_orders[0].owner_quote' <<<"$output")" = "Always do X" ]
}

@test "tick-read: owner_quiet_hours from directives is printed and drives owner_quiet and morning_digest_due (example_conf#1623)" {
  directives $'version: 8\nmax_slots: 3\nowner_quiet_hours: "23:00-06:00"'
  # Even when the interim env var is set, the directive wins.
  export TICK_READ_OWNER_QUIET_HOURS="11:00-13:00"
  # 22:30 AEDT (11:30Z): outside 23:00-06:00 (would have been quiet under 22:00-05:00).
  at_sydney "2026-11-20T11:30:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet_hours, .owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = '"23:00-06:00",false,false' ]
  # 05:30 AEDT (18:30Z): still inside 23:00-06:00, so quiet and digest not yet due.
  at_sydney "2026-11-20T18:30:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet_hours, .owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = '"23:00-06:00",true,false' ]
  # 06:05 AEDT (19:05Z): out of 23:00-06:00, digest now due.
  at_sydney "2026-11-20T19:05:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet_hours, .owner_quiet, .morning_digest_due] | @csv' <<<"$output")" = '"23:00-06:00",false,true' ]
}

@test "tick-read: malformed or absent owner_quiet_hours falls back to env or 22:00-05:00 default (example_conf#1623)" {
  directives $'version: 8\nmax_slots: 3\nowner_quiet_hours: "22:00-22:00"'
  at_sydney "2026-11-20T12:30:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet_hours, .owner_quiet] | @csv' <<<"$output")" = '"22:00-05:00",true' ]
  export TICK_READ_OWNER_QUIET_HOURS="11:00-13:00"
  at_sydney "2026-11-20T01:00:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.owner_quiet_hours, .owner_quiet] | @csv' <<<"$output")" = '"11:00-13:00",true' ]
}

# config#2585: a relay delivered by steer into the active tick run is still in owner-relay.queue
# (the helper queued it before any exit). The owner chat records it with `tick-webhook-post.sh
# --steer-sent <text>`, and tick-read's queue read skips that one queued copy: one relay, one read.

@test "tick-read: a queued relay already received by steer is skipped once, and a later copy is read" {
  all_fresh
  printf '%s\n' '{"at":"2026-11-20T21:58:00Z","text":"directives: x"}' > "$DIR/owner-relay.queue"
  printf '%s\n' '{"at":"2026-11-20T21:59:00Z","text":"directives: x"}' > "$DIR/owner-relay.steered"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -c .owner_relays <<<"$output")" = "[]" ]
  [ ! -e "$DIR/owner-relay.queue" ]
  [ ! -s "$DIR/owner-relay.steered" ]
  # The steered record was consumed, so the same text queued again later is still handed over.
  printf '%s\n' '{"at":"2026-11-20T22:05:00Z","text":"directives: x"}' > "$DIR/owner-relay.queue"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays | map(.text) | @csv' <<<"$output")" = '"directives: x"' ]
}

@test "tick-read: an unmatched steered record is kept for its queued copy, and does not hide a different relay" {
  all_fresh
  printf '%s\n' '{"at":"2026-11-20T21:58:00Z","text":"first"}' > "$DIR/owner-relay.queue"
  printf '%s\n' '{"at":"2026-11-20T21:59:00Z","text":"second"}' > "$DIR/owner-relay.steered"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.owner_relays | map(.text) | @csv' <<<"$output")" = '"first"' ]
  [ "$(jq -r .text "$DIR/owner-relay.steered")" = "second" ]
}

@test "tick-read: a queued promotion waiting over 30 minutes is an open item (config#1518)" {
  all_fresh
  jq '.flags.queued = [{"repo":"a/d","sha":"dddddddddddddddddddddddddddddddddddddddd","short_sha":"ddddddd","new":true,"key":"a/d dddddddddddddddddddddddddddddddddddddddd"}]' "$DIR/work-order.json" > "$STUB/wo.tmp" && mv "$STUB/wo.tmp" "$DIR/work-order.json"
  read_tick
  [ "$(jq -c '.work_order | [.quiet_exit, .open_items, .counts.flags_queued]' <<<"$output")" = '[false,["worker_failed a/b#5","awaiting_ci_done a/b#4","promotion_queued a/d ddddddd"],1]' ]
}

# config#2615: the provider probe runs from its timer and tick-read reads its file, so no checklist
# step can skip it. Fresh readings are printed with their age and state; a reading older than twice
# the interval is `probe: stale`; a missing file is `probe: missing`.

@test "tick-read: a fresh provider-probe file prints each provider's age and state with no stale marker (config#2615)" {
  all_fresh
  cat > "$DIR/provider-probe.json" <<'EOF'
{"checked_at":"2026-11-20T21:58:00Z","results":[
 {"provider":"opencode","model":"a","result":"ok","reason":"","retry_at":null,"checked_at":"2026-11-20T21:58:00Z"},
 {"provider":"opencode","model":"b","result":"unavailable","reason":"timeout","retry_at":null,"checked_at":"2026-11-20T21:58:00Z"},
 {"provider":"codex","model":"c","result":"unavailable","reason":"down","retry_at":null,"checked_at":"2026-11-20T21:57:00Z"}
]}
EOF
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.provider_probe.status' <<<"$output")" = fresh ]
  [ "$(jq -r '.provider_probe.stale' <<<"$output")" = false ]
  [ "$(jq -r '.provider_probe.age_seconds' <<<"$output")" = 120 ]
  [ "$(jq -r '.provider_probe.providers.opencode.state' <<<"$output")" = ok ]
  [ "$(jq -r '.provider_probe.providers.opencode.age_seconds' <<<"$output")" = 120 ]
  [ "$(jq -r '.provider_probe.providers.opencode.ok' <<<"$output")" = 1 ]
  [ "$(jq -r '.provider_probe.providers.opencode.total' <<<"$output")" = 2 ]
  [ "$(jq -r '.provider_probe.providers.codex.state' <<<"$output")" = unavailable ]
  [ "$(jq -r '.provider_probe.providers.codex.age_seconds' <<<"$output")" = 180 ]
  [[ "$output" != *"probe: stale"* ]]
  [[ "$(jq -r '.provider_probe.line' <<<"$output")" == "probe: fresh"* ]]
  [[ "$(jq -r '.provider_probe.line' <<<"$output")" == *"opencode ok 1/2"* ]]
}

@test "tick-read: a provider-probe file older than twice the interval prints probe: stale and its age (config#2615)" {
  all_fresh
  cat > "$DIR/provider-probe.json" <<'EOF'
{"checked_at":"2026-11-20T21:35:00Z","results":[
 {"provider":"opencode","model":"a","result":"ok","reason":"","retry_at":null,"checked_at":"2026-11-20T21:35:00Z"}
]}
EOF
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.provider_probe.status' <<<"$output")" = stale ]
  [ "$(jq -r '.provider_probe.stale' <<<"$output")" = true ]
  [ "$(jq -r '.provider_probe.age_seconds' <<<"$output")" = 1500 ]
  line="$(jq -r '.provider_probe.line' <<<"$output")"
  [[ "$line" == "probe: stale"* ]]
  [[ "$line" == *"25m"* ]]
  [[ "$output" == *"probe: stale"* ]]
}

@test "tick-read: a missing provider-probe file prints probe: missing (config#2615)" {
  all_fresh
  rm -f "$DIR/provider-probe.json"
  read_tick
  [ "$status" -eq 0 ]
  [ "$(jq -r '.provider_probe.status' <<<"$output")" = missing ]
  [ "$(jq -r '.provider_probe.present' <<<"$output")" = false ]
  [ "$(jq -r '.provider_probe.line' <<<"$output")" = "probe: missing" ]
  [[ "$output" == *"probe: missing"* ]]
}

# config#2432: the Claude API grant line and its day-5 warning, from budget-signals --check-credits.
credit_grant() {  # credit_grant <used_usd> [grant_expires]
  local expires="${2-2031-01-02T22:45:00Z}"
  if [ -n "$expires" ]; then
    printf '{"provider":"claude-api","used_usd":%s,"cap_usd":100,"grant_start":"2030-12-03T00:00:00Z","grant_expires":"%s"}\n' "$1" "$expires" > "$STUB/credit.json"
  else
    printf '{"provider":"claude-api","used_usd":%s,"cap_usd":100}\n' "$1" > "$STUB/credit.json"
  fi
}

@test "credit: the digest line gives the remaining credit and the grant's expiry in Sydney time (config#2432)" {
  credit_grant 0.13
  at_sydney "2030-12-25T08:00:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "Claude API credit: \$99.87 of \$100.00 left, expires 3 Jan 2031 09:45 AEDT." ] \
    || { echo "case: line $(jq -r '.claude_api_credit.line' <<<"$output")" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "null" ]
  [ "$(jq -r '.claude_api_credit.errors | length' <<<"$output")" = 0 ]
}

@test "credit: the warning fires at exactly 5 days before expiry while the credit is unused (config#2432)" {
  credit_grant 0.13
  at_sydney "2030-12-28T22:45:00Z"
  [ "$(jq -r '.claude_api_credit.warning_line | test("Claude API credit warning")' <<<"$output")" = true ] \
    || { echo "case: day 5 $(jq -r '.claude_api_credit.warning_line' <<<"$output")" >&2; return 1; }
  at_sydney "2030-12-28T22:44:00Z"
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "null" ] \
    || { echo "case: one minute before day 5 warned" >&2; return 1; }
}

@test "credit: a fully used grant does not warn, its line says nothing is left (config#2432)" {
  credit_grant 100
  at_sydney "2030-12-28T22:45:00Z"
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "null" ] || { echo "case: spent grant warned" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "Claude API credit: \$0.00 of \$100.00 left, expires 3 Jan 2031 09:45 AEDT." ] \
    || { echo "case: spent line $(jq -r '.claude_api_credit.line' <<<"$output")" >&2; return 1; }
}

@test "credit: a grant about 50% used still warns, and states the remaining amount (config#2432)" {
  credit_grant 50.00
  at_sydney "2030-12-28T22:45:00Z"
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "Claude API credit warning: 5 days to expiry on 3 Jan 2031 09:45 AEDT with \$50.00 unused." ] \
    || { echo "case: 50% warning $(jq -r '.claude_api_credit.warning_line' <<<"$output")" >&2; return 1; }
}

@test "credit: the expiry falls back to resets_at when no grant start is recorded (config#2432)" {
  printf '{"provider":"claude-api","used_usd":50.00,"cap_usd":100,"resets_at":"2031-01-02T22:45:00Z"}\n' > "$STUB/credit.json"
  at_sydney "2030-12-28T22:45:00Z"
  [ "$(jq -r '.claude_api_credit.errors | length' <<<"$output")" = 0 ] || { echo "case: errors" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.expires' <<<"$output")" = "2031-01-02T22:45:00Z" ] || { echo "case: expires" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "Claude API credit warning: 5 days to expiry on 3 Jan 2031 09:45 AEDT with \$50.00 unused." ] \
    || { echo "case: fallback warning $(jq -r '.claude_api_credit.warning_line' <<<"$output")" >&2; return 1; }
}

@test "credit: a stale reading is named with its age in the line and the warning, and still warns (config#2432)" {
  printf '{"provider":"claude-api","used_usd":50.00,"cap_usd":100,"grant_start":"2030-12-03T00:00:00Z","grant_expires":"2031-01-02T22:45:00Z","age_seconds":777600,"stale":true}\n' > "$STUB/credit.json"
  at_sydney "2030-12-28T22:45:00Z"
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "Claude API credit: \$50.00 of \$100.00 left, expires 3 Jan 2031 09:45 AEDT (reading 9.0 days old)." ] \
    || { echo "case: stale line $(jq -r '.claude_api_credit.line' <<<"$output")" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "Claude API credit warning: 5 days to expiry on 3 Jan 2031 09:45 AEDT with \$50.00 unused (reading 9.0 days old)." ] \
    || { echo "case: stale warning $(jq -r '.claude_api_credit.warning_line' <<<"$output")" >&2; return 1; }
}

@test "credit: an expired grant says so, asks for the next grant, and never warns (config#2432)" {
  credit_grant 0.13
  at_sydney "2031-01-03T00:00:00Z"
  [ "$(jq -r '.claude_api_credit.expired' <<<"$output")" = true ] || { echo "case: not expired" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "Claude API credit: grant expired 3 Jan 2031 09:45 AEDT; record the next grant with budget-signals --record-credits claude-api --grant-start <ISO 8601>." ] \
    || { echo "case: expired line $(jq -r '.claude_api_credit.line' <<<"$output")" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.warning_line' <<<"$output")" = "null" ] || { echo "case: expired warned" >&2; return 1; }
}

@test "credit: with no grant recorded the line is null and errors says how to record one (config#2432)" {
  credit_grant 0.13 ""
  at_sydney "2030-12-25T08:00:00Z"
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "null" ] || { echo "case: line without grant" >&2; return 1; }
  [ "$(jq -r '.claude_api_credit.errors[0]' <<<"$output")" = "claude-api credit: no grant recorded (budget-signals --record-credits claude-api --grant-start <ISO 8601>)" ] \
    || { echo "case: error $(jq -r '.claude_api_credit.errors[0]' <<<"$output")" >&2; return 1; }
}

@test "credit: an unreadable --check-credits reply is an errors line, not a stop (config#2432)" {
  printf 'not json\n' > "$STUB/credit.json"
  echo 1 > "$STUB/credit_rc"
  at_sydney "2030-12-25T08:00:00Z"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.claude_api_credit.line' <<<"$output")" = "null" ]
  [ "$(jq -r '.claude_api_credit.errors[0]' <<<"$output")" = "claude-api credit: no readable output from budget-signals --check-credits" ]
}

@test "tick-read: a slow step is cut at the wall-clock budget, so the read still returns (Refs #2715)" {
  directives $'version: 7\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\nreserve_percent: 5\nmax_memory_pressure: 20\nrepo_holds: []\ntake_next: []\nordering: []'
  printf '#!/usr/bin/env bash\nsleep 60\n' > "$STUB/settle"
  chmod +x "$STUB/settle"
  export TICK_READ_BUDGET_SECONDS=4
  local started ended
  started="$(date +%s)"
  run bash "$SCRIPT"
  ended="$(date +%s)"
  [ "$status" -eq 0 ]
  [ "$((ended - started))" -lt 30 ]
  jq -e . <<<"$output" >/dev/null
}
