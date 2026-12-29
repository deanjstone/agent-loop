#!/usr/bin/env bats
#
# hooks/loop-wake.sh alerts when the tick it is holding wakes back for is stuck (example_conf#1747).
# From 03:13 to 05:38 AEDT on 26 Nov 2026 the tick sat on an approval prompt raised by its own
# `gh api -X POST .../assignees`. loop-wake saw a tick already queued and logged "tick skipped: one
# queued" on five polls (03:18 to 05:07) and nothing alerted. With a tick queued the run now reads the
# thread's pending prompts and last activity: a prompt pending past a short grace, or no activity for
# 15 minutes, pushes `tick stuck` once per incident. A `reclaim` wake is never skipped for a queued tick.
# The stubs and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash

state_dir() { echo "$HOME/.argus/loop-wake"; }

wake_afk() { answer '{"wake": true, "reason": "free_slot", "recorded": false}'; }

# iso_ago <seconds>: the UTC time that many seconds ago, as T3 prints updatedAt.
iso_ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z; }

# stuck_thread <pendingRequestCount> <seconds since the last activity>: a thread busy with a turn.
stuck_thread() {
  echo "{\"thread\": {\"threadId\": \"thread-direction-wsl2\", \"status\": \"running\", \"activeRunId\": \"run:1\", \"pendingRequestCount\": $1, \"updatedAt\": \"$(iso_ago "$2")\"}, \"messages\": []}" > "$STUB/thread_show.json"
}

# queue_tick: a tick already sent and still queued, seeded straight into the state the wake keeps
# (direction.tick and tick-queued), so the next polls find one queued without a send.
queue_tick() {
  wake_afk
  date +%s > "$(state_dir)/direction.tick"
  date +%s > "$(state_dir)/tick-queued"
}

# The tick lifecycle as one scenario (example_conf#1394, #1747, #1567): an idle wake sends and records
# the tick; a busy poll with a prompt pending skips and merges the wake into the tick; the stuck
# alert fires once for the incident however many polls follow; the idle thread clears the marker,
# and that same poll sends the next tick.
@test "tick lifecycle: an idle wake sends, a busy poll skips and merges, the stuck alert fires once, clears on idle, and the next wake sends" {
  wake_afk
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-wsl2 $DIRECTION_PROMPT" ]
  [ "$(cat "$(state_dir)/direction.tick")" -gt 1700000000 ]
  grep -q 'tick sent thread-direction-wsl2' "$(state_dir)/events.log"
  [ -s "$(state_dir)/tick-queued" ]

  stuck_thread 1 1200
  for _ in 1 2 3 4 5; do "$SCRIPT" direction > "$STUB/out" 2>&1; done
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  grep -q 'tick skipped: one queued' "$STUB/out"
  [ "$(grep -c 'tick skipped: one queued' "$(state_dir)/events.log")" -eq 5 ]
  [ "$(grep -c . "$(state_dir)/tick-wake.merged")" -eq 5 ]
  grep -q 'tick stuck alert sent' "$(state_dir)/events.log"
  grep -q 'approval prompt.* 20 min' "$STUB/notify.log"
  [ "$(grep -c 'tick stuck' "$STUB/notify.log")" -eq 1 ]
  [ -e "$(state_dir)/tick-stuck.alerted" ]

  echo '{"thread": {"threadId": "thread-direction-wsl2", "status": "completed", "activeRunId": null}, "messages": []}' > "$STUB/thread_show.json"
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ ! -e "$(state_dir)/tick-stuck.alerted" ]
  grep -q 'tick stuck cleared' "$(state_dir)/events.log"
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 2 ]
}

@test "tick stuck: a prompt that has only just appeared is not an alert" {
  queue_tick
  stuck_thread 1 30
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out"
  ! grep -q 'tick stuck' "$STUB/out"
  [ ! -s "$STUB/notify.log" ]
  [ ! -e "$(state_dir)/tick-stuck.alerted" ]
}

@test "tick stuck: no prompt but no activity for 20 minutes alerts" {
  queue_tick
  stuck_thread 0 1200
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out"
  grep -qE 'tick stuck: no activity on .* for 20 min' "$STUB/notify.log"
}

@test "tick stuck: a thread active 5 minutes ago with no prompt is a working tick, not an alert" {
  queue_tick
  stuck_thread 0 300
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out"
  [ ! -s "$STUB/notify.log" ]
}

@test "tick stuck: a stuck tick alerts on a quiet poll too, when no wake is waiting" {
  queue_tick
  answer '{"wake": false, "reason": "quiet", "recorded": true}'
  stuck_thread 1 1200
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c 'tick stuck' "$STUB/notify.log")" -eq 1 ]
}

@test "tick stuck: the incident clears when the thread moves again, and a later one alerts again" {
  queue_tick
  stuck_thread 1 1200
  "$SCRIPT" direction > "$STUB/out" 2>&1
  stuck_thread 0 20
  "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ ! -e "$(state_dir)/tick-stuck.alerted" ]
  grep -q 'tick stuck cleared' "$(state_dir)/events.log"
  stuck_thread 1 1500
  "$SCRIPT" direction > "$STUB/out3" 2>&1
  [ "$(grep -c 'tick stuck' "$STUB/notify.log")" -eq 2 ]
}

@test "tick stuck: an idle thread with a queued marker is not stuck" {
  wake_afk
  date +%s > "$(state_dir)/tick-queued"
  echo "{\"thread\": {\"threadId\": \"thread-direction-wsl2\", \"status\": \"completed\", \"activeRunId\": null, \"pendingRequestCount\": 1, \"updatedAt\": \"$(iso_ago 4000)\"}, \"messages\": []}" > "$STUB/thread_show.json"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/notify.log" ]
}

@test "tick stuck: a thread that reports no pendingRequestCount or updatedAt cannot be called stuck" {
  queue_tick
  busy_thread
  "$SCRIPT" direction > "$STUB/out" 2>&1
  grep -q 'tick skipped: one queued' "$STUB/out"
  [ ! -s "$STUB/notify.log" ]
}

@test "tick stuck: a thread that cannot be read is logged and nothing is pushed" {
  queue_tick
  date +%s > "$(state_dir)/tick-running"
  touch "$STUB/t3_show_fails"
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ ! -s "$STUB/notify.log" ]
}

@test "tick stuck: LOOP_WAKE_TICK_IDLE_MAX and LOOP_WAKE_TICK_PROMPT_GRACE move the limits" {
  queue_tick
  stuck_thread 0 120
  LOOP_WAKE_TICK_IDLE_MAX=60 "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c 'tick stuck' "$STUB/notify.log")" -eq 1 ]
  rm -f "$(state_dir)/tick-stuck.alerted" "$STUB/notify.log"
  stuck_thread 1 100
  LOOP_WAKE_TICK_PROMPT_GRACE=600 "$SCRIPT" direction > "$STUB/out2" 2>&1
  [ ! -s "$STUB/notify.log" ]
}

@test "tick stuck: a dry run reads nothing and alerts nothing" {
  queue_tick
  stuck_thread 1 1200
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -s "$STUB/notify.log" ]
  [ ! -e "$(state_dir)/tick-stuck.alerted" ]
}

# A reclaim wake is the primary taking the lease back (example_conf#1747): skipping it for a queued tick
# left the standby holding the lease behind a tick that was not running.
@test "reclaim: a reclaim wake is sent even while a tick is queued behind a busy thread" {
  queue_tick
  busy_thread
  answer '{"wake": true, "reason": "reclaim", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  ! grep -q 'tick skipped' "$STUB/out"
  grep -q 'reclaim' "$STUB/out"
}

@test "reclaim: a reclaim wake is sent even when the tick-running marker holds ordinary wakes back" {
  wake_afk
  date +%s > "$(state_dir)/tick-running"
  answer '{"wake": true, "reason": "reclaim", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -cF "$DIRECTION_PROMPT" "$STUB/t3.log")" -eq 1 ]
  ! grep -q 'tick skipped' "$STUB/out"
}

@test "reclaim: the tick webhook is posted for a reclaim wake while a tick is queued" {
  printf 'https://hook.example.test/abc\n' > "$(state_dir)/tick-webhook.url"
  wake_afk
  "$SCRIPT" direction > "$STUB/out0" 2>&1
  [ "$(grep -c . "$STUB/hook.calls")" -eq 1 ]
  answer '{"wake": true, "reason": "reclaim", "recorded": false}'
  "$SCRIPT" direction > "$STUB/out" 2>&1
  [ "$(grep -c . "$STUB/hook.calls")" -ge 2 ]
  ! grep -q 'tick skipped' "$STUB/out"
}

@test "reclaim: any other wake reason is still skipped while a tick is queued" {
  queue_tick
  busy_thread
  for reason in free_slot failover drain standby_cadence; do
    answer "{\"wake\": true, \"reason\": \"$reason\", \"recorded\": false}"
    "$SCRIPT" direction > "$STUB/out" 2>&1
    grep -q 'tick skipped: one queued' "$STUB/out"
  done
  [ ! -s "$STUB/t3.log" ]
}
