#!/usr/bin/env bash
# Settle every worker thread whose issue is closed but that T3 still shows unsettled
# (example_conf#2062). The tick runs it with no model step: the closed-issue sweep
# (hooks/t3-unsettled-workers.py) lists the threads, each is settled with
# scripts/t3-settle-thread.sh, and the settle is checked in the T3 state afterwards.
#
#   settle-finished-threads.sh [--dry-run]
#
# --dry-run lists what would be settled and settles nothing. Without it, a thread is
# reported `settled` only when its payload reads settled in the T3 state after the settle;
# a settle that is refused or does not stick is `FAILED` with its reason. An issue the sweep
# could not read is printed as `unread` (never skipped silently). Open issues, parked threads
# and owner-chat threads are not in the sweep's list and are never touched here.
#
# Output: one line per thread, then a summary line. Exit 0 when every listed thread settled
# (or on --dry-run), 1 when a settle failed or the sweep could not be read, 2 on usage.
#
# Env: T3_UNSETTLED_BIN (executable that prints the sweep JSON; default the hook via python3),
#      T3_SETTLE_BIN (default t3-settle-thread.sh beside this script), T3CODE_HOME (the state
#      the settle is checked in, via the hook's default_db).
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SWEEP_HOOK="$root/hooks/t3-unsettled-workers.py"
T3_SETTLE_BIN="${T3_SETTLE_BIN:-$root/scripts/t3-settle-thread.sh}"
DRY_RUN=0

usage() {
  echo "usage: settle-finished-threads.sh [--dry-run]" >&2
  exit 2
}

case "${1:-}" in
  "") ;;
  --dry-run) DRY_RUN=1 ;;
  *) usage ;;
esac
[ $# -le 1 ] || usage

sweep_rc=0
if [ -n "${T3_UNSETTLED_BIN:-}" ]; then
  sweep_out=$("$T3_UNSETTLED_BIN" 2>/dev/null) || sweep_rc=$?
else
  sweep_out=$(python3 "$SWEEP_HOOK" 2>/dev/null) || sweep_rc=$?
fi
if [ "$sweep_rc" -ne 0 ] || [ "$(jq -r '.read' <<<"$sweep_out" 2>/dev/null)" != "true" ]; then
  echo "settle-finished-threads: the sweep could not be read (exit ${sweep_rc}); no thread was settled" >&2
  exit 1
fi

listed=0 settled=0 failed=0 unread=0

while IFS= read -r error_line; do
  [ -n "$error_line" ] || continue
  echo "unread: ${error_line}"
  unread=$((unread + 1))
done < <(jq -r '.errors[]?' <<<"$sweep_out")

# True when the T3 state reads thread <id> as settled (or gone: archived or deleted).
verify_settled() {
  python3 - "$SWEEP_HOOK" "$1" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("sweep", sys.argv[1])
sweep = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sweep)
thread = sweep.read_threads(sweep.default_db()).get(sys.argv[2])
sys.exit(0 if thread is None or sweep.is_settled(thread["payload"]) else 1)
PY
}

while IFS=$'\t' read -r thread_id issue; do
  [ -n "$thread_id" ] || continue
  listed=$((listed + 1))
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "would settle ${issue} ${thread_id}"
    continue
  fi
  settle_rc=0
  settle_out=$("$T3_SETTLE_BIN" "$thread_id" 2>&1) || settle_rc=$?
  if [ "$settle_rc" -ne 0 ]; then
    echo "FAILED ${issue} ${thread_id}: settle exit ${settle_rc}: $(tail -n 1 <<<"$settle_out")"
    failed=$((failed + 1))
    continue
  fi
  if verify_settled "$thread_id"; then
    echo "settled ${issue} ${thread_id}"
    settled=$((settled + 1))
  else
    echo "FAILED ${issue} ${thread_id}: the settle returned ${settle_rc} but T3 still reads the thread unsettled"
    failed=$((failed + 1))
  fi
done < <(jq -r '.threads[]? | [.thread_id, .issue] | @tsv' <<<"$sweep_out")

if [ "$DRY_RUN" -eq 1 ]; then
  echo "settle-finished-threads: dry run, ${listed} listed, ${unread} unread"
  exit 0
fi
echo "settle-finished-threads: ${listed} listed, ${settled} settled, ${failed} failed, ${unread} unread"
[ "$failed" -eq 0 ] || exit 1
exit 0
