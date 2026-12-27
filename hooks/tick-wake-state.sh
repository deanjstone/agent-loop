#!/usr/bin/env bash
# Sourced, never run: the wake-merge state that keeps at most one orchestrator tick active or
# queued (example_conf#1569; owner decision, 21 Nov 2026). Read by hooks/tick-webhook-post.sh and hooks/loop-wake.sh, written by both and by
# scripts/tick-read.sh. Needs STATE_DIR (the loop-wake directory).
#
# Three files, each holding epoch seconds:
#   tick-queued       a wake was posted or sent and no tick has started since. tick-read.sh, the
#                     tick's first call, clears it. Stale after TICK_WAKE_QUEUED_MAX (600 s).
#   tick-running      set by tick-read.sh at the start of a tick, cleared by `tick-read.sh --end`.
#                     Stale after TICK_WAKE_RUNNING_MAX (1800 s), so a tick that never reached its
#                     end does not hold back wakes for long.
#   tick-wake.merged  one line per wake that found a tick queued or running and merged into it.
#                     tick-read.sh clears it at the start of a tick (the wake is that tick's), and
#                     `--end` reports and clears it: a wake that arrived during the tick makes the
#                     same turn run the checklist once more, in place of a second run.

TICK_WAKE_QUEUED_FILE="$STATE_DIR/tick-queued"
TICK_WAKE_RUNNING_FILE="$STATE_DIR/tick-running"
TICK_WAKE_MERGED_FILE="$STATE_DIR/tick-wake.merged"
TICK_WAKE_QUEUED_MAX="${TICK_WAKE_QUEUED_MAX:-600}"
TICK_WAKE_RUNNING_MAX="${TICK_WAKE_RUNNING_MAX:-1800}"

# tick_wake_fresh FILE MAX: succeeds when FILE holds an epoch second less than MAX seconds old.
tick_wake_fresh() {
  local stamp
  stamp=$(head -n1 "$1" 2>/dev/null | tr -d '[:space:]')
  [[ "$stamp" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - stamp )) -lt "$2" ]
}

# tick_wake_active: a tick is queued (posted, not yet started) or running.
tick_wake_active() {
  tick_wake_fresh "$TICK_WAKE_QUEUED_FILE" "$TICK_WAKE_QUEUED_MAX" \
    || tick_wake_fresh "$TICK_WAKE_RUNNING_FILE" "$TICK_WAKE_RUNNING_MAX"
}

# tick_wake_mark_queued: a run was just posted or sent.
tick_wake_mark_queued() {
  date +%s >"$TICK_WAKE_QUEUED_FILE"
}

# tick_wake_merge: this wake joins the tick that is queued or running.
tick_wake_merge() {
  date +%s >>"$TICK_WAKE_MERGED_FILE"
}
