#!/usr/bin/env bats
#
# More of the hooks/loop-wake.sh tests (example_conf#778), split from loop_wake.bats by
# example_conf#1365. The stubs and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash
load test_helper.bash
load charter_helper.bash

@test "host_caps: afk.json carries the directives' host_caps and the posted body does not" {
  directives $'version: 8\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '{"exhosta": 1, "hstb": 2}' ]
  [ "$(python3 -c 'import json,sys; print("host_caps" in json.load(open(sys.argv[1])))' "$STUB/body.afk.json")" = False ]
}

@test "host_caps: a single host is carried as it stands" {
  directives $'version: 8\nmax_slots: 3\nhost_caps:\n  exhosta: 1'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '{"exhosta": 1}' ]
}

@test "host_caps: omitted from afk.json when the directives set none" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '"<absent>"' ]
}

@test "host_caps: only the afk file carries them" {
  directives $'version: 8\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '{"exhosta": 1, "hstb": 2}' ]
  [ "$(saved_host_caps direction)" = '"<absent>"' ]
}

# Time-boxed overrides (example_conf#1096): the effective max_slots and host_caps reach
# the woken tick as slot_cap and host_caps in afk.json. An expired entry is ignored.

@test "overrides: a live max_slots override lowers slot_cap" {
  directives $'version: 11\nmax_slots: 3\noverrides:\n  - {key: max_slots, value: 1, until: "2099-01-01T00:00:00+11:00", reason: "Owner: one slot"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = '1' ]
}

@test "overrides: an expired max_slots override leaves slot_cap at the base" {
  directives $'version: 11\nmax_slots: 3\noverrides:\n  - {key: max_slots, value: 1, until: "2020-01-01T00:00:00+11:00", reason: "Owner: one slot"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_cap)" = '3' ]
}

@test "overrides: a live host_caps override merges over the base per host" {
  directives $'version: 11\nmax_slots: 3\nhost_caps:\n  hstb: 2\n  exhosta: 1\noverrides:\n  - {key: host_caps, value: {hstb: 0}, until: "2099-01-01T00:00:00+11:00", reason: "Owner: HSTC offline"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '{"exhosta": 1, "hstb": 0}' ]
}

@test "overrides: an expired host_caps override is ignored" {
  directives $'version: 11\nmax_slots: 3\nhost_caps:\n  hstb: 2\noverrides:\n  - {key: host_caps, value: {hstb: 0}, until: "2020-01-01T00:00:00+11:00", reason: "Owner: HSTC offline"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(saved_host_caps afk)" = '{"hstb": 2}' ]
}

@test "overrides: the posted directives version is untouched by an override" {
  directives $'version: 11\nmax_slots: 3\noverrides:\n  - {key: max_slots, value: 1, until: "2099-01-01T00:00:00+11:00", reason: "Owner: one slot"}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk directives_version)" = '"11"' ]
}

# reserve_percent (example_conf#871): the directives' share of the week the budget
# ladder holds back. The run posts it when the directives set it and omits it
# otherwise, and posts again without it to a loop-state that does not know it.

@test "reserve_percent: posted to loop-state when the directives set it, omitted when they do not" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk reserve_percent)" = '"<absent>"' ]
  directives $'version: 9\nmax_slots: 3\nreserve_percent: 5'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk reserve_percent)" = '5' ]
  [ "$(body_of direction reserve_percent)" = '5' ]
  directives $'version: 10\nmax_slots: 3\nreserve_percent: 12.5'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk reserve_percent)" = '12.5' ]
}

@test "reserve_percent: a loop-state that predates it answers 400, so the run posts again without it and carries on" {
  directives $'version: 9\nmax_slots: 3\nreserve_percent: 5'
  budget 61.5 "\"$RESETS\"" 1.2
  echo '{"error": "✖ Unrecognized key: \"reserve_percent\""}' > "$STUB/reject_reserve"
  answer '{"wake": true, "reason": "free_slot", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/roles_posted")" -eq 4 ]
  [ "$(body_of direction reserve_percent)" = '"<absent>"' ]
  [ "$(body_of afk reserve_percent)" = '"<absent>"' ]
  [ "$(body_of afk weekly_used_percent)" = '61.5' ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ ! -s "$STUB/notify.log" ]
}

@test "reserve_percent: a non-numeric value in the directives is not posted" {
  directives $'version: 9\nmax_slots: 3\nreserve_percent: lots'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk reserve_percent)" = '"<absent>"' ]
}

@test "reserve_percent: the retry strips only the keys the 400 names" {
  directives $'version: 9\nmax_slots: 3\nreserve_percent: 5'
  budget 61.5 "\"$RESETS\"" 1.2
  echo '{"error": "✖ Unrecognized key: \"reserve_percent\""}' > "$STUB/reject_reserve"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(body_of afk weekly_used_percent)" = '61.5' ]
  [ "$(body_of afk weekly_resets_at)" = "\"$RESETS\"" ]
}

@test "compact: below 250k nothing is sent and the thread is not even read, but context_tokens is saved to direction.json" {
  context 249999
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  [ ! -e "$(compact_state)" ]
  python3 - "$HOME/.argus/loop-wake" <<'PY'
import json, os, sys
d = json.load(open(os.path.join(sys.argv[1], "direction.json")))
assert d["context_tokens"] == 249999, d
assert "context_tokens" not in json.load(open(os.path.join(sys.argv[1], "afk.json"))), "afk"
PY
}

@test "compact: no context reading sends nothing and saves no context_tokens" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  python3 -c 'import json,sys; assert "context_tokens" not in json.load(open(sys.argv[1]))' "$HOME/.argus/loop-wake/direction.json"
}

@test "compact: at 250k with the thread idle sends exactly /compact to the direction thread, records it and logs it" {
  context 250000
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
  grep -q 'sent /compact to thread-direction-hstb at 250000 context tokens' "$STUB/out"
  grep -q 'compact' "$HOME/.argus/loop-wake/events.log"
  [ "$(cat "$(compact_state)")" -gt 1700000000 ]
  [ ! -s "$STUB/notify.log" ]
}

@test "compact: over 250k with a turn active sends nothing" {
  context 455264
  busy_thread
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ -e "$STUB/t3.show.log" ]
  [ ! -e "$(compact_state)" ]
  grep -q 'turn is active' "$STUB/out"
}

@test "compact: one sent within the last 30 min is not repeated, one older is" {
  context 300000
  date +%s | awk '{print $1 - 600}' > "$(compact_state)"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  date +%s | awk '{print $1 - 1900}' > "$(compact_state)"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
}

@test "compact: a second run straight after the send does not send again" {
  context 300000
  "$SCRIPT" direction > "$STUB/out" 2>&1
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "compact: with a wake, /compact goes first and the tick prompt after it, so the tick runs on the compacted thread" {
  context 300000
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(sed -n 1p "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
  [ "$(sed -n 2p "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 2 ]
}

@test "compact: with no wake it still sends, which is the point (no tick had run for 9 hours)" {
  context 300000
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
  [ "$(posted)" = "afk,direction" ]
}

@test "compact: a failed /compact send still sends the tick, pushes once, exits 1 and is not recorded as sent" {
  context 300000
  touch "$STUB/t3_fails_compact"
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  local code=0
  "$SCRIPT" direction > "$STUB/out" 2>&1 || code=$?
  [ "$code" -eq 1 ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  grep -q 'compact' "$STUB/notify.log"
  [ ! -e "$(compact_state)" ]
}

@test "compact: a thread that cannot be read sends no /compact, still sends the tick and pushes once" {
  context 300000
  touch "$STUB/t3_show_fails"
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  local code=0
  "$SCRIPT" direction > "$STUB/out" 2>&1 || code=$?
  [ "$code" -eq 1 ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ "$(grep -c . "$STUB/notify.log")" -eq 1 ]
  [ ! -e "$(compact_state)" ]
}

@test "compact: --dry-run reports the context against the threshold and sends, reads and writes nothing" {
  context 300000
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  [ ! -e "$(compact_state)" ]
  grep -q 'context 300000' "$STUB/out"
}

@test "compact: LOOP_WAKE_COMPACT_AT and LOOP_WAKE_COMPACT_COOLDOWN move the threshold and the gap" {
  context 120000
  LOOP_WAKE_COMPACT_AT=100000 "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
  date +%s | awk '{print $1 - 120}' > "$(compact_state)"
  LOOP_WAKE_COMPACT_AT=100000 LOOP_WAKE_COMPACT_COOLDOWN=60 "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 2 ]
}

@test "compact: the charter's Budget section says loop-wake sends it and Aquila's step 22 is the fallback, at the same 250k" {
  local charter
  charter="$(charter_with_docs)"
  grep -q 'loop-wake.*sends.*`/compact`' "$charter"
  grep -q 'fallback' "$charter"
  grep -q 'COMPACT_AT:-250000' "$REPO_ROOT/hooks/loop-wake.sh"
}

@test "no lease: a standby answered primary_alive on both roles gets no /compact, and its context is not even read" {
  context 836709
  non_holder primary_alive
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  [ ! -e "$(compact_state)" ]
  python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["context_tokens"] == 836709' "$HOME/.argus/loop-wake/direction.json"
}

@test "no lease: not_holder (a HSTB thread that lost both leases) gets no /compact either" {
  context 300000
  non_holder not_holder
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
}

@test "no lease: one role a non-holder and the other answering for a holder still compacts" {
  context 300000
  echo '{"wake": false, "reason": "primary_alive", "recorded": false}' > "$STUB/answer.direction.json"
  echo '{"wake": false, "reason": "quiet", "recorded": true}' > "$STUB/answer.afk.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
}

@test "no lease: a wake answered failover, standby_cadence or drain still gets /compact first and the tick after" {
  local reason
  for reason in failover standby_cadence drain; do
    rm -f "$STUB/t3.log" "$(compact_state)"
    context 300000
    answer "{\"wake\": true, \"reason\": \"$reason\", \"recorded\": false}"
    "$SCRIPT" direction > "$STUB/out" 2>&1
    [ "$(sed -n 1p "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ] || { echo "$reason: no /compact"; return 1; }
    [ "$(sed -n 2p "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ] || { echo "$reason: no tick"; return 1; }
  done
}

@test "no lease: a work order that needs the model does not tick a non-holder, and leaves the wave-check time for the holder's tick" {
  prep_stub; work_order true '["wave_check"]'
  echo 2026-11-09T03:00:00Z > "$(since_file)"
  context 300000
  non_holder primary_alive
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ "$(cat "$(since_file)")" = 2026-11-09T03:00:00Z ]
  grep -q 'no wake' "$STUB/out"
}

@test "no lease: a work order that needs the model still ticks when loop-state answers a drain wake" {
  prep_stub; work_order true '["wave_check"]'
  answer '{"wake": true, "reason": "drain", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ "$(cat "$(since_file)")" = 2026-11-09T04:00:00Z ]
}

@test "stale context: a reading taken before the last /compact was sent does not trigger another, one taken after does" {
  date +%s | awk '{print $1 - 1900}' > "$(compact_state)"
  context_at -2000
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/t3.show.log" ]
  grep -q 'before the last /compact' "$STUB/out"
  context_at -60
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
}

@test "stale context: a figure with no request after the last compaction boundary is the old context, so no /compact" {
  echo '{"window_used_percent": 42, "context_tokens": 836709, "compaction": {"at": "2026-11-09T03:12:00.000Z", "pre_tokens": 836709, "post_tokens": 19873, "floor_tokens": null}, "errors": []}' > "$STUB/budget.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$(compact_state)" ]
  grep -q 'no request since the last compaction' "$STUB/out"
}

@test "stale context: a compaction whose floor is known leaves the reading live, so a high floor still compacts" {
  echo '{"window_used_percent": 42, "context_tokens": 300000, "compaction": {"at": "2026-11-09T03:12:00.000Z", "pre_tokens": 836709, "post_tokens": 19873, "floor_tokens": 290000}, "errors": []}' > "$STUB/budget.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb /compact" ]
}

@test "stale context: a reading with no context_at, as an older budget-signals gives, falls back to the cooldown alone" {
  context 300000
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}
