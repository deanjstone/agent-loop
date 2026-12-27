#!/usr/bin/env bats
#
# hooks/loop-wake.sh at zero GitHub quota (example_conf#1749). backlog-labels.py backs off 60, 120 and
# 240 s on a rate limit and loop-wake reads it up to three times a run, so a run at zero quota sat
# blocked 546-600 s until the unit's 10-minute timeout killed it: nothing logged, nobody alerted, and
# the polls in that window did no work. The run now reads with no backoff, fails fast and writes a
# `quota` line to events.log.

load loop_wake_helper.bash

eval "$(declare -f setup | sed '1s/^setup/helper_setup/')"

setup() {
  helper_setup
  STATE="$HOME/.argus/loop-wake"
}

@test "quota: a gh that answers a 403 rate limit ends the run in under 30 s with a quota events line" {
  touch "$STUB/gh_quota"
  start=$SECONDS
  run timeout 120 "$SCRIPT" direction
  elapsed=$((SECONDS - start))
  [ "$status" -eq 1 ]
  [ "$elapsed" -lt 30 ]
  grep -q ' quota: ' "$STATE/events.log"
  [ ! -e "$STUB/urls" ]
  [ ! -s "$STUB/t3.log" ]
}

@test "quota: the quota line is not written for a failure that is not a rate limit" {
  touch "$STUB/gh_fails"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  ! grep -q ' quota: ' "$STATE/events.log"
}

@test "quota: the takeable queue failing on a rate limit also logs quota and wakes nothing" {
  touch "$STUB/queue_quota"
  run "$SCRIPT" direction
  [ "$status" -eq 1 ]
  grep -q ' quota: ' "$STATE/events.log"
  [ ! -e "$STUB/urls" ]
}

@test "quota: the run reads the backlog with no backoff, so tick-prep's reader fails fast too" {
  grep -q 'export BACKLOG_LABELS_RETRIES=0' "$SCRIPT"
}
