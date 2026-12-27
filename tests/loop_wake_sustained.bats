#!/usr/bin/env bats
#
# hooks/loop-wake.sh pushes the owner only for a sustained incident (example_conf#1689). On 25 Nov 2026
# four one-off upstream errors (a loop-state 502 during an argus deploy, two GitHub resets/timeouts, one SSH
# refusal) each cleared on the next 20-minute run, and each had already pushed the owner, overnight included.
# The incident now has to last LOOP_WAKE_SUSTAIN_RUNS (default 2) consecutive failed runs; a one-off goes to
# the journal and events.log; a loop-state refusal while a deploy.sh runs is an expected restart and never
# counts; an auth failure and a sustained GATE-STOP still push.
#
# loop_wake_helper.bash sets LOOP_WAKE_SUSTAIN_RUNS=1 for the older files; this one runs the default.

load loop_wake_helper.bash

eval "$(declare -f setup | sed '1s/^setup/helper_setup/')"

setup() {
  helper_setup
  unset LOOP_WAKE_SUSTAIN_RUNS
  cat > "$STUB/brrr-notify" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STUB/brrr.log"
exit 0
EOF2
  chmod +x "$STUB/brrr-notify"
  STATE="$HOME/.argus/loop-wake"
}

pushes() { [ -f "$STUB/notify.log" ] || { echo 0; return 0; }; grep -c . "$STUB/notify.log" || true; }
tickdown() { [ -f "$STUB/brrr.log" ] || { echo 0; return 0; }; grep -c -- '--title Aquila tick down' "$STUB/brrr.log" || true; }
events() { cat "$STATE/events.log" 2>/dev/null; }

@test "sustained: one failed run pushes nothing and is held in events.log" {
  touch "$STUB/curl_fails"
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  events | grep -q 'failure held (run 1 of 2)'
  [[ "$(cat "$STUB/out")" == *"one-off failure"* ]]
  [ -e "$STATE/direction.failing" ]
}

@test "sustained: the second consecutive failed run pushes once and later runs push nothing" {
  touch "$STUB/curl_fails"
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
  grep -q 'loop-state' "$STUB/notify.log"
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
  [[ "$(cat "$STUB/out")" == *"already reported"* ]]
}

@test "sustained: a run that succeeds between two failures resets the count, so neither pushes" {
  touch "$STUB/curl_fails"
  run_wake && return 1
  rm "$STUB/curl_fails"
  run_wake
  [ ! -e "$STATE/direction.failing" ]
  touch "$STUB/curl_fails"
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  events | grep -c 'failure held (run 1 of 2)' | grep -qx 2
}

@test "sustained: a failure from before the change that was already pushed is not pushed again" {
  printf '2026-11-25T00:00:00Z ❌ loop-wake old\n' > "$STATE/direction.failing"
  touch "$STUB/curl_fails"
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
}

@test "sustained: in the owner's quiet hours a one-off is held entirely and a sustained failure still pushes" {
  export LOOP_WAKE_SYDNEY_TIME=03:10
  touch "$STUB/curl_fails"
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
}

@test "sustained: LOOP_WAKE_SUSTAIN_RUNS moves the threshold" {
  export LOOP_WAKE_SUSTAIN_RUNS=3
  touch "$STUB/curl_fails"
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
}

@test "sustained: an auth failure still pushes Aquila tick down on the first run" {
  unset LOOP_WAKE_NOTIFY_CMD
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  [ "$(tickdown)" -eq 1 ]
}

@test "sustained: a GATE-STOP pushes Aquila tick down only once it is sustained" {
  unset LOOP_WAKE_NOTIFY_CMD
  touch "$STUB/gh_fails"
  run_wake && return 1
  [ "$(tickdown)" -eq 0 ]
  [ ! -e "$STATE/dead-tick.alerted" ]
  run_wake && return 1
  [ "$(tickdown)" -eq 1 ]
  grep -- '--title Aquila tick down' "$STUB/brrr.log" | grep -q 'GATE-STOP: needs:owner listing failed'
  run_wake && return 1
  [ "$(tickdown)" -eq 1 ]
}

@test "expected restart: a loop-state 502 while a deploy runs never pushes, however many runs" {
  printf '#!/bin/sh\nexit 0\n' > "$STUB/deploying"; chmod +x "$STUB/deploying"
  export LOOP_WAKE_DEPLOY_PROBE="$STUB/deploying"
  echo 502 > "$STUB/http_code"
  answer '{"error": "bad gateway"}'
  run_wake && return 1
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  events | grep -q 'expected restart during a deploy'
  [ ! -e "$STATE/direction.failing" ]
}

@test "expected restart: the same 502 with no deploy running pushes once it is sustained" {
  printf '#!/bin/sh\nexit 1\n' > "$STUB/idle"; chmod +x "$STUB/idle"
  export LOOP_WAKE_DEPLOY_PROBE="$STUB/idle"
  echo 502 > "$STUB/http_code"
  answer '{"error": "bad gateway"}'
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
  grep -q 'HTTP 502' "$STUB/notify.log"
}

@test "expected restart: the default probe finds a deploy.sh process in /proc" {
  mkdir -p "$STUB/proc/4242"
  printf 'bash\0/home/example/actions-runner/_work/argus/argus/apps/loop-state-mcp/deploy.sh\0' > "$STUB/proc/4242/cmdline"
  echo 502 > "$STUB/http_code"
  answer '{"error": "bad gateway"}'
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 0 ]
  rm -r "$STUB/proc/4242"
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
}

@test "expected restart: a gh failure during a deploy still counts" {
  printf '#!/bin/sh\nexit 0\n' > "$STUB/deploying"; chmod +x "$STUB/deploying"
  export LOOP_WAKE_DEPLOY_PROBE="$STUB/deploying"
  touch "$STUB/gh_fails"
  run_wake && return 1
  run_wake && return 1
  [ "$(pushes)" -eq 1 ]
}
