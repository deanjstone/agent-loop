#!/usr/bin/env bash
# Print the remaining GitHub core (REST) and GraphQL quota and exit 75 below a reserve, so an audit,
# research or report subagent can stop before it drains the shared hourly quota (example_conf#1725).
#
#   gh-quota.sh [--reserve N] [--quiet]
#
# Every agent on a host spends one 5,000/h token. On 26 Nov 2026 a read-only 7-day trunk-health
# report subagent read 1,728 main runs, 460 deploy runs, 92 job lists, 23 attempt lists and 66 logs,
# and the quota hit 0 at 06:34 AEDT, which blocked the tick, the workers and the owner chat.
#
# `gh api rate_limit` costs no quota, so asking is free: check before a fan-out and about every 200
# calls, and stop (report partial coverage, never retry in a loop) when this exits 75.
#
#   exit 0   both pools are at or above the reserve (or the quota could not be read: see below)
#   exit 75  core or GraphQL is below the reserve; the line names the reset time
#   exit 2   usage error
#
# Output: one line, `core 4253/5000, graphql 4945/5000, reserve 1000` on stdout, then on a hold
# `: below the reserve, core resets 09:41 AEDT`. --quiet prints only on a hold. A quota that cannot
# be read never holds (a warning on stderr, exit 0), as hooks/tick-prep.py does: a broken read must
# not stall work that the quota would have allowed.
#
# Env: GH_QUOTA_RESERVE (default 1000; --reserve wins); GH_BIN (default gh, a test seam).
set -uo pipefail

GH_BIN="${GH_BIN:-gh}"
reserve="${GH_QUOTA_RESERVE:-1000}"
quiet=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --reserve)
      [ "$#" -ge 2 ] || { echo "gh-quota: --reserve needs a number" >&2; exit 2; }
      reserve="$2"
      shift 2
      ;;
    --quiet)
      quiet=1
      shift
      ;;
    -h | --help)
      sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "usage: gh-quota.sh [--reserve N] [--quiet]" >&2
      exit 2
      ;;
  esac
done

case "$reserve" in
  '' | *[!0-9]*)
    echo "gh-quota: the reserve must be a whole number, got '$reserve'" >&2
    exit 2
    ;;
esac

# One read: "<core remaining> <core limit> <core reset> <graphql remaining> <graphql limit>".
if ! reading=$("$GH_BIN" api rate_limit 2>/dev/null | python3 -c '
import json, sys
res = json.load(sys.stdin)["resources"]
core, gql = res["core"], res["graphql"]
print(int(core["remaining"]), int(core["limit"]), int(core["reset"]), int(gql["remaining"]), int(gql["limit"]))
' 2>/dev/null) || [ -z "$reading" ]; then
  echo "gh-quota: quota unreadable, not holding" >&2
  exit 0
fi

read -r core_left core_limit core_reset gql_left gql_limit <<<"$reading"
line="core $core_left/$core_limit, graphql $gql_left/$gql_limit, reserve $reserve"

if [ "$core_left" -lt "$reserve" ] || [ "$gql_left" -lt "$reserve" ]; then
  reset_at=$(TZ=Australia/Sydney date -d "@$core_reset" +'%H:%M %Z')
  echo "$line: below the reserve, core resets $reset_at"
  exit 75
fi

[ "$quiet" -eq 1 ] || echo "$line"
exit 0
