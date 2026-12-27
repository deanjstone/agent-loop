#!/usr/bin/env bats
#
# More of the hooks/loop-wake.sh tests (example_conf#778), split from loop_wake.bats by
# example_conf#1365. The stubs and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash

@test "host gates: a healthy host posts host_gates_ok true on afk only, and adds no gate line to errors" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nmax_memory_pressure: 20\nmax_disk_percent: 90'
  run_wake
  [ "$(gates_ok)" = true ]
  [ "$(body_of direction host_gates_ok)" = '"<absent>"' ]
  [ "$(saved_errors)" = "transcript: none" ]
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["host_gates_ok"])' "$HOME/.argus/loop-wake/afk.json")" = True ]
}

@test "host gates: load5 at or above max_load blocks, below does not, and max_load defaults to 6" {
  gate_load 7.4
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors | tail -n1)" = "load gate: load5 7.4 >= max_load 6" ]
  gate_load 6.00
  run_wake
  [ "$(gates_ok)" = false ]
  gate_load 5.99
  run_wake
  [ "$(gates_ok)" = true ]
}

@test "host gates: max_load comes from the host's own host_gates entry" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nhost_gates:\n  hstb:\n    max_load: 8\n  exhosta:\n    max_load: 2'
  gate_load 7.4
  run_wake
  [ "$(gates_ok)" = true ]
  LOOP_WAKE_HOST=exhosta run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors | tail -n1)" = "load gate: load5 7.4 >= max_load 2" ]
}

@test "host gates: quiet_window is per host, a fixture at 02:00 AEDT passes on hstb 04:00-05:00 and blocks on the exhosta default" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nhost_gates:\n  hstb:\n    quiet_window: "04:00-05:00"'
  LOOP_WAKE_SYDNEY_TIME=02:00 run_wake
  [ "$(gates_ok)" = true ]
  LOOP_WAKE_HOST=exhosta LOOP_WAKE_SYDNEY_TIME=02:00 run_wake
  [ "$(gates_ok)" = false ]
  saved_errors | tail -n1 | grep -Eq "^load gate: 02:00 (AEDT|AEST), quiet window 00:30–05:00 \(load5 1\.00\)$"
}

@test "host gates: the quiet window blocks through the script at its start, before its end and across midnight (edges unit-tested in test_directives_effective.py)" {
  for t in 00:30 02:10 04:59; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = false ]
    saved_errors | tail -n1 | grep -Eq "^load gate: $t (AEDT|AEST), quiet window 00:30–05:00 \(load5 1\.00\)$"
  done
  for t in 00:29 05:00 12:00; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = true ]
  done
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nhost_gates:\n  hstb:\n    quiet_window: "04:00-05:00"'
  for t in 04:00 04:59; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = false ]
    saved_errors | tail -n1 | grep -Eq "^load gate: $t (AEDT|AEST), quiet window 04:00–05:00 \(load5 1\.00\)$"
  done
  for t in 03:59 05:00 12:00; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = true ]
  done
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nhost_gates:\n  hstb:\n    quiet_window: "23:00-05:00"'
  for t in 23:00 00:00 04:59; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = false ]
  done
  for t in 22:59 05:00; do
    LOOP_WAKE_SYDNEY_TIME=$t run_wake
    [ "$(gates_ok)" = true ]
  done
}

@test "host gates: with max_io_pressure set the disk gates and the load average does not" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nmax_io_pressure: 40'
  gate_load 9.0
  gate_io 12.5
  run_wake
  [ "$(gates_ok)" = true ]
  gate_io 47.3
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors | tail -n1)" = "io gate: full avg60 47.3 >= max_io_pressure 40" ]
}

@test "host gates: max_io_pressure set but /proc/pressure/io missing falls back to load and says so in errors" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nmax_io_pressure: 40'
  rm "$STUB/proc/pressure/io"
  gate_load 4.2
  run_wake
  [ "$(gates_ok)" = true ]
  [ "$(saved_errors | tail -n1)" = "io gate: /proc/pressure/io missing, falling back to load5 4.2 vs max_load 6" ]
  gate_load 7.0
  run_wake
  [ "$(gates_ok)" = false ]
  saved_errors | grep -qxF "load gate: load5 7.0 >= max_load 6"
}

@test "host gates: memory some avg60 above max_memory_pressure blocks, equal does not, unset is ignored" {
  directives $'version: 7\nmax_slots: 3\nmax_memory_pressure: 20'
  gate_mem 31.2
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors | tail -n1)" = "memory gate: some avg60 31.2 > max_memory_pressure 20" ]
  gate_mem 20.00
  run_wake
  [ "$(gates_ok)" = true ]
  directives $'version: 7\nmax_slots: 3'
  gate_mem 99.0
  run_wake
  [ "$(gates_ok)" = true ]
}

@test "host gates: a missing or unreadable memory PSI file does not gate and is said in errors" {
  directives $'version: 7\nmax_slots: 3\nmax_memory_pressure: 20'
  rm "$STUB/proc/pressure/memory"
  run_wake
  [ "$(gates_ok)" = true ]
  [ "$(saved_errors | tail -n1)" = "memory gate: /proc/pressure/memory missing, not gating" ]
  echo 'garbage' > "$STUB/proc/pressure/memory"
  run_wake
  [ "$(gates_ok)" = true ]
  [ "$(saved_errors | tail -n1)" = "memory gate: /proc/pressure/memory missing, not gating" ]
}

@test "host gates: / use above max_disk_percent blocks, equal does not, a df that fails does not gate and is said" {
  directives $'version: 7\nmax_slots: 3\nmax_disk_percent: 90'
  echo '92%' > "$STUB/df.out"
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors | tail -n1)" = "disk gate: / 92% > max_disk_percent 90" ]
  echo ' 90%' > "$STUB/df.out"
  run_wake
  [ "$(gates_ok)" = true ]
  touch "$STUB/df_fails"
  run_wake
  [ "$(gates_ok)" = true ]
  [ "$(saved_errors | tail -n1)" = "disk gate: df / unreadable, not gating" ]
}

@test "host gates: every blocking gate is named, one errors line each, after the budget errors" {
  directives $'version: 7\nmax_slots: 3\nmax_load: 6\nmax_memory_pressure: 20\nmax_disk_percent: 90'
  gate_load 7.4
  gate_mem 31.2
  echo '92%' > "$STUB/df.out"
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(saved_errors)" = "transcript: none
load gate: load5 7.4 >= max_load 6
memory gate: some avg60 31.2 > max_memory_pressure 20
disk gate: / 92% > max_disk_percent 90" ]
}

@test "host gates: a gated host still posts, wakes on the answer and exits 0 (loop-state decides)" {
  gate_load 9.0
  answer '{"wake": true, "reason": "owner_turn"}'
  run_wake
  [ "$(gates_ok)" = false ]
  [ "$(posted)" = "afk,direction" ]
  [ "$(grep -c . "$STUB/t3.log")" = 1 ]
}

@test "host gates: a loop-state that predates host_gates_ok answers 400, so the run posts again without it" {
  echo '{"error": "Unrecognized key: \"host_gates_ok\""}' > "$STUB/reject_gates"
  sed -i 's|^\[ -f "\$STUB/curl_fails" \]|&|' "$STUB/curl"
  python3 - "$STUB/curl" "$STUB" <<'PY'
import sys
path, stub = sys.argv[1:3]
text = open(path).read()
marker = '[ -f "%s/curl_fails" ]' % stub
hook = ('if [ -f "%s/reject_gates" ] && grep -q host_gates_ok "$body"; then cp "%s/reject_gates" "$out"; echo 400; exit 0; fi\n' % (stub, stub))
assert marker in text
open(path, "w").write(text.replace(marker, hook + marker, 1))
PY
  run_wake
  [ "$(grep -c . "$STUB/roles_posted")" = 3 ]
  [ "$(body_of afk host_gates_ok)" = '"<absent>"' ]
  grep -q 'does not know host_gates_ok yet (afk)' "$STUB/out"
  [ ! -s "$STUB/notify.log" ]
}

@test "host gates: --dry-run shows the field and posts nothing" {
  gate_load 9.0
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  grep -q '"host_gates_ok": false' "$STUB/out"
  [ ! -e "$STUB/urls" ]
  [ ! -e "$HOME/.argus/loop-wake/afk.json" ]
  gate_load 1.0
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  grep -q '"host_gates_ok": true' "$STUB/out"
}

@test "tick-prep: a quiet work order is saved beside direction.json, wakes nothing and advances the wave-check time" {
  prep_stub; work_order false '[]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  grep -q -- "--state-dir $HOME/.argus/loop-wake" "$STUB/prep.log"
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["gathered_at"])' "$HOME/.argus/loop-wake/work-order.json")" = 2026-11-09T04:00:00Z ]
  [ "$(cat "$(since_file)")" = 2026-11-09T04:00:00Z ]
  grep -q 'no wake' "$STUB/out"
}

@test "tick-prep: a work order that needs the model wakes the thread although loop-state answers quiet, and names why" {
  prep_stub; work_order true '["wave_check","map_close"]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  grep -q 'woke thread-direction-hstb: .*tick-prep: wave_check, map_close' "$STUB/out"
  [ "$(cat "$(since_file)")" = 2026-11-09T04:00:00Z ]
}

@test "tick-prep: a failed wake leaves the wave-check time alone so the next run hands the issues over again" {
  prep_stub; work_order true '["wave_check"]'
  echo 2026-11-09T03:00:00Z > "$(since_file)"
  touch "$STUB/t3_fails"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [ "$(cat "$(since_file)")" = 2026-11-09T03:00:00Z ]
}

@test "tick-prep: a failing tick-prep is reported once, drops the stale work order and still honours a loop-state wake" {
  prep_stub; work_order false '[]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ -s "$HOME/.argus/loop-wake/work-order.json" ]
  touch "$STUB/prep_fails"
  echo '{"wake": true, "reason": "heartbeat", "recorded": false}' > "$STUB/answer.afk.json"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.argus/loop-wake/work-order.json" ]
  [ "$(grep -c 'tick-prep' "$STUB/notify.log")" -eq 1 ]
  grep -q 'gh exploded' "$STUB/notify.log"
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
}

@test "tick-prep: an unreadable work order is a tick-prep failure, not a wake" {
  prep_stub; echo 'not json' > "$STUB/work-order.json"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.argus/loop-wake/work-order.json" ]
  [ ! -s "$STUB/t3.log" ]
}

@test "tick-prep: a deploy copy without hooks/tick-prep.py skips the step and writes no work order" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -e "$HOME/.argus/loop-wake/work-order.json" ]
  [ ! -e "$(since_file)" ]
  [ ! -s "$STUB/notify.log" ]
}

@test "tick-prep: --dry-run runs it into the temp dir and writes no work order or time" {
  prep_stub; work_order true '["wave_check"]'
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -e "$HOME/.argus/loop-wake/work-order.json" ]
  [ ! -e "$(since_file)" ]
  grep -q 'tick-prep' "$STUB/out"
  [ ! -s "$STUB/t3.log" ]
}

@test "trunk health: tick-prep is handed the directives loop-wake read, and no flag to skip state on a real run" {
  prep_stub; work_order false '[]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -Eq -- '--directives [^ ]+/directives.json' "$STUB/prep.log"
  ! grep -q -- '--no-state' "$STUB/prep.log"
}

@test "trunk health: --dry-run asks tick-prep not to write its join-time cache" {
  prep_stub; work_order false '[]'
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  grep -q -- '--no-state' "$STUB/prep.log"
}

@test "trunk health: a failing repo wakes the thread and, once the order has gone out, is recorded as seen" {
  prep_stub; failing_order
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  grep -q 'tick-prep: trunk_health' "$STUB/out"
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])))' "$(seen_file)")" = "{'deanjstone/budget': 'HEALTH: fail force-push'}" ]
  [ "$(stat -c %a "$(seen_file)")" = 600 ]
}

@test "trunk health: a soft-paused repo is recorded as seen too, so the soft pause wakes the model once" {
  prep_stub; failing_order
  jq '.trunk_health[0] |= (.verdict = "soft" | .line = "HEALTH: soft 3-reds-in-one-day 2026-11-08" | .criterion = "3-reds-in-one-day 2026-11-08")' "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])))' "$(seen_file)")" = "{'deanjstone/budget': 'HEALTH: soft 3-reds-in-one-day 2026-11-08'}" ]
}

@test "trunk health: a failed wake leaves the seen record alone so the next run wakes again" {
  prep_stub; failing_order
  echo '{"deanjstone/old": "HEALTH: fail force-push"}' > "$(seen_file)"
  touch "$STUB/t3_fails"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [ "$(cat "$(seen_file)")" = '{"deanjstone/old": "HEALTH: fail force-push"}' ]
}

@test "trunk health: a repo that stops failing leaves the seen record, so a later fail is new again" {
  prep_stub; failing_order
  jq '.needs_model = false | .reasons = [] | .trunk_health = [.trunk_health[1]]' "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
  echo '{"deanjstone/budget": "HEALTH: fail force-push"}' > "$(seen_file)"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$(seen_file)")" = '{}' ]
}

@test "trunk health: a work order with no trunk_health list leaves the seen record as it is" {
  prep_stub; work_order false '[]'
  echo '{"deanjstone/budget": "HEALTH: fail force-push"}' > "$(seen_file)"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$(seen_file)")" = '{"deanjstone/budget": "HEALTH: fail force-push"}' ]
}

@test "trunk health: --dry-run writes no seen record" {
  prep_stub; failing_order
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -e "$(seen_file)" ]
}

@test "flag watch: tick-prep is told the host, hstb by default and exhosta when it runs there" {
  prep_stub; work_order false '[]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q -- '--host hstb' "$STUB/prep.log"
  : > "$STUB/prep.log"
  LOOP_WAKE_HOST=exhosta "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q -- '--host exhosta' "$STUB/prep.log"
}

@test "flag watch: a woken order's link problem and hygiene wake are recorded in wake.seen, mode 600" {
  prep_stub; problem_order
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  grep -q 'tick-prep: t3_link, hygiene_due' "$STUB/out"
  [ "$(jq -S -c . "$(wake_seen_file)")" = '{"hygiene_woke_at":"2026-11-09T04:00:00Z","t3_link":"expired"}' ]
  [ "$(stat -c %a "$(wake_seen_file)")" = 600 ]
}

@test "flag watch: a hygiene wake logs one 'hygiene due' line in events.log with the last run (#1445)" {
  prep_stub; problem_order
  echo "2026-11-11T01:08:59Z" > "$HOME/.argus/loop-wake/hygiene.last"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c ' hygiene due ' "$HOME/.argus/loop-wake/events.log")" = 1 ]
  grep -Eq '^[0-9-]+T[0-9:]+Z hygiene due \(last run 2026-11-11T01:08:59Z\)$' "$HOME/.argus/loop-wake/events.log"
}

@test "flag watch: a hygiene wake with no hygiene.last logs 'last run never' (#1445)" {
  prep_stub; problem_order
  rm -f "$HOME/.argus/loop-wake/hygiene.last"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -Eq ' hygiene due \(last run never\)$' "$HOME/.argus/loop-wake/events.log"
}

@test "flag watch: an order with no hygiene wake logs no 'hygiene due' line (#1445)" {
  prep_stub; work_order true '["t3_link"]'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  ! grep -q 'hygiene due' "$HOME/.argus/loop-wake/events.log"
}

# One row per wake kind: the order's field (a jq filter), wake.seen before the woken run, wake.seen
# after it, and the tick-prep line a woken run logs ('-' when it logs none). The same field set
# on an order that did not wake must leave wake.seen absent.
wake_kind_rows=(
  'promoted_followup|.flags = {decision_queue_keys: ["acme-org/example_hub bbbb"]}|{"promoted_followup": ["deanjstone/argus aaaa"], "t3_link": null}|{"promoted_followup":["deanjstone/argus aaaa","acme-org/example_hub bbbb"],"t3_link":null}|tick-prep: promoted_followup'
  'awaiting_ci_done|.awaiting_ci = {waiting: 0, done: [{issue: "deanjstone/example_conf#1373", ci_ref: "f234c3c", result: "green", failing: [], key: "deanjstone/example_conf#1373 f234c3c", new: true}]}|{"awaiting_ci_done": ["deanjstone/argus#9 https://github.com/deanjstone/argus/pull/9"], "t3_link": null}|{"awaiting_ci_done":["deanjstone/argus#9 https://github.com/deanjstone/argus/pull/9","deanjstone/example_conf#1373 f234c3c"],"t3_link":null}|tick-prep: awaiting_ci_done'
  'approval_cleared|.approval_cleared = {waiting: 0, cleared: [{issue: "acme-org/example_conf#1004", thread_id: "thr-1", key: "acme-org/example_conf#1004 thr-1 t2", new: true}]}|{"approval_cleared": ["acme-org/example_conf#9 thr-9 t1"], "t3_link": null}|{"approval_cleared":["acme-org/example_conf#9 thr-9 t1","acme-org/example_conf#1004 thr-1 t2"],"t3_link":null}|tick-prep: approval_cleared'
  'worker_failed|.worker_failed = {checked: 1, failed: [{issue: "acme-org/example_conf#1633", thread_id: "thr-1", host: "exhosta", error: "Killed: out of memory.", failed_at: "t2", key: "acme-org/example_conf#1633 thr-1 t2", new: true}]}|{"worker_failed": ["acme-org/example_conf#9 thr-9 t1"], "t3_link": null}|{"t3_link":null,"worker_failed":["acme-org/example_conf#9 thr-9 t1","acme-org/example_conf#1633 thr-1 t2"]}|tick-prep: worker_failed'
  'worker_idle|.worker_idle = {checked: 1, idle: [{issue: "acme-org/example_conf#1633", thread_id: "thr-1", host: "hstb", last_turn_end: "t2", idle_minutes: 14, key: "acme-org/example_conf#1633 thr-1 t2", new: true}]}|{"worker_idle": ["acme-org/example_conf#9 thr-9 t1"], "t3_link": null}|{"t3_link":null,"worker_idle":["acme-org/example_conf#9 thr-9 t1","acme-org/example_conf#1633 thr-1 t2"]}|-'
  'flag_new|.flags = {open: [{repo: "acme-org/config", sha: "d5b00a5", raised_at: "t2", card_kind: "new", key: "acme-org/config d5b00a5 t2", new: true}, {repo: "deanjstone/argus", sha: "e1", raised_at: "t3", card_kind: "replacement", key: "deanjstone/argus e1 t3", new: false}]}|{"flag_new": ["deanjstone/argus aaaa t1"], "t3_link": null}|{"flag_new":["deanjstone/argus aaaa t1","acme-org/config d5b00a5 t2"],"t3_link":null}|-'
  'promotion_queued|.flags = {queued: [{repo: "acme-org/argus", sha: "d5b00a5", key: "acme-org/argus d5b00a5", new: true}, {repo: "acme-org/example_app_8", sha: "e1", key: "acme-org/example_app_8 e1", new: false}]}|{"promotion_queued": ["deanjstone/argus aaaa"], "t3_link": null}|{"promotion_queued":["deanjstone/argus aaaa","acme-org/argus d5b00a5"],"t3_link":null}|tick-prep: promotion_queued'
  'unflagged|.unflagged = {repos: [{repo: "deanjstone/budget", sha: "20c97eb", key: "deanjstone/budget 20c97eb", new: true}]}|{"unflagged": ["deanjstone/email c377fb4"], "t3_link": null}|{"t3_link":null,"unflagged":["deanjstone/email c377fb4","deanjstone/budget 20c97eb"]}|tick-prep: unflagged'
  'stale_flag|.stale_flag = {repos: [{repo: "deanjstone/budget", flag_sha: "aaaaaaaa", sha: "20c97eb", key: "deanjstone/budget aaaaaaaa 20c97eb", new: true}]}|{"stale_flag": ["deanjstone/email c377fb4 20c97eb"], "t3_link": null}|{"stale_flag":["deanjstone/email c377fb4 20c97eb","deanjstone/budget aaaaaaaa 20c97eb"],"t3_link":null}|tick-prep: stale_flag'
  'hygiene_answered|.hygiene_answered = {batches: [{issue: "acme-org/example_conf#1820", url: "u", answered_at: "2026-11-29T00:28:00Z", applied_at: null, key: "acme-org/example_conf#1820 2026-11-29T00:28:00Z", new: true}]}|{"hygiene_answered": ["acme-org/example_conf#1799 2026-11-20T01:00:00Z"], "t3_link": null}|{"hygiene_answered":["acme-org/example_conf#1799 2026-11-20T01:00:00Z","acme-org/example_conf#1820 2026-11-29T00:28:00Z"],"t3_link":null}|-'
  'security_alerts|.security_alerts = {alerts: [{key: "acme/widgets GHSA-aaaa-bbbb-cccc", new: true}, {key: "acme/old GHSA-zzzz-zzzz-zzzz", new: false}], truncated: 0}|{"security_alerts": ["acme/old GHSA-zzzz-zzzz-zzzz"], "t3_link": null}|{"security_alerts":["acme/old GHSA-zzzz-zzzz-zzzz","acme/widgets GHSA-aaaa-bbbb-cccc"],"t3_link":null}|-'
  'overnight|.overnight = {date: "2026-11-09", key: "overnight 2026-11-09", due: true, new: true}|{"overnight": ["overnight 2026-11-08"], "overnight_at": "2026-11-08T20:00:00Z", "t3_link": null}|{"overnight":["overnight 2026-11-08","overnight 2026-11-09"],"overnight_at":"2026-11-09T04:00:00Z","t3_link":null}|tick-prep: overnight'
)

@test "wake.seen per kind: a woken order adds its keys, keeping those already there, and an order that did not wake leaves the record alone (example_conf#1379, #1428, #1510, #1516, #1655, #1662, #1824, #1910)" {
  local row kind set_filter seed expected log_line
  for row in "${wake_kind_rows[@]}"; do
    IFS='|' read -r kind set_filter seed expected log_line <<< "$row"

    prep_stub; work_order false '[]'
    jq "$set_filter" "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
    "$SCRIPT" direction > "$STUB/out" 2>&1
    [ ! -e "$(wake_seen_file)" ] || { echo "$kind: did not wake, but wake.seen was written"; return 1; }

    prep_stub; work_order true "[\"$kind\"]"
    jq "$set_filter" "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
    echo "$seed" > "$(wake_seen_file)"
    "$SCRIPT" direction > "$STUB/out" 2>&1
    [ "$(jq -S -c . "$(wake_seen_file)")" = "$expected" ] || { echo "$kind: wake.seen is $(jq -S -c . "$(wake_seen_file)")"; return 1; }
    [ "$(stat -c %a "$(wake_seen_file)")" = 600 ] || { echo "$kind: wake.seen is not mode 600"; return 1; }
    [ "$log_line" = - ] || grep -qF "$log_line" "$STUB/out" || { echo "$kind: no '$log_line' line"; return 1; }
    rm -f "$(wake_seen_file)"
  done
}

@test "overnight: an order whose overnight entry is not due leaves the overnight record alone (example_conf#1510)" {
  prep_stub; work_order true '["hygiene_due"]'
  jq '.overnight = {date: "2026-11-09", key: "overnight 2026-11-09", due: false, new: false}' "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(jq -r '.overnight // "none"' "$(wake_seen_file)")" = none ]
}

@test "overnight: the day key also goes to the shared record both hosts see, and a failure to write it only logs (example_conf#1510)" {
  export TICK_PREP_OVERNIGHT_SEEN="$HOME/overnight.shared"
  export LOOP_WAKE_HOST=exhosta
  prep_stub; work_order true '["overnight"]'
  jq '.overnight = {date: "2026-11-09", key: "overnight 2026-11-09", due: true, new: true}' "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$HOME/overnight.shared")" = "overnight 2026-11-09" ]
  [ "$(stat -c %a "$HOME/overnight.shared")" = 600 ]
  rm -f "$HOME/overnight.shared"
  mkdir "$HOME/overnight.shared"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q "could not record 'overnight 2026-11-09' in the shared overnight record" "$STUB/out"
  grep -q 'overnight 2026-11-09' "$(wake_seen_file)"
}

@test "overnight: an order with nothing due leaves the shared record alone" {
  export TICK_PREP_OVERNIGHT_SEEN="$HOME/overnight.shared"
  export LOOP_WAKE_HOST=exhosta
  prep_stub; work_order true '["hygiene_due"]'
  jq '.overnight = {date: "2026-11-09", key: "overnight 2026-11-09", due: false, new: false}' "$STUB/work-order.json" > "$STUB/order.tmp" && mv "$STUB/order.tmp" "$STUB/work-order.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -e "$HOME/overnight.shared" ]
}
