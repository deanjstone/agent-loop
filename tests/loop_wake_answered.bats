#!/usr/bin/env bats
#
# hooks/loop-wake.sh checks that a webhook wake took effect (example_conf#1639). On 23 Nov 2026 at 09:32
# AEDT the homelab standby was woken for a failover: loop-wake POSTed the tick webhook and got HTTP 202, but
# the T3 server on homelab restarted for an update one second later (09:32:22), so the relay found the origin
# down and the delivery was lost. No run started, the leases stayed on WSL2, and nothing noticed. A 2xx is the
# relay accepting the POST, not a run starting. The run now reads the thread's run count before the POST and
# looks for a higher one afterwards: with none inside LOOP_WAKE_ANSWER_WAIT it posts once more, and with none
# after that it logs `wake_unanswered`, pushes once and leaves the tick unrecorded so the next poll wakes again.
# The stubs and helpers are in loop_wake_helper.bash.

load loop_wake_helper.bash

HOOK_URL='https://hook.test/webhooks/SECRET-webhook-token-0123456789'

setup_answered() {
  (umask 077 && printf '%s\n' "$HOOK_URL" >"$HOME/.argus/loop-wake/tick-webhook.url")
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  export LOOP_WAKE_ANSWER_WAIT=0 LOOP_WAKE_ANSWER_POLL=0
  show_runs 5
}

# show_runs <n>: the thread has run <n> times before the first POST (the default answer).
show_runs() {
  printf '{"thread": {"threadId": "thread-direction-wsl2", "status": "completed", "activeRunId": null, "runCount": %s}, "messages": []}\n' "$1" \
    > "$STUB/thread_show.json"
}

# after_posts <posts> <runs>: once the webhook has been POSTed <posts> times the thread shows <runs> runs.
after_posts() {
  printf '{"thread": {"threadId": "thread-direction-wsl2", "status": "running", "activeRunId": "run:x", "runCount": %s}, "messages": []}\n' "$2" \
    > "$STUB/thread_show.after.$1.json"
}

posts() { grep -c . "$STUB/hook.calls" 2>/dev/null || echo 0; }
events() { cat "$HOME/.argus/loop-wake/events.log"; }
pushes() { grep -c 'Aquila wake unanswered\|wake_unanswered' "$STUB/notify.log" 2>/dev/null || true; }

@test "answered: a run that started after the POST needs no retry and logs no wake_unanswered" {
  setup_answered
  after_posts 1 6
  run_wake
  [ "$(posts)" -eq 1 ]
  grep -q 'tick sent webhook' <(events)
  ! grep -q wake_unanswered <(events)
  [ ! -e "$STUB/notify.log" ]
  [ -e "$HOME/.argus/loop-wake/direction.tick" ]
}

@test "answered: the run count is read before the POST, so a run that started earlier does not count" {
  setup_answered
  run_wake
  [ "$(posts)" -eq 2 ]
  grep -q wake_unanswered <(events)
}

@test "unanswered: a lost delivery (no new run) is POSTed once more, and a run after the retry answers it" {
  setup_answered
  after_posts 2 6
  run_wake
  [ "$(posts)" -eq 2 ]
  grep -q 'webhook re-posted' <(events)
  ! grep -q wake_unanswered <(events)
  [ ! -e "$STUB/notify.log" ]
  [ -e "$HOME/.argus/loop-wake/direction.tick" ]
}

@test "unanswered: a T3 server that is down while it restarts is not an answer, and one that is back by the retry is" {
  setup_answered
  touch "$STUB/thread_show.down.1"
  after_posts 2 6
  run_wake
  [ "$(posts)" -eq 2 ]
  ! grep -q wake_unanswered <(events)
}

@test "unanswered: with no run after the retry either it logs wake_unanswered, pushes once and clears the tick record" {
  setup_answered
  run_wake
  [ "$(posts)" -eq 2 ]
  grep -q 'wake_unanswered' <(events)
  [ "$(pushes)" -eq 1 ]
  grep -q 'Aquila wake unanswered' "$STUB/notify.log" || grep -q 'wake_unanswered' "$STUB/notify.log"
  [ ! -e "$HOME/.argus/loop-wake/direction.tick" ]
  [ ! -e "$HOME/.argus/loop-wake/tick-queued" ]
  ! grep -rqF 'SECRET-webhook-token' "$STUB/out" "$STUB/notify.log" "$HOME/.argus/loop-wake/events.log"
}

@test "unanswered: the next poll posts again, because nothing holds the unanswered tick back" {
  setup_answered
  run_wake
  [ "$(posts)" -eq 2 ]
  run_wake
  [ "$(posts)" -eq 4 ]
}

@test "unanswered: a second poll in the same incident pushes nothing more" {
  setup_answered
  run_wake
  run_wake
  [ "$(pushes)" -eq 1 ]
  [ "$(grep -c wake_unanswered <(events))" -ge 2 ]
}

@test "unanswered: an answered wake after an incident clears it, and a later incident pushes again" {
  setup_answered
  run_wake
  [ "$(pushes)" -eq 1 ]
  show_runs 8
  after_posts 3 9
  run_wake
  grep -q 'wake_unanswered cleared' <(events)
  [ ! -e "$HOME/.argus/loop-wake/wake-unanswered.alerted" ]
  rm -f "$STUB/thread_show.after.3.json" "$HOME/.argus/loop-wake/tick-queued"
  show_runs 9
  run_wake
  [ "$(pushes)" -eq 2 ]
}

@test "unanswered: a thread that cannot be read before the POST skips the check and keeps today's behaviour" {
  setup_answered
  touch "$STUB/t3_show_fails"
  run_wake
  [ "$(posts)" -eq 1 ]
  grep -q 'tick sent webhook' <(events)
  ! grep -q wake_unanswered <(events)
}

@test "unanswered: a thread show with no run count skips the check (a T3 that predates it)" {
  setup_answered
  echo '{"thread": {"threadId": "thread-direction-wsl2", "status": "completed", "activeRunId": null}, "messages": []}' > "$STUB/thread_show.json"
  run_wake
  [ "$(posts)" -eq 1 ]
  ! grep -q wake_unanswered <(events)
}

@test "unanswered: a retry that cannot be sent counts as unanswered, and the run still ends cleanly" {
  setup_answered
  echo 500 > "$STUB/hook_code.2"
  run run_wake
  [ "$status" -eq 0 ]
  [ "$(posts)" -eq 2 ]
  grep -q 'wake_unanswered' <(events)
  [ ! -e "$HOME/.argus/loop-wake/direction.tick" ]
}

@test "unanswered: a wake nobody asked for (quiet answer) neither posts nor checks" {
  setup_answered
  answer '{"wake": false, "reason": "primary_alive", "recorded": false}'
  run_wake
  [ ! -e "$STUB/hook.calls" ]
  ! grep -q wake_unanswered <(events)
}

@test "unanswered: the push goes through brrr on a host with no LOOP_WAKE_NOTIFY_CMD" {
  setup_answered
  unset LOOP_WAKE_NOTIFY_CMD
  cat > "$STUB/brrr-notify" <<BR
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STUB/brrr.log"
BR
  chmod +x "$STUB/brrr-notify"
  LOOP_WAKE_HOST=homelab run_wake
  [ "$(grep -c 'wake unanswered' "$STUB/brrr.log")" -eq 1 ]
  grep -q -- '--level active' "$STUB/brrr.log"
  grep -q 'direction: failover' "$STUB/brrr.log" || grep -q 'homelab' "$STUB/brrr.log"
}
