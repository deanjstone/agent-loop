#!/usr/bin/env bash
# GitHub writes for label edits and sub-issue and blocked_by links, paced
# (example_conf#1560): 165 `sub_issues` calls, 124 `--add-label` and 4 `label not found` in
# 10 days of ticks, each hand-built, each resolving the issue `.id` by hand and none spaced.
#
#   gh-paced.sh label <owner/repo#N> [--add <label>]... [--remove <label>]...
#   gh-paced.sh sub-issue <owner/repo#parent> <owner/repo#child | child number>
#   gh-paced.sh blocked-by <owner/repo#N> <owner/repo#blocker | blocker number>
#
# label: checks every --add label exists in the repo first (a missing one stops the call,
#   named, with nothing written), then one `gh issue edit`. sub-issue and blocked-by: reads the
#   child's or blocker's `.id` itself and posts it as `sub_issue_id` or `issue_id`; a bare number
#   means the same repo as the first issue.
#
# Pacing: each write waits until the interval has passed since the last write by any caller,
# under a lock on the state file, so a loop of calls (or two parallel ones) stays at one
# write a second. Reads are never paced. Exit 2 is a usage error, 1 a failed read or write.
#
# Env: GH_BIN (default gh); GH_PACED_INTERVAL seconds (default 1); GH_PACED_STATE (default
#      ~/.cache/argus/gh-paced.last).
set -uo pipefail

GH_BIN="${GH_BIN:-gh}"
INTERVAL="${GH_PACED_INTERVAL:-1}"
STATE="${GH_PACED_STATE:-$HOME/.cache/argus/gh-paced.last}"

usage() {
  sed -n 's/^#   gh-paced.sh/usage: gh-paced.sh/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

bad_usage() {
  echo "gh-paced: $*" >&2
  usage
}

fail() {
  echo "gh-paced: $*" >&2
  exit 1
}

# parse_issue <owner/repo#N>: sets ISSUE_REPO and ISSUE_NUMBER, or exits 2.
parse_issue() {
  [[ "$1" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]] || bad_usage "expected owner/repo#N, got '$1'"
  ISSUE_REPO="${BASH_REMATCH[1]}"
  ISSUE_NUMBER="${BASH_REMATCH[2]}"
}

# issue_id <repo> <number>: prints the issue's REST id, or fails.
issue_id() {
  local id
  id=$("$GH_BIN" api "repos/$1/issues/$2" --jq .id 2>/dev/null) || id=""
  [[ "$id" =~ ^[0-9]+$ ]] || fail "cannot read the id of $1#$2"
  echo "$id"
}

# paced <command...>: waits out the interval since the last write, runs the command, stamps
# the time after it. The lock is held across all three, so writers queue.
paced() {
  mkdir -p "$(dirname "$STATE")"
  (
    flock 9
    last=$(cat "$STATE" 2>/dev/null || echo 0)
    now=$(date +%s.%N)
    wait_for=$(awk -v last="$last" -v now="$now" -v interval="$INTERVAL" 'BEGIN { w = last + interval - now; if (w > 0) printf "%.3f", w; else print 0 }')
    [ "$wait_for" = 0 ] || sleep "$wait_for"
    "$@"
    exit_code=$?
    date +%s.%N >"$STATE"
    exit "$exit_code"
  ) 9>>"$STATE.lock"
}

[ $# -ge 2 ] || usage
COMMAND="$1"
parse_issue "$2"
shift 2

case "$COMMAND" in
  label)
    ADD=() REMOVE=()
    while [ $# -gt 0 ]; do
      case "$1" in
        --add)
          [ -n "${2:-}" ] || bad_usage "--add needs a label"
          ADD+=("$2")
          shift 2
          ;;
        --remove)
          [ -n "${2:-}" ] || bad_usage "--remove needs a label"
          REMOVE+=("$2")
          shift 2
          ;;
        *) bad_usage "unknown argument '$1'" ;;
      esac
    done
    [ $((${#ADD[@]} + ${#REMOVE[@]})) -gt 0 ] || bad_usage "label needs at least one --add or --remove"
    edit=("$GH_BIN" issue edit "$ISSUE_NUMBER" -R "$ISSUE_REPO")
    for label in "${ADD[@]}"; do
      encoded=$(jq -rn --arg l "$label" '$l | @uri')
      "$GH_BIN" api "repos/$ISSUE_REPO/labels/$encoded" >/dev/null 2>&1 \
        || fail "label not found: $label in $ISSUE_REPO"
      edit+=(--add-label "$label")
    done
    for label in "${REMOVE[@]}"; do
      edit+=(--remove-label "$label")
    done
    paced "${edit[@]}" || fail "the label edit on $ISSUE_REPO#$ISSUE_NUMBER failed"
    ;;
  sub-issue | blocked-by)
    [ $# -eq 1 ] || bad_usage "$COMMAND needs the other issue"
    if [[ "$1" =~ ^#?([0-9]+)$ ]]; then
      other_repo="$ISSUE_REPO"
      other_number="${BASH_REMATCH[1]}"
    else
      parent_repo="$ISSUE_REPO"
      parent_number="$ISSUE_NUMBER"
      parse_issue "$1"
      other_repo="$ISSUE_REPO"
      other_number="$ISSUE_NUMBER"
      ISSUE_REPO="$parent_repo"
      ISSUE_NUMBER="$parent_number"
    fi
    other_id=$(issue_id "$other_repo" "$other_number") || exit 1
    if [ "$COMMAND" = sub-issue ]; then
      endpoint="repos/$ISSUE_REPO/issues/$ISSUE_NUMBER/sub_issues"
      payload="{\"sub_issue_id\":$other_id}"
    else
      endpoint="repos/$ISSUE_REPO/issues/$ISSUE_NUMBER/dependencies/blocked_by"
      payload="{\"issue_id\":$other_id}"
    fi
    post() { echo "$payload" | "$GH_BIN" api -X POST "$endpoint" --input -; }
    paced post >/dev/null || fail "$COMMAND on $ISSUE_REPO#$ISSUE_NUMBER failed"
    ;;
  *) bad_usage "unknown command '$COMMAND'" ;;
esac
