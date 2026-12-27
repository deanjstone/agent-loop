#!/usr/bin/env bash
# One command for a verified close (example_conf#2786): the close checks, the issue close and
# the thread settle of close-verify.sh, then the loop-state calls the tick makes for the slot.
#
#   close-slot.sh <owner/repo#N> --state <running|ready|awaiting_ci|merged> --post
#                 (--settle <thread-id> | --no-settle) [--promo-check <owner/repo@sha>]
#                 [--pr <N> | --sha <head> [--base <sha>]]
#
# The arguments after --state, --promo-check are close-verify.sh's own; --post is required.
# This script never writes loop-state: it prints the calls the tick makes, in order, on stdout
# after the Verified line:
#   running, ready, merged   slot_close
#   awaiting_ci              slot_resume_ci, then slot_close
# Only the tick holds the loop-state write rights, so the tick makes those calls and nothing else.
#
# A run on an issue that is already closed posts and closes nothing and still prints the plan,
# so a second run changes nothing and exits 0. A failed verification exits as close-verify.sh
# does (1 for a failed check, 2 for a usage error) and prints no plan. A settle failure (exit 3)
# still prints the plan, because the issue is closed and the slot still needs its calls.
#
# With --promo-check, it runs promo-flag-check.sh (read-only; --dispatch is never passed) and
# prints `promotion_flag_raise: <json>` when the flag is due, or `promotion flag: HOLD` when not.
# The flag is raised by the tick, never here.
#
# Env: CLOSE_VERIFY_BIN (default close-verify.sh beside this script), VERIFY_CLAIM_BIN (default
#      hooks/verify-claim.sh under ~/.claude), PROMO_CHECK_BIN (default promo-flag-check.sh beside
#      this script).
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CLOSE_VERIFY_BIN="${CLOSE_VERIFY_BIN:-$root/scripts/close-verify.sh}"
VERIFY_CLAIM_BIN="${VERIFY_CLAIM_BIN:-$HOME/.claude/hooks/verify-claim.sh}"
PROMO_CHECK_BIN="${PROMO_CHECK_BIN:-$root/scripts/promo-flag-check.sh}"

usage() {
  sed -n 's/^#   close-slot.sh/usage: close-slot.sh/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

bad_usage() {
  echo "close-slot: $*" >&2
  usage
}

TARGET="${1:-}"
[ $# -ge 1 ] || usage
shift
[[ "$TARGET" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$ ]] \
  || bad_usage "target must be owner/repo#N, got '${TARGET}'"

STATE="" PROMO="" POST=0
VERIFY_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --state)
      STATE="${2:-}"
      shift 2
      ;;
    --promo-check)
      PROMO="${2:-}"
      shift 2
      ;;
    --post)
      POST=1
      VERIFY_ARGS+=("--post")
      shift
      ;;
    --pr | --sha | --base | --settle)
      VERIFY_ARGS+=("$1" "${2:-}")
      shift 2
      ;;
    --no-settle)
      VERIFY_ARGS+=("--no-settle")
      shift
      ;;
    *) bad_usage "unknown argument '$1'" ;;
  esac
done

case "$STATE" in
  running | ready | merged | awaiting_ci) ;;
  *) bad_usage "--state must be running, ready, awaiting_ci or merged, got '${STATE}'" ;;
esac
[ "$POST" -eq 1 ] || bad_usage "--post is required: the one command posts and closes"

# Prints the loop-state calls for the slot's state, numbered, one per line.
print_plan() {
  local step=1
  if [ "$STATE" = awaiting_ci ]; then
    echo "${step}. slot_resume_ci ${TARGET}"
    step=$((step + 1))
  fi
  echo "${step}. slot_close ${TARGET}"
}

if "$VERIFY_CLAIM_BIN" closed "$TARGET" >/dev/null 2>&1; then
  echo "close-slot: ${TARGET} already closed; nothing posted or closed" >&2
  echo "loop-state plan for the tick (in order):"
  print_plan
  exit 0
fi

verified_out=$("$CLOSE_VERIFY_BIN" "$TARGET" "${VERIFY_ARGS[@]}")
close_rc=$?
if [ "$close_rc" -ne 0 ] && [ "$close_rc" -ne 3 ]; then
  exit "$close_rc"
fi

[ -z "$verified_out" ] || echo "$verified_out"
echo "loop-state plan for the tick (in order):"
print_plan

if [ -n "$PROMO" ]; then
  promo_json=$("$PROMO_CHECK_BIN" "$PROMO" 2>/dev/null)
  if [ $? -eq 0 ]; then
    echo "promotion_flag_raise: ${promo_json}"
  else
    echo "promotion flag: HOLD for ${PROMO} (run promo-flag-check.sh ${PROMO} for the reason)"
  fi
fi

exit "$close_rc"
