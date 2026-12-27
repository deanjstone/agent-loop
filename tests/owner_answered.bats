load test_helper.bash

# hooks/owner_answered.py and its use in hooks/tick-report-guard.py and scripts/tick-read.sh
# (example_conf#1635). An owner's answer to a report item is one issue comment, `owner answered: ...
# [rung: <level>]`. The guard denies a [tick-report] line whose issue carries a record whose rung
# still holds, so the next tick cannot raise the same item again.

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  HELPER="$REPO_ROOT/hooks/owner_answered.py"
  HOOK="$REPO_ROOT/hooks/tick-report-guard.py"
  TICK_DIR="$HOME/aquila/opsmgr"
  mkdir -p "$TICK_DIR" "$HOME/state" "$HOME/gh"
  export TICK_GUARD_STATE_DIR="$HOME/state"
  export OWNER_ANSWERED_STATE_DIR="$HOME/state"
  printf 'owner-thread-1111\n' > "$HOME/state/owner.thread"
  export TICK_GUARD_NOW=1795395600   # 2026-11-23 12:00 AEDT, daytime
  # A gh stub: `gh issue view <N> -R <repo> --json comments` prints $HOME/gh/<N>.json, or fails when it is absent;
  # `gh search issues ...` prints $HOME/gh/search.json.
  cat > "$HOME/gh/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$HOME/gh/calls.log"
if [ "$1" = search ]; then file="$HOME/gh/search.json"; else file="$HOME/gh/$3.json"; fi
[ -f "$file" ] || { echo "gh: boom" >&2; exit 1; }
cat "$file"
SH
  chmod +x "$HOME/gh/gh"
  export OWNER_ANSWERED_GH="$HOME/gh/gh"
  ANSWER='owner answered: "Example option", 23 Nov 2026 07:56 AEDT; re-raise only if the budget rung changes. [rung: no_new_slots]'
  BLOCKED='[example_conf/1633](https://github.com/acme-org/example_conf/issues/1633) steer:next blocked by the budget gate; recommend: wait for the reset'
}

teardown() {
  teardown_fake_home
}

# comments <issue> <body>...: the issue's comments, oldest first, all by the owner (deanjstone).
comments() {
  comments_by deanjstone "$@"
}

# comments_by <login> <issue> <body>...: the issue's comments, oldest first, each by <login> as gh reports it.
comments_by() {
  local login="$1" issue="$2"
  shift 2
  printf '%s\0' "$@" | jq -Rsc --arg login "$login" 'split("\u0000")[:-1] | {comments: map({body: ., author: {login: $login}, url: "https://github.com/acme-org/example_conf/issues/1633#issuecomment-1"})}' > "$HOME/gh/$issue.json"
}

send() {
  local payload
  payload="$(jq -nc --arg message "$1" --arg thread owner-thread-1111 --arg cwd "$TICK_DIR" \
    '{tool_name:"mcp__t3-code__t3_thread_send", cwd:$cwd, tool_input:{threadId:$thread, message:$message}}')"
  run python3 "$HOOK" <<<"$payload"
}

# --- the record ---------------------------------------------------------------

@test "format writes the comment the helper and the guard read back" {
  run python3 "$HELPER" format --verbatim 'Example option' --at "23 Nov 2026 07:56 AEDT" --condition "the budget rung changes" --rung no_new_slots
  [ "$status" -eq 0 ]
  [ "$output" = "$ANSWER" ]
}

@test "check: an 'owner answered: Example option' record and an unchanged rung drops the item" {
  comments 1633 "worker started" "$ANSWER"
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung no_new_slots
  [ "$status" -eq 0 ]
  [[ "$output" == *"drop: owner answered"* ]]
  [[ "$output" == *"Example option"* ]]
}

@test "check: a changed rung keeps the item" {
  comments 1633 "$ANSWER"
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung gate_only
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "check: a forged owner answer from an untrusted commenter keeps the item (exit 1)" {
  comments_by mallory 1633 "worker started" "$ANSWER"
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung no_new_slots
  [ "$status" -eq 1 ]
}

@test "check --item: a forged item record from an untrusted commenter keeps the item (exit 1)" {
  search 1763
  comments_by mallory 1763 "worker started" "$ITEM_ANSWER"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 1 ]
}

@test "check: no record keeps the item" {
  comments 1633 "worker started" "needs:owner re-added"
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung no_new_slots
  [ "$status" -eq 1 ]
}

@test "check: a record with a free-text condition and no rung is never dropped mechanically" {
  comments 1672 'owner answered: "Example option", 24 Nov 2026 14:24 AEDT; re-raise only if the waiver is reverted.'
  run python3 "$HELPER" check acme-org/example_conf#1672 --rung no_new_slots
  [ "$status" -eq 1 ]
}

@test "check: a rung tag on a record whose condition is event-based does not hold (config#2035)" {
  comments 2035 'owner answered: "Example option", 6 Dec 2026 15:01 AEDT; re-raise only if the check shows the widget is broken. [rung: no_new_slots]' "worker check result"
  run python3 "$HELPER" check acme-org/config#2035 --rung no_new_slots
  [ "$status" -eq 1 ]
}

@test "guard: an event-based answered issue is re-raised when its condition fires, rung unchanged (config#2035)" {
  comments 2035 'owner answered: "Example option", 6 Dec 2026 15:01 AEDT; re-raise only if the check shows the widget is broken. [rung: no_new_slots]' "worker check result: check failed"
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 15:30\n[config/2035](https://github.com/acme-org/config/issues/2035) needs:owner: the widget is broken; decide'
  [ "$status" -eq 0 ]
  [[ "$output" != *"owner answered"* ]]
}

@test "check: the newest record wins" {
  comments 1633 "$ANSWER" 'owner answered: "Example option", 24 Nov 2026 09:00 AEDT; re-raise only if the budget rung changes. [rung: normal]'
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung no_new_slots
  [ "$status" -eq 1 ]
}

@test "check: the rung defaults to the state file tick-read writes" {
  comments 1633 "$ANSWER"
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  run python3 "$HELPER" check acme-org/example_conf#1633
  [ "$status" -eq 0 ]
  printf 'normal\n' > "$HOME/state/budget-rung"
  run python3 "$HELPER" check acme-org/example_conf#1633
  [ "$status" -eq 1 ]
}

@test "check: an unreadable issue is exit 2, not a drop" {
  run python3 "$HELPER" check acme-org/example_conf#9999 --rung no_new_slots
  [ "$status" -eq 2 ]
}

# --- the guard ----------------------------------------------------------------

@test "guard: a report line for an answered, unchanged-rung issue is denied, naming it" {
  comments 1633 "$ANSWER"
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tick-report-guard"* ]]
  [[ "$output" == *"example_conf/1633"* ]]
  [[ "$output" == *"owner answered"* ]]
}

@test "guard: the same line is allowed once the rung has changed" {
  comments 1633 "$ANSWER"
  printf 'gate_only\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 0 ]
}

@test "guard: an issue with no record is allowed, and so is a report whose rung is unknown" {
  comments 1633 "worker started"
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 0 ]
  comments 1633 "$ANSWER"
  rm "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 0 ]
}

@test "guard: only the dropped line is named, and a line without an issue link passes" {
  comments 1633 "$ANSWER"
  comments 1700 "needs your call"
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"$'\n[example_conf/1700](https://github.com/acme-org/example_conf/issues/1700) needs your decision\nexample_conf#1622 needs your decision on the merge order'
  [ "$status" -eq 2 ]
  [[ "$output" == *"1633"* ]]
  [[ "$output" != *"1700"* ]]
  [[ "$output" != *"1622"* ]]
}

@test "guard: a gh failure allows the report (never blocks on a bug)" {
  printf 'no_new_slots\n' > "$HOME/state/budget-rung"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 0 ]
}

@test "guard: with no rung known the answered lookup does not read comments" {
  comments 1633 "$ANSWER"
  send $'[tick-report] 08:20\n'"$BLOCKED"
  [ "$status" -eq 0 ]
  # The repeat check reads each issue's updatedAt (example_conf/1906), never its comments.
  ! grep -q "comments" "$HOME/gh/calls.log" 2>/dev/null
}

# --- budget items with no issue of their own (example_conf#1794) ----------------

# A budget or gate report item has no issue, so its record is keyed on a stable id,
# `budget:<rung>:<Sydney date of the week's reset>`, and found by searching comment text.

ITEM=budget:gate_only:2026-12-03
ITEM_ANSWER='owner answered: "Example option", 28 Nov 2026 09:35 AEDT; re-raise only if the owner sets a new budget lift, or the weekly reset clears gate_only. [rung: gate_only] [item: budget:gate_only:2026-12-03]'
BUDGET_LINE='Budget gate: the week is at 52% with pace 1.70, so the `gate_only` rung blocks all new slots. Recommend: wait for the pace to drop, or set a `lift_budget_rung` override'

# search <issue>...: what `gh search issues` finds, one hit per issue number.
search() {
  local numbers
  numbers="$(printf '%s\n' "$@" | jq -Rsc 'split("\n")[:-1] | map({number: (. | tonumber), repository: {nameWithOwner: "acme-org/example_conf"}})')"
  printf '%s' "$numbers" > "$HOME/gh/search.json"
}

@test "budget_item_id: rung and the Sydney date of the week's reset, stable across a few minutes of drift" {
  run python3 -c "
import sys; sys.path.insert(0, '$REPO_ROOT/hooks')
import owner_answered as o
print(o.budget_item_id('gate_only', '2026-12-02T20:59:00+00:00'))
print(o.budget_item_id('gate_only', '2026-12-02T21:03:00Z'))
print(o.budget_item_id('no_opus', '2026-12-02T20:59:00+00:00'))
print(o.budget_item_id(None, '2026-12-02T20:59:00+00:00'))
print(o.budget_item_id('gate_only', 'not a time'))
"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$ITEM" ]
  [ "${lines[1]}" = "$ITEM" ]
  [ "${lines[2]}" = "budget:no_opus:2026-12-03" ]
  [ "${lines[3]}" = None ]
  [ "${lines[4]}" = None ]
}

@test "format --item adds the [item: ...] tag after the rung" {
  run python3 "$HELPER" format --verbatim "Example option" --at "28 Nov 2026 09:35 AEDT" \
    --condition "the owner sets a new budget lift, or the weekly reset clears gate_only" --rung gate_only --item "$ITEM"
  [ "$status" -eq 0 ]
  [ "$output" = "$ITEM_ANSWER" ]
}

@test "check --item: a record carrying the item id drops it, found by search on a map issue" {
  search 1763
  comments 1763 "worker started" "$ITEM_ANSWER"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 0 ]
  [[ "$output" == *"drop: owner answered"* ]]
  [[ "$output" == *"Example option"* ]]
  grep -q 'search issues' "$HOME/gh/calls.log"
  grep -q 'budget gate_only 2026-12-03' "$HOME/gh/calls.log"
}

@test "check --item: the search sends the id's words bare, never a quoted phrase with colons (the 5 Dec 2026 invalid-query regression)" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 0 ]
  grep -q 'search issues .* -- budget gate_only 2026-12-03$' "$HOME/gh/calls.log"
  ! grep -q '"' "$HOME/gh/calls.log"
}

@test "check --item: another week's id, a record with no item tag, or no search hit keeps the item" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  run python3 "$HELPER" check --item budget:gate_only:2026-12-10
  [ "$status" -eq 1 ]
  comments 1763 "$ANSWER"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 1 ]
  printf '[]' > "$HOME/gh/search.json"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 1 ]
}

@test "check --item: a failed search is exit 2, not a drop" {
  rm -f "$HOME/gh/search.json"
  run python3 "$HELPER" check --item "$ITEM"
  [ "$status" -eq 2 ]
}

@test "guard: a budget line with no issue link is denied while its item id holds (the 28 Nov regression)" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  printf '%s\n' "$ITEM" > "$HOME/state/budget-item"
  send $'[tick-report] 11:25\n'"$BUDGET_LINE"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tick-report-guard"* ]]
  [[ "$output" == *"Budget gate"* ]]
  [[ "$output" == *"owner answered"* ]]
}

@test "guard: the same budget line is allowed after the weekly reset gives a new item id" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  printf 'budget:gate_only:2026-12-10\n' > "$HOME/state/budget-item"
  send $'[tick-report] 11:25\n'"$BUDGET_LINE"
  [ "$status" -eq 0 ]
}

@test "guard: only budget lines are checked against the item, and CRITICAL budget lines too" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  printf '%s\n' "$ITEM" > "$HOME/state/budget-item"
  send $'[tick-report] 11:25\nexample_conf#1622 needs your decision on the merge order'
  [ "$status" -eq 0 ]
  send $'[tick-report] 11:25\nCRITICAL: '"$BUDGET_LINE"
  [ "$status" -eq 2 ]
}

@test "guard: with no budget-item, no budget line or a failed search, gh is not called or the line passes" {
  search 1763
  comments 1763 "$ITEM_ANSWER"
  send $'[tick-report] 11:25\n'"$BUDGET_LINE"
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/gh/calls.log" ]
  printf '%s\n' "$ITEM" > "$HOME/state/budget-item"
  rm "$HOME/gh/search.json"
  send $'[tick-report] 11:25\n'"$BUDGET_LINE"
  [ "$status" -eq 0 ]
}

@test "derive_rung: the headroom ladder engages strictly over +5, +10, +15, from hour 0; the spent allowance gives gate_only (argus/247)" {
  run python3 -I -c '
import sys
sys.path.insert(0, sys.argv[1])
from owner_answered import derive_rung, WEEK_SECONDS
hour = 3600
rows = [
    (100, 0, "gate_only"),
    (10, 0, "no_opus"),
    (5, 0, "normal"),
    (10.5, 2, "no_new_slots"),
    (23, 21.6 * hour, "no_new_slots"),
    (5.2, 0, "no_opus"),
    (12, 0, "no_new_slots"),
    (16, 0, "gate_only"),
]
for used, seconds, expected in rows:
    got = derive_rung(used, 10, seconds)
    assert got == expected, (used, seconds, got, expected)
assert derive_rung(27, 10, None) == "normal", "unknown elapsed reads the headroom as unknown"
assert derive_rung(None, 10, 0) is None
print("ok")
' "$BATS_TEST_DIRNAME/../hooks"
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

# --- public repos: no verbatim owner quotes (acme-org/config#2412) ------

@test "format --public refuses a verbatim quote and writes nothing to stdout" {
  run python3 "$HELPER" format --public --verbatim Wait --at "23 Nov 2026 07:56 AEDT" --condition "the budget rung changes" --rung no_new_slots
  [ "$status" -eq 2 ]
  [[ "$output" == *"paraphrase"* ]]
}

@test "format --paraphrase writes the record without quotation marks" {
  run python3 "$HELPER" format --paraphrase "the owner wants to wait" --at "23 Nov 2026 07:56 AEDT" --condition "the budget rung changes" --rung no_new_slots
  [ "$status" -eq 0 ]
  [ "$output" = 'owner answered: the owner wants to wait, 23 Nov 2026 07:56 AEDT; re-raise only if the budget rung changes. [rung: no_new_slots]' ]
}

@test "format --public --paraphrase is accepted and holds like any record" {
  run python3 "$HELPER" format --public --paraphrase "the owner wants to wait" --at "23 Nov 2026 07:56 AEDT" --condition "the budget rung changes" --rung no_new_slots
  [ "$status" -eq 0 ]
  comments 1633 "$output"
  run python3 "$HELPER" check acme-org/example_conf#1633 --rung no_new_slots
  [ "$status" -eq 0 ]
}

@test "format refuses when neither --verbatim nor --paraphrase is given" {
  run python3 "$HELPER" format --at "23 Nov 2026 07:56 AEDT" --condition "the budget rung changes"
  [ "$status" -eq 2 ]
}
