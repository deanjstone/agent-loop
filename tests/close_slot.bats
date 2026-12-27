load test_helper.bash
bats_require_minimum_version 1.5.0

# scripts/close-slot.sh (example_conf#2786): one command finishes a verified close. It runs
# close-verify.sh (stubbed here as CLOSE_VERIFY_BIN), checks whether the issue is already
# closed (verify-claim closed, stubbed), prints the ordered loop-state calls the tick makes
# for the slot's state, and prints the promotion-flag verdict. It never writes loop-state.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/close-slot.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB/bin"
  ISSUE="acme/widgets#7"
  HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  cat >"$STUB/bin/close-verify" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/cv-calls.txt"
[ -f "$STUB/cv-out" ] && cat "$STUB/cv-out"
exit "\$(cat "$STUB/cv-rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/close-verify"
  echo "Verified: [acme/widgets#7](https://github.com/acme/widgets/issues/7); merged" >"$STUB/cv-out"

  # verify-claim: only `closed` is asked. closed-rc 0 means the issue is already closed.
  cat >"$STUB/bin/verify-claim" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/vc-calls.txt"
exit "\$(cat "$STUB/closed-rc" 2>/dev/null || echo 1)"
SH
  chmod +x "$STUB/bin/verify-claim"

  cat >"$STUB/bin/promo-check" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/promo-calls.txt"
[ -f "$STUB/promo-json" ] && cat "$STUB/promo-json"
exit "\$(cat "$STUB/promo-rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/promo-check"

  export CLOSE_VERIFY_BIN="$STUB/bin/close-verify"
  export VERIFY_CLAIM_BIN="$STUB/bin/verify-claim"
  export PROMO_CHECK_BIN="$STUB/bin/promo-check"
}

teardown() {
  teardown_fake_home
}

cv_calls() { cat "$STUB/cv-calls.txt" 2>/dev/null; }
promo_calls() { cat "$STUB/promo-calls.txt" 2>/dev/null; }

@test "no arguments, a bad target, or a missing or unknown --state is a usage error" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" 7 --state running --post --no-settle
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --post --no-settle --sha "$HEAD_SHA"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --state closed --post --no-settle --sha "$HEAD_SHA"
  [ "$status" -eq 2 ]
  [ ! -f "$STUB/cv-calls.txt" ]
}

@test "without --post it is a usage error: the one command must post and close" {
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle
  [ "$status" -eq 2 ]
  [[ "$output" == *"--post"* ]]
  [ ! -f "$STUB/cv-calls.txt" ]
}

@test "running: runs close-verify with the arguments given and plans slot_close alone" {
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [ "$(cv_calls)" = "$ISSUE --sha $HEAD_SHA --no-settle --post" ]
  [[ "$output" == *"Verified: "* ]]
  [[ "$output" == *"1. slot_close ${ISSUE}"* ]]
  [[ "$output" != *"slot_resume_ci"* ]]
}

@test "ready: plans slot_close alone" {
  run bash "$SCRIPT" "$ISSUE" --state ready --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [[ "$output" == *"1. slot_close ${ISSUE}"* ]]
  [[ "$output" != *"slot_resume_ci"* ]]
}

@test "awaiting_ci: plans slot_resume_ci, then slot_close, in that order" {
  run bash "$SCRIPT" "$ISSUE" --state awaiting_ci --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [[ "$output" == *"1. slot_resume_ci ${ISSUE}"* ]]
  [[ "$output" == *"2. slot_close ${ISSUE}"* ]]
}

@test "merged: plans slot_close alone" {
  run bash "$SCRIPT" "$ISSUE" --state merged --pr 12 --no-settle --post
  [ "$status" -eq 0 ]
  [ "$(cv_calls)" = "$ISSUE --pr 12 --no-settle --post" ]
  [[ "$output" == *"1. slot_close ${ISSUE}"* ]]
  [[ "$output" != *"slot_resume_ci"* ]]
}

@test "--settle values pass through to close-verify" {
  run bash "$SCRIPT" "$ISSUE" --state running --pr 12 --settle thr-42 --post
  [ "$status" -eq 0 ]
  [ "$(cv_calls)" = "$ISSUE --pr 12 --settle thr-42 --post" ]
}

@test "a failed verification exits 1, closes nothing and plans no loop-state call" {
  echo 1 >"$STUB/cv-rc"
  echo "close-verify: FAILED pushed: run(s) not green: Lint (in_progress)" >&2
  run bash "$SCRIPT" "$ISSUE" --state awaiting_ci --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 1 ]
  [[ "$output" != *"slot_close"* ]]
  [[ "$output" != *"slot_resume_ci"* ]]
}

@test "a settle failure (exit 3) still plans the slot calls, and exits 3" {
  echo 3 >"$STUB/cv-rc"
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 3 ]
  [[ "$output" == *"1. slot_close ${ISSUE}"* ]]
}

@test "a second run on a closed issue posts nothing and exits 0" {
  echo 0 >"$STUB/closed-rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [ ! -f "$STUB/cv-calls.txt" ]
  [[ "$stderr" == *"already closed"* ]]
  [[ "$output" == *"1. slot_close ${ISSUE}"* ]]
}

@test "the close is verified before it is posted: a not-closed issue reaches close-verify" {
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [ -f "$STUB/cv-calls.txt" ]
  [ "$(cat "$STUB/vc-calls.txt")" = "closed $ISSUE" ]
}

@test "a due promotion flag prints the promotion_flag_raise arguments and raises nothing" {
  echo '{"repo":"acme/widgets","sha":"'"$HEAD_SHA"'"}' >"$STUB/promo-json"
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle --post --promo-check "acme/widgets@$HEAD_SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"promotion_flag_raise: {\"repo\":\"acme/widgets\""* ]]
  [ "$(promo_calls)" = "acme/widgets@$HEAD_SHA" ]
  [[ "$(promo_calls)" != *"--dispatch"* ]]
}

@test "a held promotion flag is named as not due, and the close still exits 0" {
  echo 1 >"$STUB/promo-rc"
  run bash "$SCRIPT" "$ISSUE" --state running --sha "$HEAD_SHA" --no-settle --post --promo-check "acme/widgets@$HEAD_SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"promotion flag: HOLD"* ]]
  [[ "$output" == *"1. slot_close"* ]]
}

@test "the script writes no loop-state directly: the plan is printed, not called" {
  [ -z "$(grep -vE '^\s*#' "$SCRIPT" | grep -E 'loop-state-mcp|curl |slot_(close|resume_ci)\b.*--|/mcp')" ]
}
