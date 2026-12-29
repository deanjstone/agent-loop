#!/usr/bin/env bats
#
# scripts/gh-quota.sh (example_conf#1725): print the remaining core and GraphQL quota and exit 75
# below a reserve, so an audit, research or report subagent can stop before it drains the shared
# hourly quota. gh is a stub answering from $STUB/rate.json: nothing here reaches GitHub.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  SCRIPT="$(repo_root)/scripts/gh-quota.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  export STUB
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "api rate_limit" ] || { echo "unexpected: $*" >&2; exit 2; }
echo "$*" >>"$STUB/gh.log"
[ ! -f "$STUB/gh.fail" ] || exit 1
cat "$STUB/rate.json"
SH
  chmod +x "$STUB/gh"
  export GH_BIN="$STUB/gh"
  unset GH_QUOTA_RESERVE
}

teardown() { teardown_fake_home; }

# quota CORE-REMAINING GRAPHQL-REMAINING [SECONDS-UNTIL-RESET]
quota() {
  local reset=$(( $(date +%s) + ${3:-1800} ))
  printf '{"resources":{"core":{"limit":5000,"remaining":%s,"reset":%s},"graphql":{"limit":5000,"remaining":%s,"reset":%s}}}\n' \
    "$1" "$reset" "$2" "$reset" >"$STUB/rate.json"
}

@test "prints core and graphql remaining and exits 0 above the default reserve of 1000" {
  quota 4253 4945
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"core 4253/5000"* ]]
  [[ "$output" == *"graphql 4945/5000"* ]]
  [[ "$output" == *"reserve 1000"* ]]
}

@test "exactly the reserve passes, one below holds with exit 75" {
  quota 1000 4000
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  quota 999 4000
  run "$SCRIPT"
  [ "$status" -eq 75 ]
  [[ "$output" == *"core 999/5000"* ]]
  [[ "$output" == *"below the reserve"* ]]
}

@test "graphql below the reserve holds even when core is healthy" {
  quota 4000 200
  run "$SCRIPT"
  [ "$status" -eq 75 ]
  [[ "$output" == *"graphql 200/5000"* ]]
}

@test "a hold names the reset time in Sydney time" {
  quota 10 4000 600
  run "$SCRIPT"
  [ "$status" -eq 75 ]
  [[ "$output" == *"resets"* ]]
  [[ "$output" =~ (AEDT|AEST) ]]
}

@test "GH_QUOTA_RESERVE moves the threshold" {
  quota 600 4000
  GH_QUOTA_RESERVE=500 run "$SCRIPT"
  [ "$status" -eq 0 ]
  GH_QUOTA_RESERVE=700 run "$SCRIPT"
  [ "$status" -eq 75 ]
}

@test "--reserve overrides the environment" {
  quota 600 4000
  GH_QUOTA_RESERVE=500 run "$SCRIPT" --reserve 700
  [ "$status" -eq 75 ]
  GH_QUOTA_RESERVE=700 run "$SCRIPT" --reserve 500
  [ "$status" -eq 0 ]
}

@test "a reserve that is not a number is a usage error, exit 2" {
  quota 4000 4000
  run "$SCRIPT" --reserve lots
  [ "$status" -eq 2 ]
  GH_QUOTA_RESERVE=abc run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "an unknown argument is a usage error, exit 2" {
  run "$SCRIPT" --nope
  [ "$status" -eq 2 ]
}

@test "it reads only gh api rate_limit, once per run" {
  quota 4000 4000
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STUB/gh.log")" -eq 1 ]
  [ "$(cat "$STUB/gh.log")" = "api rate_limit" ]
}

@test "an unreadable quota never holds: exit 0 with a warning on stderr" {
  touch "$STUB/gh.fail"
  run --separate-stderr "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"unreadable"* ]]
}

@test "--quiet prints nothing on success and the line on a hold" {
  quota 4000 4000
  run "$SCRIPT" --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  quota 100 4000
  run "$SCRIPT" --quiet
  [ "$status" -eq 75 ]
  [[ "$output" == *"core 100/5000"* ]]
}

# The instruction text (example_conf#1725): the briefs of audit, research and report agents carry
# the check, and the composed files, which are what a session loads, carry the delegation rule.

@test "the research skill tells an agent to run gh-quota.sh, stop on exit 75 and read local sources first" {
  skill="$(repo_root)/envs/wsl2/skills/research/SKILL.md"
  grep -q 'scripts/gh-quota.sh' "$skill"
  grep -q 'exits 75' "$skill"
  grep -qi 'partial coverage' "$skill"
  grep -q 'work-order.json' "$skill"
}

@test "the tick's research-child brief names the quota check" {
  root="$(repo_root)"
  grep -q 'gh-quota.sh' "$root/docs/reference/tick-charter/research-lane-and-away.md"
  grep -q 'gh-quota.sh' "$root/docs/reference/tick-charter/overnight-review.md"
}
