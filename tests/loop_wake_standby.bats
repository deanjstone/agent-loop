#!/usr/bin/env bats
#
# hooks/loop-wake.sh on exhosta finds or makes the standby's thread when it wakes it for a failover
# or a drain (example_conf#1556, owner, 21 Nov 2026). The thread that direction.thread names may have
# been settled, archived or deleted since the last wake (the standby 00000000 was settled at 07:43 AEDT
# on 21 Nov while the file still named it). The run asks envs/homelab/scripts/t3-open-thread.sh, which
# keeps a live thread, else unsettles the thread titled `Aquila 🏠 <D Mon>` (today, Sydney), else creates
# one with that title. The stub of that script and the other stubs are in loop_wake_helper.bash.

load loop_wake_helper.bash

# The helper's own setup under another name, then the exhosta host these tests all run as.
eval "$(declare -f setup | sed '1s/^setup/helper_setup/')"

setup() {
  helper_setup
  export LOOP_WAKE_HOST=exhosta
  TODAY="$(TZ=Australia/Sydney LC_ALL=C date '+%-d %b')"
  TITLE="Aquila 🏠 $TODAY"
}

thread_file() { head -n1 "$HOME/.argus/loop-wake/direction.thread"; }
sends() {
  [ -f "$STUB/t3.log" ] || { echo 0; return 0; }
  grep -c '^thread send' "$STUB/t3.log" || true
}

@test "standby: a failover wake asks the helper to keep the named thread or find today's, and sends the tick" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  [ -f "$STUB/open-thread.log" ]
  line="$(cat "$STUB/open-thread.log")"
  [[ "$line" == *"--title $TITLE"* ]]
  [[ "$line" == *"--keep-thread thread-direction-hstb"* ]]
  [[ "$line" == *"--reuse"* ]]
  [[ "$line" == *"--project $HOME/aquila"* ]]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
}

@test "standby: the title is Aquila 🏠 and the Sydney date, day without a zero, month abbreviated" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  [[ "$TITLE" =~ ^Aquila\ 🏠\ [1-9][0-9]?\ [A-Z][a-z]{2}$ ]]
  grep -qF -- "--title $TITLE " "$STUB/open-thread.log"
}

@test "standby: a drain wake does the same" {
  answer '{"wake": true, "reason": "drain", "recorded": false}'
  run_wake
  [ -f "$STUB/open-thread.log" ]
  [ "$(sends)" -eq 1 ]
}

@test "standby: a thread that was unsettled and reused becomes direction.thread, and the tick goes to it" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  printf 'reused\t%s\tthread-today\n' "$TITLE" > "$STUB/open-thread.out"
  run_wake
  [ "$(thread_file)" = "thread-today" ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-today $DIRECTION_PROMPT" ]
  grep -q 'tick sent thread-today' "$HOME/.argus/loop-wake/events.log"
  grep -q 'thread-today' "$STUB/out"
}

@test "standby: a thread the helper created already carries the tick, so no second prompt is sent" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  printf 'created\t%s\tthread-new\n' "$TITLE" > "$STUB/open-thread.out"
  run_wake
  [ "$(thread_file)" = "thread-new" ]
  [ "$(sends)" -eq 0 ]
  [[ "$(cat "$STUB/open-thread.log")" == *"--prompt-file"* ]]
  [ "$(cat "$HOME/.argus/loop-wake/direction.tick")" -gt 1700000000 ]
  grep -q 'tick sent thread-new' "$HOME/.argus/loop-wake/events.log"
}

@test "standby: the prompt the helper launches with is the tick prompt" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  cat > "$STUB/open-thread" <<EOF
#!/usr/bin/env bash
prev=""
for a in "\$@"; do [ "\$prev" = "--prompt-file" ] && cat "\$a" > "$STUB/prompt.seen"; prev="\$a"; done
printf 'created\t%s\tthread-new\n' "$TITLE"
EOF
  run_wake
  [ "$(cat "$STUB/prompt.seen")" = "$DIRECTION_PROMPT" ]
}

@test "standby: a thread that is live is kept as it is and the tick goes to it" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  [ "$(thread_file)" = "thread-direction-hstb" ]
  [ "$(sends)" -eq 1 ]
}

@test "standby: a quiet answer never creates, unsettles or looks up anything" {
  non_holder primary_alive
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
  answer '{"wake": false, "reason": "quiet", "recorded": true}'
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
  [ "$(sends)" -eq 0 ]
}

@test "standby: a wake for a standby_cadence or a free slot leaves the thread alone" {
  for reason in standby_cadence free_slot reclaim; do
    answer "{\"wake\": true, \"reason\": \"$reason\", \"recorded\": false}"
    run_wake
    [ ! -f "$STUB/open-thread.log" ] || { echo "case: $reason" >&2; return 1; }
    rm -f "$HOME/.argus/loop-wake/direction.tick"
  done
}

@test "standby: a wake only tick-prep asked for does not look up a thread" {
  prep_stub
  work_order true '["wave_check"]'
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
  [ "$(sends)" -eq 1 ]
}

@test "standby: on HSTB the helper is never called" {
  export LOOP_WAKE_HOST=hstb
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
  [ "$(sends)" -eq 1 ]
}

@test "standby: a dry run asks nothing and creates nothing" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1
  [ ! -f "$STUB/open-thread.log" ]
  [ ! -f "$STUB/t3.log" ]
}

@test "standby: a tick webhook run has no thread to find, so the helper is not called" {
  printf 'https://hook.test/secret\n' > "$HOME/.argus/loop-wake/tick-webhook.url"
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
}

@test "standby: a tick already queued is skipped without touching a thread" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  run_wake
  rm -f "$STUB/open-thread.log"
  busy_thread
  run_wake
  [ ! -f "$STUB/open-thread.log" ]
  grep -q 'tick skipped: one queued' "$STUB/out"
}

@test "standby: when the helper fails the failure is reported once and the tick still goes to the named thread" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  echo 2 > "$STUB/open-thread.rc"
  echo 'T3 rejected the thread (project is archived)' > "$STUB/open-thread.err"
  run_wake || true
  [ "$(thread_file)" = "thread-direction-hstb" ]
  [ "$(cat "$STUB/t3.log")" = "thread send thread-direction-hstb $DIRECTION_PROMPT" ]
  grep -q 'standby thread' "$STUB/notify.log"
  grep -q 'T3 rejected the thread' "$STUB/notify.log"
}

@test "standby: an output the run cannot read is a failure, not a new thread id" {
  answer '{"wake": true, "reason": "failover", "recorded": false}'
  echo 'garbage' > "$STUB/open-thread.out"
  run_wake || true
  [ "$(thread_file)" = "thread-direction-hstb" ]
  grep -q 'standby thread' "$STUB/notify.log"
}
