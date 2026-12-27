#!/usr/bin/env bats
#
# hooks/gh-quota-guard.py (example_conf#1727): a PreToolUse hook that holds `gh` calls (not the work)
# while the shared core quota is under its reserve. Exit 2 with the reset time to block; exit 0 otherwise,
# and always 0 when it cannot tell. gh is a stub, the clock is GH_QUOTA_NOW.

bats_require_minimum_version 1.5.0
load test_helper.bash

NOW=1795900000

setup() {
  setup_fake_home
  GUARD="$(repo_root)/hooks/gh-quota-guard.py"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  export STUB
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "api rate_limit" ] || { echo "unexpected: $*" >&2; exit 2; }
echo "$*" >>"$STUB/rate.log"
[ ! -f "$STUB/rate_fails" ] || exit 1
cat "$STUB/rate.json"
SH
  chmod +x "$STUB/gh"
  export GH_QUOTA_GH_BIN="$STUB/gh" GH_QUOTA_STATE="$HOME/gh-quota.json" GH_QUOTA_NOW="$NOW"
  unset GH_TOKEN GITHUB_TOKEN GITHUB_ACTIONS GH_QUOTA_GATE GH_QUOTA_RESERVE
  printf '{"resources":{"core":{"limit":5000,"remaining":0,"reset":%s}}}\n' "$((NOW + 1800))" >"$STUB/rate.json"
}

teardown() { teardown_fake_home; }

free_quota() {
  printf '{"resources":{"core":{"limit":5000,"remaining":4000,"reset":%s}}}\n' "$((NOW + 1800))" >"$STUB/rate.json"
}

# guard <command>: the hook's verdict for one Bash command
guard() {
  jq -nc --arg command "$1" '{tool_name:"Bash", tool_input:{command:$command}}' | python3 "$GUARD"
}

@test "a gh call is blocked while the quota is held, with the reset time and 'do not retry in a loop'" {
  run --separate-stderr guard "gh pr list -R acme-org/example_conf"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"quota: GitHub core quota held: 0 of 5000 left"* ]]
  [[ "$stderr" == *"AEDT"* || "$stderr" == *"AEST"* ]]
  [[ "$stderr" == *"Do not retry it in a loop"* ]]
}

@test "the same call passes once the quota is back" {
  free_quota
  run guard "gh pr list -R acme-org/example_conf"
  [ "$status" -eq 0 ]
}

@test "a gh call hidden in a pipeline, a subshell, an assignment or a loop is blocked; git, ls and echo are not" {
  for command in \
    "cd /tmp && gh issue view 5" \
    "echo \$(gh api repos/a/b/pulls)" \
    "GH_TOKEN=x gh pr checks 7" \
    "for n in 1 2; do gh pr view \$n; done" \
    "/usr/bin/gh run list | head" \
    "bash scripts/gh-loop.sh issue list" \
    "gh-backoff.sh gh pr list"; do
    run guard "$command"
    [ "$status" -eq 2 ] || { echo "not blocked: $command"; return 1; }
  done
  for command in "git push origin HEAD" "ls -la" "echo gh is down" "bash scripts/check.sh"; do
    run guard "$command"
    [ "$status" -eq 0 ] || { echo "blocked: $command"; return 1; }
  done
}

@test "the gate's own read and gh calls that never reach the API are not blocked" {
  for command in "gh api rate_limit" "gh api rate_limit --jq .resources" "gh auth status" "gh --version" "gh config get editor"; do
    run guard "$command"
    [ "$status" -eq 0 ] || { echo "blocked: $command"; return 1; }
  done
}

@test "GH_QUOTA_GATE=off on the command, or a GitHub Actions runner, passes the call" {
  run guard "GH_QUOTA_GATE=off gh pr merge 5 --rebase"
  [ "$status" -eq 0 ]
  GITHUB_ACTIONS=true run guard "gh run list"
  [ "$status" -eq 0 ]
}

@test "it fails open: an unreadable quota, bad input and an empty command all pass" {
  touch "$STUB/rate_fails"
  run guard "gh pr list"
  [ "$status" -eq 0 ]
  run bash -c "echo 'not json' | python3 '$GUARD'"
  [ "$status" -eq 0 ]
  run bash -c "echo '{\"tool_input\":{}}' | python3 '$GUARD'"
  [ "$status" -eq 0 ]
}

@test "a held quota is read once, not on every call" {
  guard "gh pr list" || true
  guard "gh issue list" || true
  guard "gh run list" || true
  [ "$(wc -l <"$STUB/rate.log")" -eq 1 ]
}
