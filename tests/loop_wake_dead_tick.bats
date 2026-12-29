#!/usr/bin/env bats
#
# hooks/loop-wake.sh pushes the owner once when the tick is down (example_conf#1622, owner decision 9,
# 23 Nov 2026). On 22 Nov the WSL2 tick sat in GATE-STOP from 20:12 AEDT: fixture tokens had overwritten
# the real loop-state tokens (example_conf#1621), loop-wake logged an HTTP 401 at 20:35 and 21:05, and
# nobody pushed the owner until 21:16. A loop-state 401/403, or a gather failure that stops the tick at
# GATE-STOP, now sends one brrr-notify push per incident (title `Aquila tick down`, normal level),
# recorded in dead-tick.alerted; the next run that reaches loop-state clears it.
#
# These tests run the default channel (no LOOP_WAKE_NOTIFY_CMD) against a stub brrr-notify first on
# PATH, so the real one is never reached. The other stubs are in loop_wake_helper.bash.

load loop_wake_helper.bash

eval "$(declare -f setup | sed '1s/^setup/helper_setup/')"

setup() {
  helper_setup
  unset LOOP_WAKE_NOTIFY_CMD
  cat > "$STUB/brrr-notify" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STUB/brrr.log"
[ -f "$STUB/brrr_fails" ] && exit 1
exit 0
EOF
  chmod +x "$STUB/brrr-notify"
  STATE="$HOME/.argus/loop-wake"
}

alerts() {
  [ -f "$STUB/brrr.log" ] || { echo 0; return 0; }
  grep -c -- '--title Aquila tick down' "$STUB/brrr.log" || true
}

events() { cat "$STATE/events.log" 2>/dev/null; }

@test "dead tick: a loop-state 401 sends one normal-level push titled Aquila tick down, with the reason and the Sydney time" {
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  line="$(grep -- '--title Aquila tick down' "$STUB/brrr.log")"
  [[ "$line" == *"--level active"* ]]
  [[ "$line" != *critical* ]]
  [[ "$line" == *"HTTP 401"* ]]
  [[ "$line" =~ [0-9][0-9]:[0-9][0-9]\ AE[DS]T ]]
  [ -s "$STATE/dead-tick.alerted" ]
  grep -Eq '^[0-9]+ .*HTTP 401' "$STATE/dead-tick.alerted"
  events | grep -q 'dead-tick alert sent: .*HTTP 401'
}

@test "dead tick: a 403 is an auth failure too" {
  echo 403 > "$STUB/http_code"
  answer '{"error": "forbidden"}'
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  grep -q 'HTTP 403' "$STATE/dead-tick.alerted"
}

@test "dead tick: a second 401 run in the same incident sends no second push" {
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  [ "$(events | grep -c 'dead-tick alert sent')" -eq 1 ]
}

@test "dead tick: the next run that reaches loop-state clears the marker and logs it, and a new 401 pushes again" {
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  echo 200 > "$STUB/http_code"
  answer '{"wake": false, "reason": "quiet", "recorded": true}'
  run_wake
  [ ! -e "$STATE/dead-tick.alerted" ]
  [ "$(events | grep -c 'dead-tick alert cleared')" -eq 1 ]
  # A healthy run with no marker logs nothing more.
  run_wake
  [ "$(events | grep -c 'dead-tick alert cleared')" -eq 1 ]
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  [ "$(alerts)" -eq 2 ]
}

@test "dead tick: a gather failure that stops the tick at GATE-STOP pushes once" {
  touch "$STUB/gh_fails"
  run_wake && return 1
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  grep -- '--title Aquila tick down' "$STUB/brrr.log" | grep -q 'GATE-STOP: needs:owner listing failed'
  grep -q 'GATE-STOP' "$STATE/dead-tick.alerted"
}

@test "dead tick: a failure that is neither auth nor GATE-STOP sends no dead-tick push" {
  touch "$STUB/curl_fails"
  run_wake && return 1
  [ "$(alerts)" -eq 0 ]
  [ ! -e "$STATE/dead-tick.alerted" ]
  # The loop-wake failure push is as it was.
  grep -q -- '--title loop-wake' "$STUB/brrr.log"
}

@test "dead tick: the loop-wake failure push is suppressed once the alert went out for the same incident" {
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  [ "$(grep -c -- '--title loop-wake' "$STUB/brrr.log")" -eq 0 ]
  events | grep -q 'failure push suppressed: dead-tick alert already sent'
  grep -qx pushed "$STATE/dead-tick.alerted"
}

@test "dead tick: a failed push is logged and the run exits as before" {
  touch "$STUB/brrr_fails"
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [[ "$output" == *"brrr-notify failed"* ]]
  events | grep -q 'dead-tick alert failed: .*HTTP 401'
  [ -s "$STATE/dead-tick.alerted" ]
}

@test "dead tick: with no brrr-notify the alert is logged and the exit status is unchanged" {
  rm "$STUB/brrr-notify"
  local dir keep=()
  IFS=: read -ra dirs <<<"$PATH"
  for dir in "${dirs[@]}"; do [ -x "$dir/brrr-notify" ] || keep+=("$dir"); done
  PATH="$(IFS=:; echo "${keep[*]}")"
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  [[ "$output" == *"no brrr-notify on this host"* ]]
  events | grep -q 'dead-tick alert not pushed (no brrr-notify): .*HTTP 401'
  [ -s "$STATE/dead-tick.alerted" ]
}

@test "dead tick: a dry run pushes nothing and writes no marker" {
  touch "$STUB/gh_fails"
  "$SCRIPT" direction --dry-run > "$STUB/out" 2>&1 && return 1
  [ "$(alerts)" -eq 0 ]
  [ ! -e "$STATE/dead-tick.alerted" ]
}

# example_conf#1734: one outage, one push. The sustained-failure push is suppressed once the dead-tick push went out.
@test "one outage, one push: a 401 that stays sustained pushes once, and the step 5 push is suppressed" {
  export LOOP_WAKE_SUSTAIN_RUNS=2
  echo 401 > "$STUB/http_code"
  answer '{"error": "unauthorized"}'
  run_wake && return 1
  [ "$(alerts)" -eq 1 ]
  run_wake && return 1
  [ "$(grep -c . "$STUB/brrr.log")" -eq 1 ]
  [ "$(alerts)" -eq 1 ]
  events | grep -q 'failure push suppressed: dead-tick alert already sent'
  [[ "$(cat "$STUB/out")" == *"failure push suppressed"* ]]
}

@test "one outage, one push: a sustained failure with no dead-tick alert still pushes once" {
  touch "$STUB/curl_fails"
  run_wake && return 1
  run_wake && return 1
  run_wake && return 1
  [ "$(grep -c . "$STUB/brrr.log")" -eq 1 ]
  grep -q -- '--thread loop-wake' "$STUB/brrr.log"
  [ ! -e "$STATE/dead-tick.alerted" ]
}
