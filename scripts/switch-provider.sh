#!/usr/bin/env bash
# Pick the next allowed provider for a capped-out slot and print the calls the tick makes (config#2617).
#
#   bash scripts/switch-provider.sh <owner/repo#N> --request <slot-request.json> [--dry-run]
#
# The request file is the slot's row, the budget rung, the headroom and the provider probe (see
# scripts/switch_provider.py). The script checks routing and headroom, refuses with the reason when no
# provider is allowed (exit 3, nothing changed), and otherwise prints the switch: t3_thread_configure,
# slot_start (the slot record's provider) and t3_thread_send "continue". It calls no tool itself; the
# tick runs those steps, so a switch never types a model by hand.
#
# Exit 0 on a switch, 3 on a refusal, 2 on a usage error or a request for another issue.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
issue=""
request_file=""
dry_run_flag=""

while (($# > 0)); do
  case "$1" in
    --request)
      request_file="${2:-}"
      shift 2
      ;;
    --dry-run)
      dry_run_flag="--dry-run"
      shift
      ;;
    -h | --help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *)
      if [[ -z "$issue" ]]; then
        issue="$1"
        shift
      else
        echo "switch-provider: unexpected argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done

if [[ -z "$issue" || -z "$request_file" || ! -f "$request_file" ]]; then
  echo "usage: switch-provider.sh <owner/repo#N> --request <file> [--dry-run]" >&2
  exit 2
fi

python3 -I "$script_dir/switch_provider.py" $dry_run_flag <"$request_file" >"$request_file.plan" || exit_code=$?
exit_code="${exit_code:-0}"
if [[ "$exit_code" -ne 0 && "$exit_code" -ne 3 ]]; then
  rm -f "$request_file.plan"
  exit "$exit_code"
fi

if ! python3 -I -c '
import json, sys
issue = sys.argv[1]
with open(sys.argv[2]) as handle:
    request = json.load(handle)
slot_issue = request.get("slot", {}).get("issue")
if slot_issue != issue:
    print("switch-provider: request is for %s, not %s" % (slot_issue, issue), file=sys.stderr)
    sys.exit(2)
' "$issue" "$request_file"; then
  rm -f "$request_file.plan"
  exit 2
fi

cat "$request_file.plan"
rm -f "$request_file.plan"
exit "$exit_code"
