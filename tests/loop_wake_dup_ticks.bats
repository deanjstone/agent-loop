#!/usr/bin/env bats
#
# hooks/loop-wake.sh sends no tick prompt while an earlier one is still queued or running
# (example_conf#1394). Overnight on 14-15 Nov 2026 about 30 identical ticks queued behind
# long turns, and on 15 Nov two ticks ran back to back at 08:50 and 08:51 AEDT. The stubs
# and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash

tick_state() { echo "$HOME/.argus/loop-wake/direction.tick"; }

wake_afk() { answer '{"wake": true, "reason": "free_slot", "recorded": false}'; }

@test "dup ticks: a busy thread with no tick pending (an owner turn) still gets one tick queued" {
  busy_thread
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  [ -e "$(tick_state)" ]
}

# A tick this script sent stays on record until a poll sees the thread idle. When the tick ran and
# finished between two polls and an owner turn is running at the next one, the thread is busy but no
# tick is outstanding (example_conf#1567): the skip left finished awaiting_ci slots waiting a full
# poll, 10 minutes on HSTB. The messages show which turn is active: only a tick prompt in the
# messages of the active run or a later one means a tick is waiting or running.
turn() { printf '{"role": "user", "runId": "run:thread:t:ordinal:%s", "text": "%s"}' "$1" "$2"; }
show_turns() {
  echo "{\"thread\": {\"threadId\": \"thread-direction-hstb\", \"status\": \"running\", \"activeRunId\": \"run:thread:t:ordinal:$1\"}, \"messages\": [$2]}" > "$STUB/thread_show.json"
}

@test "dup ticks: the tick finished and an owner turn is running, so the next wake sends and tick-prep runs" {
  prep_stub
  work_order false '[]'
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 7 "$(turn 6 "$DIRECTION_PROMPT"), $(turn 7 'Check threads that are idle')"
  work_order true '["awaiting_ci_done"]'
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 2 ]
  [ "$(grep -c . "$STUB/prep.log")" -eq 2 ]
  ! grep -q 'tick skipped' "$STUB/out2"
}

@test "dup ticks: a nudge running after the finished tick is not a tick either" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 8 "$(turn 6 "$DIRECTION_PROMPT"), $(turn 8 '[afk-nudge] owner/repo#1 complete')"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 2 ]
}

@test "dup ticks: the tick is the active run, so the next wake is skipped" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 7 "$(turn 6 'Check threads'), $(turn 7 "$DIRECTION_PROMPT")"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  grep -q 'tick skipped: one queued' "$STUB/out2"
}

@test "dup ticks: the tick is queued behind an owner turn, so the next wake is skipped" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 7 "$(turn 7 'Check threads'), $(turn 8 "$DIRECTION_PROMPT")"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  grep -q 'tick skipped: one queued' "$STUB/out2"
}

@test "dup ticks: an active run missing from the messages read is held back, as before" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 7 "$(turn 3 'older owner turn')"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  grep -q 'tick skipped: one queued' "$STUB/out2"
}

@test "dup ticks: a webhook tick never shows in the thread, so a busy thread still holds it back" {
  printf 'https://hook.example.test/abc\n' > "$HOME/.argus/loop-wake/tick-webhook.url"
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  show_turns 7 "$(turn 7 'Check threads that are idle')"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out2"
}

@test "dup ticks: a pending record older than LOOP_WAKE_TICK_PENDING_MAX is stale and the tick is sent" {
  busy_thread
  wake_afk
  date +%s | awk '{print $1 - 7300}' > "$(tick_state)"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  [ "$(cat "$(tick_state)")" -gt "$(date +%s | awk '{print $1 - 100}')" ]
}

# example_conf#1569: a skipped tick used to leave work-order.json untouched, so a tick that was
# nearly always queued ran on an order 35-37 minutes old and missed a verified close. The order is now
# refreshed on every poll, whether or not a tick is queued, and the wake that is skipped merges into the
# tick (tick-wake.merged), which re-reads the order: at its start if it is still queued, at its end
# (`tick-read.sh --end`) if it is running.
@test "dup ticks: a skipped tick still runs tick-prep, saves the fresh work order and moves the wave-check time" {
  prep_stub
  work_order false '[]'
  busy_thread
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  state="$HOME/.argus/loop-wake"
  work_order true '["wave_check"]'
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out2"
  [ "$(jq -r .needs_model "$state/work-order.json")" = true ]
  [ "$(grep -c . "$STUB/prep.log")" -eq 2 ]
  [ "$(cat "$state/wave-check.since")" = "2026-11-09T04:00:00Z" ]
}

@test "dup ticks: a wake skipped for a queued tick is recorded as merged for that tick" {
  busy_thread
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -e "$HOME/.argus/loop-wake/tick-wake.merged" ]
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(grep -c . "$HOME/.argus/loop-wake/tick-wake.merged")" -eq 1 ]
}

@test "dup ticks: a send marks the tick queued, so a tick-webhook-post wake right after merges" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ -s "$HOME/.argus/loop-wake/tick-queued" ]
}

@test "dup ticks: a tick that tick-read.sh has started (tick-running) holds the next wake back even on an idle-looking thread" {
  wake_afk
  date +%s > "$HOME/.argus/loop-wake/tick-running"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  grep -q 'tick skipped: one queued' "$STUB/out"
  [ "$(grep -c . "$HOME/.argus/loop-wake/tick-wake.merged")" -eq 1 ]
}

@test "dup ticks: a thread seen idle clears the queued and running markers, and the wake sends" {
  wake_afk
  date +%s > "$HOME/.argus/loop-wake/tick-running"
  date +%s > "$HOME/.argus/loop-wake/tick-queued"
  : > "$(tick_state)"
  date +%s > "$(tick_state)"
  echo '{"thread": {"threadId": "thread-direction-hstb", "status": "completed", "activeRunId": null}, "messages": []}' > "$STUB/thread_show.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
}

@test "dup ticks: a webhook wake marks the tick queued, and the wakes after it post nothing" {
  printf 'https://hook.example.test/abc\n' > "$HOME/.argus/loop-wake/tick-webhook.url"
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ -s "$HOME/.argus/loop-wake/tick-queued" ]
  for _ in 1 2 3; do "$SCRIPT" direction > "$STUB/out2" 2>&1; done
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  [ "$(grep -c . "$HOME/.argus/loop-wake/tick-wake.merged")" -eq 3 ]
}

@test "dup ticks: loop-state is still asked and the role files are still refreshed when the tick is skipped" {
  busy_thread
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  : > "$STUB/roles_posted"
  rm -f "$HOME/.argus/loop-wake/afk.json"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ "$(posted)" = "afk,direction" ]
  [ -s "$HOME/.argus/loop-wake/afk.json" ]
}

@test "dup ticks: a thread that cannot be read does not hold the tick back" {
  wake_afk
  touch "$STUB/t3_show_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
}

@test "dup ticks: a failed tick send leaves no pending record" {
  wake_afk
  touch "$STUB/t3_fails"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [ ! -e "$(tick_state)" ]
}

@test "dup ticks: a quiet run sends no tick and writes no pending record" {
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$(tick_state)" ]
}

@test "dup ticks: a dry run neither reads the thread nor writes the record" {
  busy_thread
  wake_afk
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -e "$STUB/t3.show.log" ]
  [ ! -e "$(tick_state)" ]
}
