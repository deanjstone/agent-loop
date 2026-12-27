#!/usr/bin/env bats
#
# hooks/gh_quota.py (example_conf#1727): the one shared GitHub quota reserve check. `check` exits 75 with a
# hold line while the core quota is under the reserve and 0 once it is back; `status` reports it as JSON;
# `wait` sleeps once to the reset and never spins. gh and sleep are stubs, and the clock is GH_QUOTA_NOW:
# nothing here reaches GitHub or waits.

bats_require_minimum_version 1.5.0
load test_helper.bash

NOW=1795900000

setup() {
  setup_fake_home
  GATE="$(repo_root)/hooks/gh_quota.py"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  export STUB
  # gh: answers `api rate_limit` from $STUB/rate.json and logs each call.
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "api rate_limit" ] || { echo "unexpected: $*" >&2; exit 2; }
echo "$*" >>"$STUB/rate.log"
[ ! -f "$STUB/rate_fails" ] || exit 1
cat "$STUB/rate.json"
SH
  cat >"$STUB/sleep" <<'SH'
#!/usr/bin/env bash
echo "$1" >>"$STUB/sleep.log"
SH
  chmod +x "$STUB/gh" "$STUB/sleep"
  export GH_QUOTA_GH_BIN="$STUB/gh" GH_QUOTA_SLEEP="$STUB/sleep" GH_QUOTA_STATE="$HOME/gh-quota.json"
  export GH_QUOTA_NOW="$NOW"
  unset GH_TOKEN GITHUB_TOKEN GITHUB_ACTIONS GH_QUOTA_GATE GH_QUOTA_RESERVE GH_QUOTA_TTL
}

teardown() { teardown_fake_home; }

# quota REMAINING SECONDS-UNTIL-RESET
quota() {
  printf '{"resources":{"core":{"limit":5000,"remaining":%s,"reset":%s}}}\n' "$1" "$((NOW + $2))" >"$STUB/rate.json"
}

@test "check passes when the quota is above the reserve" {
  quota 4000 1800
  run --separate-stderr python3 "$GATE" check
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
}

@test "check holds below the reserve: exit 75 and a quota line with the reset in Sydney time" {
  quota 120 1800
  run --separate-stderr python3 "$GATE" check
  [ "$status" -eq 75 ]
  [[ "$stderr" == "quota: GitHub core quota held: 120 of 5000 left, under the reserve of 500; hold GitHub calls until "*" AE"[SD]"T"* ]]
}

@test "the reserve is 500 by default and GH_QUOTA_RESERVE moves it" {
  quota 500 1800
  run python3 "$GATE" check
  [ "$status" -eq 0 ]
  quota 499 1800
  rm -f "$GH_QUOTA_STATE"
  run python3 "$GATE" check
  [ "$status" -eq 75 ]
  GH_QUOTA_RESERVE=100 run python3 "$GATE" check
  [ "$status" -eq 0 ]
}

@test "while held it makes no gh call at all, until the reset, then it reads again and releases" {
  quota 0 1800
  run python3 "$GATE" check
  [ "$status" -eq 75 ]
  [ "$(wc -l <"$STUB/rate.log")" -eq 1 ]
  GH_QUOTA_NOW=$((NOW + 600)) run python3 "$GATE" check
  [ "$status" -eq 75 ]
  GH_QUOTA_NOW=$((NOW + 1700)) run python3 "$GATE" check
  [ "$status" -eq 75 ]
  [ "$(wc -l <"$STUB/rate.log")" -eq 1 ]
  quota 4990 3600
  GH_QUOTA_NOW=$((NOW + 1801)) run python3 "$GATE" check
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STUB/rate.log")" -eq 2 ]
}

@test "a free quota is shared for the TTL, then read again" {
  quota 4000 1800
  python3 "$GATE" check
  python3 "$GATE" check
  [ "$(wc -l <"$STUB/rate.log")" -eq 1 ]
  GH_QUOTA_NOW=$((NOW + 25)) python3 "$GATE" check
  [ "$(wc -l <"$STUB/rate.log")" -eq 2 ]
}

@test "an unreadable quota never holds" {
  touch "$STUB/rate_fails"
  run --separate-stderr python3 "$GATE" check
  [ "$status" -eq 0 ]
  run python3 "$GATE" status
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.held, .read]' <<<"$output")" = '[false,false]' ]
}

@test "the gate is off on a GitHub Actions runner and with GH_QUOTA_GATE=off: no read, no hold" {
  quota 0 1800
  GITHUB_ACTIONS=true run python3 "$GATE" check
  [ "$status" -eq 0 ]
  GH_QUOTA_GATE=off run python3 "$GATE" check
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/rate.log" ]
}

@test "each token has its own quota: a held user token does not hold an App token" {
  quota 0 1800
  run python3 "$GATE" check
  [ "$status" -eq 75 ]
  quota 4900 1800
  GH_TOKEN=ghs_app run python3 "$GATE" check
  [ "$status" -eq 0 ]
  run python3 "$GATE" check
  [ "$status" -eq 75 ]
}

@test "status prints the hold as JSON, and --line only the line" {
  quota 120 1800
  run python3 "$GATE" status
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.held, .remaining, .limit, .reserve, .reset, .read]' <<<"$output")" = "[true,120,5000,500,$((NOW + 1800)),true]" ]
  run python3 "$GATE" status --line
  [[ "$output" == "quota: GitHub core quota held: 120 of 5000 left"* ]]
  quota 4000 1800
  rm -f "$GH_QUOTA_STATE"
  run python3 "$GATE" status --line
  [ -z "$output" ]
}

@test "wait sleeps once until the reset (+1 s) and, if still held then, exits 75 without sleeping again" {
  quota 0 600
  run --separate-stderr python3 "$GATE" wait
  [ "$status" -eq 75 ]
  [ "$(cat "$STUB/sleep.log")" = 601 ]
}

@test "wait sleeps once until the reset (+1 s), reads again and releases" {
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
n=$(( $(cat "$STUB/n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$STUB/n"
if [ "$n" -eq 1 ]; then printf '{"resources":{"core":{"limit":5000,"remaining":0,"reset":%s}}}\n' "$((GH_QUOTA_NOW + 600))"
else printf '{"resources":{"core":{"limit":5000,"remaining":5000,"reset":%s}}}\n' "$((GH_QUOTA_NOW + 4200))"; fi
SH
  run --separate-stderr python3 "$GATE" wait
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB/sleep.log")" = 601 ]
  [ "$(cat "$STUB/n")" -eq 2 ]
}

@test "wait does not sleep past --max: it exits 75 at once, naming the limit" {
  quota 0 3000
  run --separate-stderr python3 "$GATE" wait --max 60
  [ "$status" -eq 75 ]
  [ ! -e "$STUB/sleep.log" ]
  [[ "$stderr" == *"over --max 60, not waiting"* ]]
}

@test "wait on a free quota returns 0 with no sleep" {
  quota 4000 1800
  run python3 "$GATE" wait
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/sleep.log" ]
}

@test "an unknown command is a usage error" {
  run --separate-stderr python3 "$GATE" nope
  [ "$status" -eq 2 ]
  [[ "$stderr" == *usage* ]]
}
