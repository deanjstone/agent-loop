#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

# scripts/snooze-waiting-threads.sh (example_conf#1770, config#2243): plans the snooze, re-snooze and
# unsnooze actions for the slot threads that wait. It makes no T3 call and never resumes a worker: step 13a
# and Filling a slot (Order 1) own every resume.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/snooze-waiting-threads.sh"
  NOW="2026-12-11T00:00:00Z"
  export SNOOZE_RECORD="$BATS_TEST_TMPDIR/snoozes.json"
  ORDER="$BATS_TEST_TMPDIR/work-order.json"
  LIVE="$BATS_TEST_TMPDIR/live.json"
  export SNOOZE_SLOTS_CMD="$BATS_TEST_TMPDIR/slots"
  printf '#!/usr/bin/env bash\ncat "%s"\n' "$LIVE" >"$SNOOZE_SLOTS_CMD"
  chmod +x "$SNOOZE_SLOTS_CMD"
}

# entry N STATE WAIT BLOCKER_OPEN SNOOZED [UNTIL] [HOST]: one `snoozed.slots` entry for thread tN, issue o/r#N.
entry() {
  jq -cn --arg n "$1" --arg state "$2" --arg wait "$3" --argjson open "$4" --argjson snoozed "$5" \
    --arg until "${6:-}" --arg host "${7:-hstb}" \
    '{thread_id: "t\($n)", issue: "o/r#\($n)", host: $host, state: $state, wait: $wait, blocker_open: $open,
      snoozed: $snoozed, snoozed_until: (if $until == "" then null else $until end)}'
}

# live N STATE [N STATE]...: what `slot_list` answers now.
live() {
  local rows=()
  while [ $# -gt 0 ]; do
    rows+=("{\"issue\":\"o/r#$1\",\"thread_id\":\"t$1\",\"state\":\"$2\"}")
    shift 2
  done
  printf '{"slots":[%s]}\n' "$(IFS=,; echo "${rows[*]}")" >"$LIVE"
}

order() { printf '{"version":1,"snoozed":{"checked":1,"slots":[%s]}}\n' "$(IFS=,; echo "$*")" >"$ORDER"; }

record() { printf '%s\n' "$1" >"$SNOOZE_RECORD"; }

plan() {
  run --separate-stderr bash -c 'printf "[%s]" "$1" | "$2" --now "$3"' _ "$(IFS=,; echo "$*")" "$SCRIPT" "$NOW"
}

row() { printf '%s\t%s\t%s\t%s\t%s' "$1" "t$2" "$3" "o/r#$2" "${4:-hstb}"; }

@test "a parked thread on needs:owner with its blocker open is never snoozed (config#2882)" {
  plan "$(entry 1 parked needs_owner true false)"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row none 1 -)" ]
}

@test "an awaiting_ci thread with its checks pending is never snoozed (config#2882)" {
  plan "$(entry 2 awaiting_ci awaiting_ci true false)"
  [ "$output" = "$(row none 2 -)" ]
}

@test "a blocked parked thread is never snoozed, exhosta rows included (config#2882)" {
  plan "$(entry 3 parked blocked true false "" exhosta)"
  [ "$output" = "$(row none 3 - exhosta)" ]
}

@test "a snooze that came due on a parked thread is left alone, never re-snoozed (config#2882)" {
  plan "$(entry 5 parked needs_owner true true 2026-12-10T23:00:00.000Z)" \
    "$(entry 6 parked needs_owner true true 2026-12-18T00:00:00.000Z)"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row keep 5 -)"$'\n'"$(row keep 6 -)" ]
}

@test "the planner never emits a snooze or resnooze for any slot state (config#2882)" {
  plan "$(entry 1 parked needs_owner true false)" "$(entry 2 awaiting_ci awaiting_ci true false)" \
    "$(entry 3 parked blocked true false)"
  [[ "$output" != *snooze* ]]
}

@test "a ready slot is never resumed or unsnoozed: Order 1 owns it (config#2243 finding 2)" {
  record '{"t4":"2026-12-11T02:00:00Z"}'
  plan "$(entry 4 ready none false true 2026-12-11T02:00:00.000Z)"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row keep 4 -)" ]
}

@test "an awaiting_ci slot whose checks finished is left to step 13a (config#2243 finding 2)" {
  record '{"t4":"2026-12-11T02:00:00Z"}'
  plan "$(entry 4 awaiting_ci awaiting_ci false true 2026-12-11T02:00:00.000Z)"
  [ "$output" = "$(row keep 4 -)" ]
}

@test "a running slot that still carries the planner's own snooze is unsnoozed, with no resume" {
  record '{"t4":"2026-12-11T02:00:00Z"}'
  plan "$(entry 4 running none false true 2026-12-11T02:00:00.000Z)"
  [ "$output" = "$(row unsnooze 4 -)" ]
}

@test "a running slot worker with a snooze it did not record is unsnoozed (config#2763)" {
  plan "$(entry 4 running none false true 2026-12-30T09:00:00.000Z)"
  [ "$output" = "$(row unsnooze 4 -)" ]
}

@test "a running slot worker whose snooze was inherited from its group is unsnoozed (config#2763)" {
  record '{}'
  plan "$(entry 10 running none false true 2027-01-01T10:19:45.000Z)" \
    "$(entry 11 running none false true 2027-01-01T10:19:45.000Z)"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row unsnooze 10 -)"$'\n'"$(row unsnooze 11 -)" ]
}

@test "a snooze on a ready or parked slot that the owner set by hand is kept (config#2243 finding 5)" {
  plan "$(entry 7 ready none false true 2026-12-30T09:00:00.000Z)" \
    "$(entry 12 parked needs_owner true true 2026-12-30T09:00:00.000Z)"
  [ "$output" = "$(row keep 7 -)"$'\n'"$(row keep 12 -)" ]
}

@test "a slot with an approval waiting is not snoozed (config#2243 finding 5)" {
  plan "$(entry 8 parked none true false)"
  [ "$output" = "$(row none 8 -)" ]
}

@test "a running thread that is not snoozed is left alone" {
  plan "$(entry 8 running none false false)"
  [ "$output" = "$(row none 8 -)" ]
}

@test "a snooze recorded before this change is still unsnoozed once its worker runs; nothing is recorded now" {
  record '{"t2":"2026-12-11T02:00:00Z"}'
  plan "$(entry 2 awaiting_ci awaiting_ci true false)"
  [ "$output" = "$(row none 2 -)" ]
  plan "$(entry 2 running none false true 2026-12-11T02:00:00.000Z)"
  [ "$output" = "$(row unsnooze 2 -)" ]
  plan "$(entry 9 parked needs_owner true false)"
  [ "$(jq -r 'has("t9")' "$SNOOZE_RECORD")" = false ]
}

@test "--now is optional and a malformed one is a usage error" {
  run bash -c 'printf "[]" | "$1"' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  run bash -c 'printf "[]" | "$1" --now "not-a-time"' _ "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "bad stdin is an error, never an empty plan (config#2243 finding 6)" {
  for input in '' 'not json' '{"slots":[]}' '[{"issue":"o/r#1"}]'; do
    run --separate-stderr bash -c 'printf "%s" "$1" | "$2" --now "$3"' _ "$input" "$SCRIPT" "$NOW"
    [ "$status" -eq 1 ] || { echo "input '$input' gave status $status"; return 1; }
    [ -z "$output" ]
    [ -n "$stderr" ]
  done
}

@test "a corrupt work order, a failed step or a missing one is an error (config#2243 finding 6)" {
  live
  for body in 'not json' '' '{"version":1}' '{"version":1,"snoozed":{"error":"the slot list could not be read"}}'; do
    printf '%s' "$body" >"$ORDER"
    run --separate-stderr "$SCRIPT" --now "$NOW" --from-order "$ORDER"
    [ "$status" -eq 1 ] || { echo "order '$body' gave status $status"; return 1; }
    [ -z "$output" ]
    [ -n "$stderr" ]
  done
  run --separate-stderr "$SCRIPT" --now "$NOW" --from-order "$BATS_TEST_TMPDIR/none.json"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no work order at"* ]]
}

@test "--from-order plans the work order's snoozed.slots against the live slot states" {
  order "$(entry 1 awaiting_ci awaiting_ci true false)" "$(entry 2 parked needs_owner true false)"
  live 1 awaiting_ci 2 parked
  run "$SCRIPT" --now "$NOW" --from-order "$ORDER"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row none 1 -)"$'\n'"$(row none 2 -)" ]
}

@test "a worker resumed or un-parked after the work order is never snoozed (config#2243 finding 4)" {
  order "$(entry 1 awaiting_ci awaiting_ci true false)" "$(entry 2 parked needs_owner true false)" \
    "$(entry 3 parked needs_owner true false)"
  live 1 running 2 ready
  run "$SCRIPT" --now "$NOW" --from-order "$ORDER"
  [ "$status" -eq 0 ]
  [ "$output" = "$(row none 1 -)"$'\n'"$(row none 2 -)"$'\n'"$(row none 3 -)" ]
}

@test "a worker resumed this tick is unsnoozed from the live state" {
  record '{"t1":"2026-12-11T01:00:00Z"}'
  order "$(entry 1 awaiting_ci awaiting_ci false true 2026-12-11T01:00:00.000Z)"
  live 1 running
  run "$SCRIPT" --now "$NOW" --from-order "$ORDER"
  [ "$output" = "$(row unsnooze 1 -)" ]
}

@test "live slot states that cannot be read are an error, not a plan from the old order" {
  order "$(entry 1 parked needs_owner true false)"
  rm -f "$LIVE"
  run --separate-stderr "$SCRIPT" --now "$NOW" --from-order "$ORDER"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "the charter no longer snoozes slot workers: step 15a names the group planner instead (config#2882)" {
  charter="$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
  [ "$(grep -c 'snooze-waiting-threads\.sh' "$charter")" -eq 0 ]
  grep -q 'slot-worker-groups\.py plan' "$charter"
}
