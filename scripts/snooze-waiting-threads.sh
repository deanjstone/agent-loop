#!/usr/bin/env bash
# Plan the unsnooze and keep actions for the slot threads that a snooze still carries (example_conf#1770,
# config#2243, config#2882). The tick applies each line with t3_thread_organize. The script makes no T3 or GitHub
# call. It never plans a snooze, a re-snooze or a resume: waiting slot workers are grouped by
# slot-worker-groups.py (step 15a), and step 13a and Filling a slot (Order 1) own every resume.
#
#   snooze-waiting-threads.sh [--now <iso-utc>] [--dry-run] (--from-order [<work-order.json>] | < slots.json)
#
# slots.json is a JSON array; each entry has:
#   thread_id     the slot's worker thread
#   issue         owner/repo#N
#   host          the host of that thread
#   state         the slot's state: running | ready | parked | awaiting_ci
#   wait          needs_owner | awaiting_ci | blocked | none (none on a parked slot: it must stay visible)
#   blocker_open  accepted for the input shape; the plan no longer reads it
#   snoozed       true when T3 reads the thread as snoozed
#   snoozed_until ISO-8601 UTC, or null
#
# Output: one TSV line per slot: action, thread_id, until (or -), issue, host.
#   unsnooze  a running slot worker still carries a snooze, recorded or inherited from its group (config#2763)
#   keep      snoozed and left so: a ready slot, a waiting slot, or a snooze set by hand on a non-running slot
#   none      nothing to do
#
# --from-order reads `.snoozed.slots` of a tick work order (tick-prep.py; default
# ${LOOP_WAKE_STATE_DIR:-~/.argus/loop-wake}/work-order.json) and reads the live slot states, because the tick
# resumes and un-parks slots after that order was gathered: a slot that changed state is never snoozed.
# The planned snoozes are recorded in SNOOZE_RECORD (default snoozes.json beside the work order), so that only
# those are ever undone. --dry-run records nothing. SNOOZE_SLOTS_CMD: command run as `<cmd> --slots all`
# (default: hooks/directives_effective.py).
#
# Exit 0 on a plan, 1 when the input or the live slots cannot be read (never an empty plan), 2 on usage.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${LOOP_WAKE_STATE_DIR:-$HOME/.argus/loop-wake}"
RECORD="${SNOOZE_RECORD:-$STATE_DIR/snoozes.json}"
NOW="" ORDER="" DRY_RUN=""
JQ_TS='def ts: sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601;'

usage() {
  echo "usage: snooze-waiting-threads.sh [--now <iso-utc>] [--dry-run] (--from-order [<work-order.json>] | < slots.json)" >&2
  exit 2
}

fail() {
  echo "snooze-waiting-threads.sh: $1" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --now) [ $# -ge 2 ] || usage; NOW="$2"; shift ;;
    --from-order)
      if [ $# -ge 2 ] && [ "${2#--}" = "$2" ]; then ORDER="$2"; shift; else ORDER="$STATE_DIR/work-order.json"; fi ;;
    --dry-run) DRY_RUN=1 ;;
    *) usage ;;
  esac
  shift
done
[ -n "$NOW" ] || NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
jq -e -n --arg now "$NOW" "$JQ_TS"' $now | ts' >/dev/null 2>&1 || usage

LIVE=null
if [ -n "$ORDER" ]; then
  [ -r "$ORDER" ] || fail "no work order at $ORDER"
  SLOTS=$(jq -ec '.snoozed.slots | arrays' "$ORDER") || fail "no snoozed.slots in $ORDER (the snoozed step failed or did not run)"
  if [ "$SLOTS" != "[]" ]; then
    if [ -n "${SNOOZE_SLOTS_CMD:-}" ]; then read_slots=("$SNOOZE_SLOTS_CMD"); else read_slots=(python3 "$HERE/../hooks/directives_effective.py"); fi
    listing=$("${read_slots[@]}" --slots all) || fail "the live slot list could not be read"
    LIVE=$(jq -ec '.slots | arrays' <<<"$listing") || fail "the live slot list has no slots array"
  fi
else
  SLOTS=$(cat)
  jq -e 'type == "array"' <<<"$SLOTS" >/dev/null 2>&1 || fail "stdin is not a JSON array of slots"
fi

RECORDED='{}'
if [ -s "$RECORD" ]; then
  RECORDED=$(jq -ec 'objects' "$RECORD") || fail "$RECORD is not a JSON object"
fi

PLAN=$(jq -r --arg now "$NOW" --argjson live "$LIVE" --argjson recorded "$RECORDED" "$JQ_TS"'
  .[]
  | if ([.thread_id, .issue, .state] | all(type == "string")) then . else error("a slot lacks thread_id, issue or state") end
  | . as $e
  | (if $live == null then $e.state
     else ([$live[] | select(.issue == $e.issue and .thread_id == $e.thread_id) | .state][0]) as $s
       | if $s == $e.state or $s == "running" or $s == "ready" then $s else "changed" end
     end) as $state
  | (.wait // "none") as $wait
  | (.snoozed // false) as $snoozed
  | (.snoozed_until // null) as $until
  | ($recorded[.thread_id]) as $mine
  | ($mine != null and $until != null and ($mine | ts) == ($until | ts)) as $ours
  | (if $state == "changed" then "none"
     elif $state == "running" then (if $snoozed then "unsnooze" else "none" end)
     elif $wait == "none" then
       (if ($snoozed | not) then "none" elif $ours and $state != "ready" then "unsnooze" else "keep" end)
     elif $snoozed then "keep"
     else "none" end) as $action
  | [$action, .thread_id, "-", .issue, (.host // "-")]
  | @tsv
' <<<"$SLOTS") || fail "the slots could not be planned"

[ -n "$PLAN" ] || exit 0

if [ -z "$DRY_RUN" ]; then
  mkdir -p "$(dirname "$RECORD")" || fail "cannot create the directory of $RECORD"
  jq -cRn --arg now "$NOW" --argjson recorded "$RECORDED" "$JQ_TS"'
    reduce (inputs | split("\t") | select(.[0] == "snooze" or .[0] == "resnooze")) as $row
      ($recorded; .[$row[1]] = $row[2])
    | with_entries(select((.value | ts) > ($now | ts)))
  ' <<<"$PLAN" >"$RECORD.tmp" || fail "cannot write $RECORD.tmp"
  mv "$RECORD.tmp" "$RECORD" || fail "cannot write $RECORD"
fi

printf '%s\n' "$PLAN"
