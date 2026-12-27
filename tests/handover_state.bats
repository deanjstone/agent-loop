bats_require_minimum_version 1.5.0
load test_helper.bash

# example_conf#1638: a give cut off by a shutdown must not resume after the boot and act on stale
# intent. scripts/handover-state.sh records the give (its --until and the boot it started in) and,
# on the first tick after a boot, says whether the give is abandoned and which steps are still safe.

setup() {
  SCRIPT="$(repo_root)/scripts/handover-state.sh"
  export HANDOVER_STATE_DIR="$BATS_TEST_TMPDIR/loop-wake"
  export HANDOVER_BOOT_ID="boot-old"
  # 23 Nov 2026 08:35 AEDT = 22 Nov 21:35 UTC.
  export HANDOVER_NOW="$(date -u -d '2026-11-22T21:35:00Z' +%s)"
}

@test "check with no recorded give says none" {
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
  [ "$(jq -r '.state' <<<"$output")" = none ]
}

@test "record stores the until time as ISO UTC and the boot id" {
  run bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.boot_id' "$HANDOVER_STATE_DIR/give.json")" = boot-old ]
  [ "$(jq -r '.until' "$HANDOVER_STATE_DIR/give.json")" = 2026-11-22T22:30:00Z ]
  [ "$(jq -r '.started_at' "$HANDOVER_STATE_DIR/give.json")" = 2026-11-22T21:35:00Z ]
}

@test "record without a parseable until is refused and writes nothing" {
  run bash "$SCRIPT" record --until 'not a time'
  [ "$status" -eq 2 ]
  [ ! -e "$HANDOVER_STATE_DIR/give.json" ]
  run bash "$SCRIPT" record
  [ "$status" -eq 2 ]
}

@test "same boot and until not passed: the give is active, nothing is skipped" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
  [ "$(jq -r '.state' <<<"$output")" = active ]
  [ "$(jq -r '.skip | length' <<<"$output")" -eq 0 ]
}

@test "a different boot id abandons the give: free, snooze and stop are skipped" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  bash "$SCRIPT" mark push report
  HANDOVER_BOOT_ID=boot-new run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
  [ "$(jq -r '.state' <<<"$output")" = abandoned ]
  [[ "$(jq -r '.reason' <<<"$output")" == *boot* ]]
  for step in stop free snooze_workers snooze_self; do
    jq -e --arg s "$step" '.skip | index($s)' <<<"$output" >/dev/null
  done
  # Only the safe steps finish, and only those not already done.
  [ "$(jq -c '.finish' <<<"$output")" = '["comment","note"]' ]
  [ "$(jq -c '.done' <<<"$output")" = '["push","report"]' ]
}

@test "the until time passing abandons the give on the same boot" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  HANDOVER_NOW="$(date -u -d '2026-11-22T22:31:00Z' +%s)" run bash "$SCRIPT" check
  [ "$(jq -r '.state' <<<"$output")" = abandoned ]
  [[ "$(jq -r '.reason' <<<"$output")" == *until* ]]
  jq -e '.skip | index("free")' <<<"$output" >/dev/null
  jq -e '.skip | index("snooze_self")' <<<"$output" >/dev/null
}

@test "steps already done are not listed as skipped or to finish" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  bash "$SCRIPT" mark push report comment stop free
  HANDOVER_BOOT_ID=boot-new run bash "$SCRIPT" check
  [ "$(jq -c '.skip' <<<"$output")" = '["snooze_workers","settle","snooze_self"]' ]
  [ "$(jq -c '.finish' <<<"$output")" = '["note"]' ]
}

@test "mark twice records the step once; an unknown step is refused" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  bash "$SCRIPT" mark push
  bash "$SCRIPT" mark push
  [ "$(jq -c '.done' "$HANDOVER_STATE_DIR/give.json")" = '["push"]' ]
  run bash "$SCRIPT" mark teleport
  [ "$status" -eq 2 ]
}

@test "mark with no recorded give is refused" {
  run bash "$SCRIPT" mark push
  [ "$status" -eq 2 ]
}

@test "clear removes the state, and check then says none" {
  bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  run bash "$SCRIPT" clear
  [ "$status" -eq 0 ]
  [ ! -e "$HANDOVER_STATE_DIR/give.json" ]
  [ "$(bash "$SCRIPT" check | jq -r '.state')" = none ]
}

@test "a corrupt state file is abandoned, not trusted" {
  mkdir -p "$HANDOVER_STATE_DIR"
  printf 'not json' >"$HANDOVER_STATE_DIR/give.json"
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
  [ "$(jq -r '.state' <<<"$output")" = abandoned ]
  jq -e '.skip | index("free")' <<<"$output" >/dev/null
}

@test "the boot id defaults to the kernel's boot id" {
  unset HANDOVER_BOOT_ID
  run bash "$SCRIPT" record --until '2026-11-22T22:30:00Z'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.boot_id' "$HANDOVER_STATE_DIR/give.json")" = "$(cat /proc/sys/kernel/random/boot_id)" ]
}
