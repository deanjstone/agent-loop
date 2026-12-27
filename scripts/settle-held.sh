#!/usr/bin/env bash
# Settle the worker thread of a close the tick held, once its slot is gone (example_conf#1699).
#
#   settle-held.sh <owner/repo#N> <thread-id> "<how it resumes>"
#
# On 25 Nov 2026 the tick held example_app_4-discovery/13's close (a red `Test` that was already on main),
# the slot was released, and the worker's thread stayed in the owner's list with nothing tracking it.
# A held close needs one of two things: a parked slot that carries it, or this: a comment on the
# issue that says the close is held and how it resumes, then the thread settled. The issue stays
# open: this never closes it. tick-read.sh's `unsettled_workers.held` lists the threads that need it.
#
# The note goes first, so a thread is never settled with nothing on the issue; a note that cannot be
# posted settles nothing (exit 1). A settle that fails after the note exits 3: the note is on the
# issue and tick-read.sh lists the thread again on the next sweep. 2 is a usage error.
#
# Env: GH_BIN (default gh), T3_SETTLE_BIN (default t3-settle-thread.sh beside this script).
set -uo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-loop-env.sh"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
GH_BIN="${GH_BIN:-gh}"
T3_SETTLE_BIN="${T3_SETTLE_BIN:-$root/scripts/t3-settle-thread.sh}"

usage() {
  echo 'usage: settle-held.sh <owner/repo#N> <thread-id> "<how it resumes>"' >&2
  exit 2
}

[ $# -eq 3 ] || usage
TARGET="$1" THREAD_ID="$2" NOTE="$3"
[[ "$TARGET" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]] || usage
SLUG="${BASH_REMATCH[1]}"
NUMBER="${BASH_REMATCH[2]}"
[[ "$THREAD_ID" =~ ^[A-Za-z0-9][A-Za-z0-9:%._-]*$ ]] || usage
[ -n "${NOTE//[[:space:]]/}" ] || usage

WORK=$(mktemp -d) || { echo "settle-held: FAILED comment: could not create a temp dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
# shellcheck disable=SC2016
printf 'Close held. %s\n\nThe worker thread `%s` is settled; the issue stays open.\n' "$NOTE" "$THREAD_ID" >"$WORK/body.md"

if ! "$GH_BIN" issue comment "$NUMBER" -R "$SLUG" --body-file "$WORK/body.md" >/dev/null; then
  echo "settle-held: FAILED comment: gh could not comment on $TARGET; the thread is not settled" >&2
  exit 1
fi
if ! "$T3_SETTLE_BIN" "$THREAD_ID"; then
  echo "settle-held: FAILED settle: the note is on $TARGET but thread $THREAD_ID is not settled" >&2
  exit 3
fi
