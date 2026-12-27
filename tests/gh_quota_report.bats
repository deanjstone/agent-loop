#!/usr/bin/env bats
#
# scripts/gh-quota-report.py (example_conf#1698): reads the quota ledger tick-prep and ci-watch append to
# (<state>/gh-quota.log) and answers the two questions the 25 Nov 2026 outages left open: who spent the
# core quota in the last hours, and did the floor fire before it reached 0. The ledger is a fixture here.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  SCRIPT="$(repo_root)/scripts/gh-quota-report.py"
  LOG="$BATS_TEST_TMPDIR/gh-quota.log"
}

teardown() {
  teardown_fake_home
}

# line AT CALLER REMAINING USED LOW [CALLS-JSON]: one ledger line.
line() {
  local calls="${6:-{\}}"
  printf '{"at":"%s","caller":"%s","remaining":%s,"limit":5000,"used":%s,"reset":"2026-11-24T23:40:31Z","floor":500,"low":%s,"skipped":%s,"gh_calls":%s,"calls":%s,"other_calls":{}}\n' \
    "$1" "$2" "$3" "$4" "$5" "$([ "$5" = true ] && echo '["map_close"]' || echo '[]')" \
    "$(python3 -c 'import json,sys; print(sum(json.loads(sys.argv[1]).values()))' "$calls")" "$calls" >>"$LOG"
}

run_report() { run python3 "$SCRIPT" --log "$LOG" --now 2026-11-24T23:30:00Z "$@"; }

@test "a missing or empty ledger says so and exits 0" {
  run_report
  [ "$status" -eq 0 ]
  [[ "$output" == *"no samples"* ]]
}

@test "the last N hours only, with the lowest quota seen and when" {
  line 2026-11-24T20:00:00Z tick-prep 100 4900 true '{"gh pr checks":3}'
  line 2026-11-24T22:40:00Z tick-prep 3000 2000 false '{"gh pr checks":3}'
  line 2026-11-24T23:20:00Z tick-prep 1200 3800 false '{"gh api":5}'
  run_report --hours 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 samples"* ]]
  [[ "$output" == *"lowest remaining: 1200 at 10:20 AEDT"* ]]
}

@test "spend by caller and kind, and what the ledger cannot attribute" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10,"gh pr checks":2}'
  line 2026-11-24T22:45:00Z ci-watch 3000 2000 false '{"gh pr checks":1}'
  line 2026-11-24T23:15:00Z tick-prep 2000 3000 false '{"gh api":20}'
  run_report --hours 1
  [ "$status" -eq 0 ]
  # used went 1000 -> 3000 across the window: 2000 spent by everyone. A pass reads the quota first and then
  # spends, so the last pass's 20 calls fall after the final reading: the 13 before it (tick-prep 12, ci-watch 1)
  # are the ones the ledger can set against the 2000.
  [[ "$output" == *"spent in the window: 2000"* ]]
  [[ "$output" == *"tick-prep: 12 gh calls"* ]]
  [[ "$output" == *"ci-watch: 1 gh calls"* ]]
  [[ "$output" == *"gh api: 10"* ]]
  [[ "$output" == *"not in the ledger: 1987"* ]]
}

@test "a quota reset inside the window is not counted as negative spend" {
  line 2026-11-24T22:35:00Z tick-prep 100 4900 true
  line 2026-11-24T22:50:00Z tick-prep 4900 100 false
  line 2026-11-24T23:15:00Z tick-prep 4000 1000 false
  run_report --hours 1
  [[ "$output" == *"spent in the window: 1000"* ]]
}

@test "floor verdict: a pass below the floor is a skip; a drop to 0 between passes is named" {
  line 2026-11-24T22:35:00Z tick-prep 3000 2000 false
  line 2026-11-24T22:50:00Z tick-prep 450 4550 true
  line 2026-11-24T23:05:00Z tick-prep 0 5000 true
  run_report --hours 1
  [[ "$output" == *"floor fired: 2 of 3 passes"* ]]
  [[ "$output" == *"quota reached 0 at 10:05 AEDT"* ]]
  [[ "$output" == *"floor fired before 0: 450 left at 09:50 AEDT"* ]]
}

@test "floor verdict: a quota that went from above the floor straight to 0 shows the floor could not fire" {
  line 2026-11-24T22:35:00Z tick-prep 2500 2500 false
  line 2026-11-24T23:05:00Z tick-prep 0 5000 true
  run_report --hours 1
  [[ "$output" == *"last pass before 0 saw 2500 left at 09:35 AEDT, above the floor"* ]]
}

@test "a line that is not JSON is skipped, not fatal" {
  echo 'garbage' >"$LOG"
  line 2026-11-24T23:15:00Z tick-prep 4000 1000 false
  run_report --hours 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 sample"* ]]
}

@test "times shown are Sydney times" {
  line 2026-11-24T23:15:00Z tick-prep 4000 1000 false
  run_report --hours 1
  [[ "$output" == *"10:15 AEDT"* ]]
}

@test "the report says whose quota the passes spent: the App, a loop token or the login (example_conf#1704)" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  line 2026-11-24T22:45:00Z ci-watch 3000 2000 false '{"gh pr checks":1}'
  line 2026-11-24T23:00:00Z tick-prep 2900 2100 false '{"gh api":4}'
  line 2026-11-24T23:15:00Z tick-prep 2000 3000 false '{"gh api":20}'
  sed -i '1s/"caller"/"auth":"login","caller"/;2s/"caller"/"auth":"app","caller"/;3s/"caller"/"auth":"app","caller"/' "$LOG"
  run_report --hours 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"quota of: app 2 passes, login 1 pass, unrecorded 1 pass"* ]]
}

@test "a ledger with no auth field at all prints no quota-of line" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  run_report --hours 1
  [[ "$output" != *"quota of:"* ]]
}

# example_conf#1726: a pass's cached `gh api` reads are recorded as `http` ({status: requests}); a 200 cost one core
# request and a 304 none, so the report says how many of the reads the cache answered for free.
@test "the cached reads are totalled: requests sent and requests answered by 304" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  sed -i '$ s/"other_calls":{}/"other_calls":{},"http":{"200":4,"304":30}/' "$LOG"
  line 2026-11-24T22:50:00Z tick-prep 3990 1010 false '{"gh api":10}'
  sed -i '$ s/"other_calls":{}/"other_calls":{},"http":{"200":2,"304":32}/' "$LOG"
  line 2026-11-24T23:15:00Z tick-prep 3980 1020 false '{"gh api":1}'
  run_report --hours 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"cached reads: 6 sent, 62 answered 304 (free)"* ]]
}

@test "a ledger with no cached reads prints no cached-reads line" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  line 2026-11-24T23:15:00Z tick-prep 3000 2000 false '{"gh api":20}'
  run_report --hours 1
  [[ "$output" != *"cached reads"* ]]
}

# example_conf#1700: hooks/gh-caller.sh logs one line per gh call by caller (gh-calls.log, beside the ledger), so the
# report can name the owner chat's and the workers' share, which the ledger could not attribute.
calls_line() { printf '{"at":"%s","caller":"%s","auth":"%s","cmd":"%s","session":"abcd1234"}\n' "$1" "$2" "$3" "$4" >>"$CALLS"; }

@test "gh calls by caller: counts per caller with the auth they ran with, newest window only" {
  CALLS="$BATS_TEST_TMPDIR/gh-calls.log"
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  calls_line 2026-11-24T20:00:00Z worker app "issue view"
  calls_line 2026-11-24T22:40:00Z worker app "run list"
  calls_line 2026-11-24T22:41:00Z worker app "pr checks"
  calls_line 2026-11-24T22:42:00Z worker login "pr merge"
  calls_line 2026-11-24T22:43:00Z owner login "issue list"
  calls_line 2026-11-24T22:44:00Z owner login "issue list"
  calls_line 2026-11-24T22:45:00Z owner login "pr view"
  run_report --hours 1 --calls-log "$CALLS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"gh calls by caller"* ]]
  [[ "$output" == *"owner: 3 (login 3)"* ]]
  [[ "$output" == *"worker: 3 (app 2, login 1)"* ]]
  [[ "$output" == *"issue list: 2"* ]]
}

@test "gh calls by caller: a missing calls log says the shim recorded nothing" {
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  run_report --hours 1 --calls-log "$BATS_TEST_TMPDIR/none.log"
  [ "$status" -eq 0 ]
  [[ "$output" == *"gh calls by caller: none recorded"* ]]
}

@test "gh calls by caller: shown even when the quota ledger has no samples in the window" {
  CALLS="$BATS_TEST_TMPDIR/gh-calls.log"
  calls_line 2026-11-24T22:45:00Z worker app "run list"
  run_report --hours 1 --calls-log "$CALLS"
  [[ "$output" == *"no samples"* ]]
  [[ "$output" == *"worker: 1 (app 1)"* ]]
}

@test "gh calls by caller: the default calls log sits beside the ledger" {
  CALLS="$BATS_TEST_TMPDIR/gh-calls.log"
  calls_line 2026-11-24T22:45:00Z owner login "issue view"
  line 2026-11-24T22:35:00Z tick-prep 4000 1000 false '{"gh api":10}'
  run_report --hours 1
  [[ "$output" == *"owner: 1 (login 1)"* ]]
}
