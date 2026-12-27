#!/usr/bin/env bash
# Wake the orchestrator tick by POSTing its webhook (example_conf#1536, decision 2 of
# example_conf#1426). /report-to-aquila runs this after slot_report.
#
# Usage: tick-webhook-post.sh <issue> <outcome>
#        tick-webhook-post.sh --relay <text>
#        tick-webhook-post.sh --steer-sent <text>
#
# The body is {"issue": ..., "outcome": ...}. For a child thread <issue> is its thread id (the tick
# reads the real state, so the body is a hint).
#
# --relay (example_conf#1682) is the owner chat's relay to the tick: a thread send resumes the tick
# thread's one long-lived provider session (up to 960k tokens of context), a webhook run starts fresh.
# The text goes first to <state>/owner-relay.queue, one JSON line {"at","text"}, which scripts/tick-read.sh
# hands to the tick and moves aside; the POST body is {"source": "owner-relay"} with no text, because the
# schedule's coalesceKey may merge two POSTs into one run and a body would then be the only copy. The
# queue is written before any exit below, so a failed POST (exit 3, 4 or 5) loses nothing. An `owner-answered`
# outcome or a --relay also leaves <state>/needs-owner.stale (example_conf#1838). The URL is read from
# ~/.argus/loop-wake/tick-webhook.url (TICK_WEBHOOK_FILE overrides it) and is a secret:
# it goes to curl through a `--config -` on stdin, never on a command line, and is never
# printed. The schedule's dedupe.coalesceKey merges reports that arrive close together.
#
# config#2585: on a fallback exit (3, 4 or 5) the chat sends one thread send, and the helper prints the
# mode it must use: `send mode: steer` when the tick thread (~/.argus/loop-wake/direction.thread, read
# with `t3 thread show`, the CLI of t3_thread_read) has an active run (`activeRunId` set or `status`
# running), else `send mode: queue` when it is idle or its state cannot be read, so a relay is never
# lost. After a successful steer send the chat records the text with `--steer-sent <text>`
# (<state>/owner-relay.steered); scripts/tick-read.sh's owner-relay.queue read skips that queued copy
# once, so a relay received by steer is not read again.
#
# At most one tick run is active or queued (example_conf#1569; the T3 merge setting is not in force,
# so the merge is here). A wake that finds a tick queued or running POSTs nothing, records itself in
# <state>/tick-wake.merged for the tick's end-of-tick re-check and exits 0 (the skill then sends no
# nudge either, which would queue a run too). A wake that posts marks <state>/tick-queued. The state
# is hooks/tick-wake-state.sh's; <state> is LOOP_WAKE_STATE_DIR (default ~/.argus/loop-wake).
#
# Exit codes (the skill sends the [afk-nudge] thread message on any non-zero exit, in the mode the
# helper prints: steer when the tick thread has an active run, queue when idle or unreadable):
#   0  posted, answer was 2xx; or merged into a tick already queued or running (nothing posted)
#   2  usage error
#   3  no URL file (or empty): the webhook is not set up on this host
#   4  the POST failed (curl error, non-2xx answer) or the URL is unusable
#   5  a --relay merged into a running marker only (example_conf#1863): the text is queued, but the
#      tick may be dead and nothing read it, so the chat sends one thread send, as for 3 and 4, in
#      the printed send mode (steer when the tick thread has an active run, queue when idle or
#      unreadable)
set -uo pipefail

relay_text=""
steer_sent_text=""
if [ "${1:-}" = "--relay" ]; then
  if [ "$#" -ne 2 ] || [ -z "$2" ]; then
    echo "usage: tick-webhook-post.sh --relay <text>" >&2
    exit 2
  fi
  relay_text="$2"
  issue="owner-relay"
  outcome="relay"
elif [ "${1:-}" = "--steer-sent" ]; then
  if [ "$#" -ne 2 ] || [ -z "$2" ]; then
    echo "usage: tick-webhook-post.sh --steer-sent <text>" >&2
    exit 2
  fi
  steer_sent_text="$2"
elif [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: tick-webhook-post.sh <issue> <outcome> | --relay <text> | --steer-sent <text>" >&2
  exit 2
else
  issue="$1"
  outcome="$2"
fi

STATE_DIR="${LOOP_WAKE_STATE_DIR:-$HOME/.argus/loop-wake}"
# shellcheck source=hooks/tick-wake-state.sh
source "$(dirname "${BASH_SOURCE[0]}")/tick-wake-state.sh"

mkdir -p "$STATE_DIR"
if [ -n "$steer_sent_text" ]; then
  steered_line="$(jq -cn --arg at "$(date -u +%FT%TZ)" --arg text "$steer_sent_text" '{at: $at, text: $text}')" || {
    echo "tick-webhook-post: could not build the steer-sent entry" >&2
    exit 4
  }
  printf '%s\n' "$steered_line" >>"$STATE_DIR/owner-relay.steered"
  chmod 600 "$STATE_DIR/owner-relay.steered" 2>/dev/null || true
  exit 0
fi

# tick_send_mode: steer while the tick thread has an active run, queue when idle or unreadable.
tick_send_mode() {
  local thread t3 json active
  thread=$(head -n1 "$STATE_DIR/direction.thread" 2>/dev/null | tr -d '[:space:]')
  if [ -z "$thread" ]; then
    echo queue
    return 0
  fi
  t3="${LOOP_WAKE_T3_BIN:-$(command -v t3 2>/dev/null || true)}"
  if [ -z "$t3" ]; then
    active=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["activeVersion"])' \
      "${T3CODE_HOME:-$HOME/.t3}/runtime/service-state.json" 2>/dev/null || true)
    [ -n "$active" ] && t3="${T3CODE_HOME:-$HOME/.t3}/runtime/versions/$active/t3"
  fi
  if [ -z "$t3" ] || [ ! -x "$t3" ]; then
    echo queue
    return 0
  fi
  json=$("$t3" thread show "$thread" --messages 0 --json 2>/dev/null) || {
    echo queue
    return 0
  }
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    t = json.load(sys.stdin)["thread"]
except (ValueError, KeyError, TypeError):
    print("queue")
    sys.exit(0)
active = t.get("activeRunId") is not None or t.get("status") == "running"
print("steer" if active else "queue")
' 2>/dev/null || echo queue
}

# print_send_mode: tell the chat which thread-send mode to use on a fallback exit.
print_send_mode() {
  local mode
  mode=$(tick_send_mode)
  [ "$mode" = steer ] || mode=queue
  echo "tick-webhook-post: send mode: $mode"
}
# An owner answer has already removed needs:owner on GitHub, but direction.json and afk.json carry the
# needs:owner set they gathered up to 15 minutes ago (example_conf#1838). The marker, written before any
# exit below like the relay queue, makes the tick's first read re-list the set once (scripts/tick-read.sh).
if [ "$outcome" = "owner-answered" ] || [ -n "$relay_text" ]; then
  : >"$STATE_DIR/needs-owner.stale"
fi
if [ -n "$relay_text" ]; then
  queue_line="$(jq -cn --arg at "$(date -u +%FT%TZ)" --arg text "$relay_text" '{at: $at, text: $text}')" || {
    echo "tick-webhook-post: could not build the relay entry" >&2
    print_send_mode
    exit 4
  }
  printf '%s\n' "$queue_line" >>"$STATE_DIR/owner-relay.queue"
  chmod 600 "$STATE_DIR/owner-relay.queue" 2>/dev/null || true
fi
if tick_wake_active; then
  tick_wake_merge
  echo "tick-webhook-post: merged $issue $outcome into the tick already queued or running; no second run"
  # example_conf#1863: a running marker outlives a run that died without `--end`, and then nothing reads
  # the relay queue. Only a queued run is certain to start and read it, so a relay merged into a running
  # marker alone asks the chat for one thread send (exit 5), which starts the tick if it is dead.
  if [ -n "$relay_text" ] && ! tick_wake_fresh "$TICK_WAKE_QUEUED_FILE" "$TICK_WAKE_QUEUED_MAX"; then
    echo "tick-webhook-post: the merge is into a running tick that may not be live; send one thread send in the mode below (steer when the tick thread has an active run, queue when idle or unreadable)" >&2
    print_send_mode
    exit 5
  fi
  exit 0
fi

url_file="${TICK_WEBHOOK_FILE:-$STATE_DIR/tick-webhook.url}"
if [ ! -s "$url_file" ]; then
  echo "tick-webhook-post: no webhook URL file; send the [afk-nudge] instead" >&2
  tick_wake_mark_queued
  print_send_mode
  exit 3
fi

url="$(head -n 1 "$url_file")"
# One http(s) URL on one line, with nothing that could break out of the quoted curl config.
if [ -z "$url" ] || [ "$(wc -l <"$url_file")" -gt 1 ] || ! [[ "$url" =~ ^https?://[^[:space:]\"\\]+$ ]]; then
  echo "tick-webhook-post: the URL file does not hold a single plain http(s) URL" >&2
  print_send_mode
  exit 4
fi

if [ -n "$relay_text" ]; then
  body_filter='{source: "owner-relay"}'
else
  body_filter='{issue: $issue, outcome: $outcome}'
fi
body="$(jq -cn --arg issue "$issue" --arg outcome "$outcome" "$body_filter")" || {
  echo "tick-webhook-post: could not build the body" >&2
  print_send_mode
  exit 4
}

# printf is a builtin, so the URL is in no process's argv.
code="$(printf 'url = "%s"\n' "$url" | curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
  --config - -X POST -H 'Content-Type: application/json' --data "$body")"
curl_exit=$?
unset url

if [ "$curl_exit" -ne 0 ]; then
  echo "tick-webhook-post: curl failed (exit $curl_exit)" >&2
  print_send_mode
  exit 4
fi
case "$code" in
  2??)
    tick_wake_mark_queued
    echo "tick-webhook-post: posted $issue $outcome (http $code)"
    ;;
  *)
    echo "tick-webhook-post: webhook answered http $code" >&2
    print_send_mode
    exit 4
    ;;
esac
