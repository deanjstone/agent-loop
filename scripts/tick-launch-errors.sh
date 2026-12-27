#!/usr/bin/env bash
# Prints the status_tick `errors` JSON array for a no-start tick, built from the last
# tick-read.sh `launch_blockers` (config#2614). The tick calls this helper and never
# types the reason text itself.
#
#   bash scripts/tick-launch-errors.sh [<launch-blockers.json>]
#
# The default file is <loop-wake dir>/launch-blockers.json, which tick-read.sh writes on
# every normal read (TICK_READ_DIR moves the directory).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="${TICK_READ_DIR:-$HOME/.argus/loop-wake}"
file="${1:-$dir/launch-blockers.json}"

exec python3 "$root/scripts/launch_blockers.py" errors "$file"
