#!/usr/bin/env bats
#
# hooks/loop-wake.sh settles a routine wake in script when tick-prep says the work order needs no
# model (example_conf#1624). The check is posted with settled_in_script (argus#265): loop-state
# records it as a client tick and answers wake: false, so no tick prompt and no webhook go out.
# A work order that needs the model, a loop-state wake that is not routine, a tick-prep failure
# and a loop-state that predates the field all still reach the model. The stubs are in
# loop_wake_helper.bash.

load loop_wake_helper.bash

# config#2467: loop-state opens the wake on a post without the flag; only a safe reason is then
# settled by a second post with settled_in_script, which must settle that same wake.

# settled <reason>: the second post's answer, as loop-state settles it.
settled() {
  echo "{\"wake\": false, \"reason\": \"settled:$1\", \"recorded\": true}" > "$STUB/answer.settled.json"
}

# direction_posts: how many POSTs the direction role made this run.
direction_posts() {
  grep -c '^direction$' "$STUB/roles_posted"
}

@test "a safe-only list is opened by a first post, then settled by a second post with settled_in_script" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_started,slot_awaiting_ci", "recorded": false}'
  settled 'changed:slot_started,slot_awaiting_ci'
  run_wake
  [ "$(direction_posts)" -eq 2 ]
  [ "$(body_of direction settled_in_script)" = true ]
}

@test "a safe-only list settled by the second post sends no tick prompt and no webhook" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_awaiting_ci", "recorded": false}'
  settled 'changed:slot_awaiting_ci'
  run_wake
  [ ! -s "$STUB/t3.log" ]
  [ ! -e "$STUB/hook.calls" ]
}

@test "free_slot wakes the model and is not settled" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "free_slot", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "pending_approvals wakes the model and is not settled" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "pending_approvals", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "outage_opened wakes the model and is not settled" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "outage_opened", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "changed:needs_owner wakes the model and is not settled" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:needs_owner", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a mixed list with one owner-relevant reason wakes the model" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_started,needs_owner", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "an unknown reason wakes the model and is not settled" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:something_new", "recorded": false}'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a second post that does not settle the wake wakes the model" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_started", "recorded": false}'
  echo '{"wake": true, "reason": "changed:slot_started", "recorded": false}' > "$STUB/answer.settled.json"
  run_wake
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a failed second post wakes the model" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_started", "recorded": false}'
  settled 'changed:slot_started'
  touch "$STUB/settled_fails"
  run_wake
  [ "$(direction_posts)" -eq 2 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a loop-state that predates settled_in_script refuses the second post and the model is woken" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "changed:slot_started", "recorded": false}'
  echo '{"error": "Unrecognized key: \"settled_in_script\""}' > "$STUB/reject_settled"
  run_wake
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a work order that needs the model is never settled" {
  prep_stub; work_order true '["awaiting_ci_done"]'
  answer '{"wake": true, "reason": "changed:slot_started", "recorded": false}'
  settled 'changed:slot_started'
  run_wake
  [ "$(direction_posts)" -eq 1 ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a work order that needs the model is not posted as settled" {
  prep_stub; work_order true '["awaiting_ci_done"]'
  answer '{"wake": true, "reason": "changed:slots", "recorded": false}'
  run_wake
  [ "$(body_of direction settled_in_script)" = '"<absent>"' ]
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

@test "a failed tick-prep is not settled in script" {
  prep_stub; work_order false '[]'; touch "$STUB/prep_fails"
  answer '{"wake": true, "reason": "changed:slots", "recorded": false}'
  run_wake || true
  [ "$(body_of direction settled_in_script)" = '"<absent>"' ]
}

@test "a loop-state wake that is not settled still reaches the model when the order needs none" {
  prep_stub; work_order false '[]'
  answer '{"wake": true, "reason": "heartbeat", "recorded": false}'
  run_wake
  [ "$(grep -c . "$STUB/t3.log")" -eq 1 ]
}

