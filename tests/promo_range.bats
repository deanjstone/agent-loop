#!/usr/bin/env bats
#
# scripts/promo_range.py (config#2641): decides which SHA of a deploy range gets its promotion
# flag. Input: the range's commits oldest first, each with its files and tickets, and each
# ticket's state. Output: the flag SHA (or a hold), the unverified tickets in the flag's range,
# the risky kinds in it, and whether a substantive failure withdraws the flag.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  DECIDE="$ROOT/scripts/promo_range.py"
}

# decide <json>: the decision on stdout
decide() {
  printf '%s' "$1" | python3 -I "$DECIDE" decide
}

# commit <sha> <date> <files-csv> <ticket>...: one commit object (tickets may be empty), green CI
commit() {
  commit_ci "$1" green "$2" "$3" "${@:4}"
}

# commit_ci <sha> <ci green|red|pending|none> <date> <files-csv> <ticket>...: one commit object
commit_ci() {
  local sha="$1" ci="$2" date="$3" files="$4"
  shift 4
  jq -nc --arg sha "$sha" --arg ci "$ci" --arg date "$date" --arg files "$files" --args \
    '{sha: $sha, ci: $ci, summary: ("commit " + $sha), date: $date,
      files: (if $files == "" then [] else ($files | split(",")) end),
      tickets: $ARGS.positional}' "$@"
}

# state <closed_completed true|false> <verified_at|null>
state() {
  jq -nc --argjson closed "$1" --arg at "$2" \
    '{closed_completed: $closed, verified_at: (if $at == "null" then null else $at end)}'
}

# range <commits-json-array> <tickets-json-object> [failures-json-array]
range() {
  jq -nc --argjson commits "$1" --argjson tickets "$2" --argjson failures "${3:-[]}" \
    '{commits: $commits, tickets: $tickets, failures: $failures}'
}

@test "a safe commit with an unverified ticket is flagged, and the ticket is named" {
  input=$(range "[$(commit aaa1 2026-12-20T01:00:00Z src/a.ts owner/repo#7)]" \
    '{"owner/repo#7": '"$(state true null)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = aaa1 ]
  [ "$(jq -r '.unverified[0].issue' <<<"$output")" = "owner/repo#7" ]
  [ "$(jq -r .held <<<"$output")" = null ]
}

@test "a risky commit that is unverified holds the flag, and names the risky kind" {
  input=$(range "[$(commit bbb1 2026-12-20T01:00:00Z supabase/migrations/9.sql owner/repo#8)]" \
    '{"owner/repo#8": '"$(state true null)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = null ]
  [ "$(jq -r .held <<<"$output")" = "risky-unverified" ]
  [ "$(jq -r '.risky_kinds | join(",")' <<<"$output")" = "migration" ]
}

@test "a held risky commit that names no ticket reports the held SHA with no tickets" {
  input=$(range "[$(commit bbb1 2026-12-20T01:00:00Z supabase/migrations/9.sql)]" '{}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .held <<<"$output")" = "risky-unverified" ]
  [ "$(jq -r .held_sha <<<"$output")" = bbb1 ]
  [ "$(jq -r '.held_tickets | length' <<<"$output")" = 0 ]
}

@test "a safe commit below an unverified risky one is flagged, so safe work is not held" {
  input=$(range "[$(commit c001 2026-12-20T01:00:00Z src/a.ts owner/repo#1),$(commit c002 2026-12-20T02:00:00Z scripts/install-x.sh owner/repo#2),$(commit c003 2026-12-20T03:00:00Z src/b.ts owner/repo#3)]" \
    '{"owner/repo#1": '"$(state true 2026-12-21T00:00:00Z)"', "owner/repo#2": '"$(state true null)"', "owner/repo#3": '"$(state true null)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = c001 ]
  [ "$(jq -r .held <<<"$output")" = null ]
  [ "$(jq -r '.risky_kinds | join(",")' <<<"$output")" = "" ]
}

@test "a risky commit verified in time is flagged with its risky kind still named" {
  input=$(range "[$(commit d001 2026-12-20T01:00:00Z deploy.sh owner/repo#4)]" \
    '{"owner/repo#4": '"$(state true 2026-12-21T00:00:00Z)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = d001 ]
  [ "$(jq -r '.risky_kinds | join(",")' <<<"$output")" = "installer" ]
  [ "$(jq '.unverified | length' <<<"$output")" = 0 ]
}

@test "a range commit whose files could not be read is risky, so it holds" {
  input=$(range "[$(commit e001 2026-12-20T01:00:00Z "" owner/repo#5)]" \
    '{"owner/repo#5": '"$(state true 2026-12-21T00:00:00Z)"'}')
  input=$(jq '.commits[0].files = null' <<<"$input")
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .held <<<"$output")" = "risky-unverified" ]
}

@test "a reopened ticket is unverified even with a Verified comment" {
  input=$(range "[$(commit f001 2026-12-20T01:00:00Z src/a.ts owner/repo#6)]" \
    '{"owner/repo#6": '"$(state false 2026-12-21T00:00:00Z)"'}')
  run decide "$input"
  [ "$(jq -r '.unverified[0].issue' <<<"$output")" = "owner/repo#6" ]
}

@test "a commit merged after its ticket's Verified comment is unverified" {
  input=$(range "[$(commit 0a01 2026-12-22T09:00:00Z src/a.ts owner/repo#9)]" \
    '{"owner/repo#9": '"$(state true 2026-12-21T00:00:00Z)"'}')
  run decide "$input"
  [ "$(jq -r '.unverified[0].issue' <<<"$output")" = "owner/repo#9" ]
}

@test "a commit with no ticket is unverified" {
  input=$(range "[$(commit 0b01 2026-12-20T01:00:00Z src/a.ts)]" '{}')
  run decide "$input"
  [ "$(jq -r .sha <<<"$output")" = 0b01 ]
  [ "$(jq '.unverified | length' <<<"$output")" = 1 ]
  [ "$(jq -r '.unverified[0].issue' <<<"$output")" = null ]
}

@test "a paperwork failure alone does not withdraw the flag" {
  input=$(range "[$(commit 0c01 2026-12-20T01:00:00Z src/a.ts owner/repo#10)]" \
    '{"owner/repo#10": '"$(state true null)"'}' '[{"sha":"0c01","kind":"paperwork"}]')
  run decide "$input"
  [ "$(jq -r .withdraw <<<"$output")" = false ]
}

@test "a substantive failure on a commit in the flag's range withdraws the flag" {
  input=$(range "[$(commit 0d01 2026-12-20T01:00:00Z src/a.ts owner/repo#11)]" \
    '{"owner/repo#11": '"$(state true null)"'}' '[{"sha":"0d01","kind":"substantive"}]')
  run decide "$input"
  [ "$(jq -r .withdraw <<<"$output")" = true ]
}

@test "a red commit below the risky one is not flagged: the next older green commit is" {
  input=$(range "[$(commit_ci a001 green 2026-12-20T01:00:00Z src/a.ts),$(commit_ci b001 red 2026-12-20T02:00:00Z src/b.ts),$(commit_ci r001 green 2026-12-20T03:00:00Z supabase/migrations/9.sql owner/repo#20)]" \
    '{"owner/repo#20": '"$(state true null)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = a001 ]
  [ "$(jq -r .held <<<"$output")" = null ]
}

@test "a commit with no push run below the risky one is not flagged either" {
  input=$(range "[$(commit_ci a002 green 2026-12-20T01:00:00Z src/a.ts),$(commit_ci b002 none 2026-12-20T02:00:00Z src/b.ts),$(commit_ci r002 green 2026-12-20T03:00:00Z supabase/migrations/9.sql owner/repo#21)]" \
    '{"owner/repo#21": '"$(state true null)"'}')
  run decide "$input"
  [ "$(jq -r .sha <<<"$output")" = a002 ]
}

@test "a red head with no risky commit flags the newest green commit, not the head" {
  input=$(range "[$(commit_ci h001 green 2026-12-20T01:00:00Z src/a.ts),$(commit_ci h002 red 2026-12-20T02:00:00Z src/b.ts)]" '{}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = h001 ]
}

@test "no green commit below the risky one holds with no-green-commit and names no SHA" {
  input=$(range "[$(commit_ci g001 red 2026-12-20T01:00:00Z src/a.ts),$(commit_ci g002 none 2026-12-20T02:00:00Z src/b.ts),$(commit_ci g003 green 2026-12-20T03:00:00Z supabase/migrations/9.sql owner/repo#22)]" \
    '{"owner/repo#22": '"$(state true null)"'}')
  run decide "$input"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = null ]
  [ "$(jq -r .held <<<"$output")" = no-green-commit ]
}

@test "a commit whose CI is unknown is not green: it cannot be flagged" {
  input=$(range "[$(commit_ci a003 green 2026-12-20T01:00:00Z src/a.ts)]" '{}')
  input=$(jq '.commits[0].ci = "unknown"' <<<"$input")
  run decide "$input"
  [ "$(jq -r .held <<<"$output")" = no-green-commit ]
}

@test "a bad command is a usage error" {
  run bash -c "printf '{}' | python3 -I '$DECIDE' nonsense"
  [ "$status" -eq 2 ]
}
