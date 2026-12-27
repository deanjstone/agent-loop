#!/usr/bin/env bats
#
# scripts/gh-backoff.sh (example_conf#1610): run a gh command and, when it fails because the shared
# token's REST core quota is spent (a 403 or 429 with x-ratelimit-remaining 0), wait until the reset
# and run it again, instead of failing. gh and sleep are stubs: nothing here reaches GitHub or waits.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  SCRIPT="$(repo_root)/scripts/gh-backoff.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  export STUB
  # gh: only `api rate_limit` is asked of it, and it answers from $STUB/rate.json (logged to rate.log).
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "api rate_limit" ] || { echo "unexpected: $*" >&2; exit 2; }
echo "$*" >>"$STUB/rate.log"
cat "$STUB/rate.json"
SH
  # sleep: records its argument and returns at once.
  cat >"$STUB/sleep" <<'SH'
#!/usr/bin/env bash
echo "$1" >>"$STUB/sleep.log"
SH
  # work: the command under watch. Fails the first $STUB/fail_times runs with $STUB/fail_msg, then succeeds.
  cat >"$STUB/work" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$STUB/runs" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$STUB/runs"
if [ "$n" -le "$(cat "$STUB/fail_times" 2>/dev/null || echo 0)" ]; then
  cat "$STUB/fail_msg" >&2
  echo "partial-$n"
  exit "$(cat "$STUB/fail_code" 2>/dev/null || echo 1)"
fi
echo "result-$n $*"
SH
  chmod +x "$STUB/gh" "$STUB/sleep" "$STUB/work"
  export GH_BIN="$STUB/gh" GH_BACKOFF_SLEEP="$STUB/sleep"
}

teardown() { teardown_fake_home; }

# quota REMAINING SECONDS-UNTIL-RESET
quota() {
  printf '{"resources":{"core":{"limit":5000,"remaining":%s,"reset":%s}}}\n' "$1" "$(( $(date +%s) + $2 ))" >"$STUB/rate.json"
}
fails() { echo "$1" >"$STUB/fail_times"; echo "$2" >"$STUB/fail_msg"; [ -z "${3:-}" ] || echo "$3" >"$STUB/fail_code"; }

@test "a command that succeeds runs once, with no quota read and no wait" {
  run --separate-stderr "$SCRIPT" "$STUB/work" a b
  [ "$status" -eq 0 ]
  [ "$output" = "result-1 a b" ]
  [ ! -e "$STUB/rate.log" ]
  [ ! -e "$STUB/sleep.log" ]
}

@test "a failure that is not a rate limit keeps its exit code and output and is not retried" {
  fails 5 "gh: Not Found (HTTP 404)" 4
  run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 4 ]
  [ "$output" = "partial-1" ]
  [[ "$stderr" == *"HTTP 404"* ]]
  [ "$(cat "$STUB/runs")" = 1 ]
  [ ! -e "$STUB/sleep.log" ]
}

@test "an HTTP 403 with the core quota at 0 waits until the reset, then runs again and returns the second run" {
  fails 1 "gh: API rate limit exceeded for user ID 1. (HTTP 403)"
  quota 0 30
  run --separate-stderr "$SCRIPT" "$STUB/work" x
  [ "$status" -eq 0 ]
  [ "$output" = "result-2 x" ]
  [ "$(cat "$STUB/runs")" = 2 ]
  wait_for=$(cat "$STUB/sleep.log")
  [ "$wait_for" -ge 30 ] && [ "$wait_for" -le 32 ]
  [[ "$stderr" == *"core quota is 0"*"resets "*" AE"[SD]"T"* ]]
}

@test "an HTTP 429 with the core quota at 0 waits and retries the same way" {
  fails 1 "gh: Too Many Requests (HTTP 429)"
  quota 0 10
  run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 0 ]
  [ "$output" = "result-2 " ]
  [ "$(wc -l <"$STUB/sleep.log")" = 1 ]
}

@test "a secondary rate limit (quota left, 403 says so) waits GH_BACKOFF_SECONDARY seconds and retries" {
  fails 1 "gh: You have exceeded a secondary rate limit. (HTTP 403)"
  quota 3000 600
  GH_BACKOFF_SECONDARY=7 run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB/sleep.log")" = 7 ]
  [ "$(cat "$STUB/runs")" = 2 ]
}

@test "an HTTP 403 with quota left that is not a rate limit (a permission) is not retried" {
  fails 1 "gh: Resource not accessible by integration (HTTP 403)" 1
  quota 3000 600
  run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB/runs")" = 1 ]
  [ ! -e "$STUB/sleep.log" ]
}

@test "a quota that cannot be read leaves the failure as it was" {
  fails 1 "gh: API rate limit exceeded (HTTP 403)" 1
  echo 'not json' >"$STUB/rate.json"
  run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB/runs")" = 1 ]
  [ ! -e "$STUB/sleep.log" ]
}

@test "after GH_BACKOFF_RETRIES waits it gives up with the last exit code" {
  fails 9 "gh: API rate limit exceeded (HTTP 403)" 1
  quota 0 5
  GH_BACKOFF_RETRIES=2 run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB/runs")" = 3 ]
  [ "$(wc -l <"$STUB/sleep.log")" = 2 ]
}

@test "a reset further away than GH_BACKOFF_MAX_WAIT is not waited for" {
  fails 1 "gh: API rate limit exceeded (HTTP 403)" 1
  quota 0 500
  GH_BACKOFF_MAX_WAIT=60 run --separate-stderr "$SCRIPT" "$STUB/work"
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB/runs")" = 1 ]
  [ ! -e "$STUB/sleep.log" ]
  [[ "$stderr" == *"longer than"* ]]
}

@test "no command is a usage error" {
  run --separate-stderr "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"usage: gh-backoff.sh"* ]]
}
