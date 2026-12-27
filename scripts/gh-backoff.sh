#!/usr/bin/env bash
# Run a command (usually gh) and, when it fails because the shared token's REST core quota is
# spent, wait until the quota resets and run it again, instead of failing (example_conf#1610).
#
#   gh-backoff.sh <command> [args...]
#   gh-backoff.sh gh run list --repo deanjstone/argus --json status,conclusion
#
# Every agent on a host spends one 5,000/h token: the tick, slot workers, the owner chat,
# subagents and `Monitor` loops. On 22 Nov 2026 it hit 0 and the tick deferred its verifications.
# A 403 or 429 with x-ratelimit-remaining 0 is not a failure of the command: the quota is back at
# x-ratelimit-reset. gh does not print those headers, so on a rate-limit-looking failure
# (HTTP 403, HTTP 429, "rate limit") this reads `gh api rate_limit`, which costs no core quota:
#
#   core remaining 0         wait until reset (+1 s), run again
#   quota left, a 429 or a   a secondary (abuse) limit: wait GH_BACKOFF_SECONDARY seconds, run again
#     "secondary rate limit"
#   anything else            the failure stands: same output, same exit code, no retry
#
# Only the last run's stdout and stderr are shown. Each wait is announced on stderr, with the
# reset time in Sydney time. A reset further off than GH_BACKOFF_MAX_WAIT, a quota that cannot be
# read, or GH_BACKOFF_RETRIES waits used up leaves the failure standing. Exit 2 is a usage error;
# otherwise the exit code is the command's.
#
# Env: GH_BIN (default gh, used for the rate_limit read); GH_BACKOFF_RETRIES (default 2);
#      GH_BACKOFF_MAX_WAIT seconds (default 3700, a little over the hour a quota window lasts);
#      GH_BACKOFF_SECONDARY seconds (default 60); GH_BACKOFF_SLEEP (default sleep, a test seam).
set -uo pipefail

GH_BIN="${GH_BIN:-gh}"
RETRIES="${GH_BACKOFF_RETRIES:-2}"
MAX_WAIT="${GH_BACKOFF_MAX_WAIT:-3700}"
SECONDARY="${GH_BACKOFF_SECONDARY:-60}"
SLEEP="${GH_BACKOFF_SLEEP:-sleep}"

if [ "$#" -eq 0 ]; then
  echo "usage: gh-backoff.sh <command> [args...]" >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# core_quota: prints "<remaining> <reset epoch>", or fails when the answer is unreadable.
core_quota() {
  "$GH_BIN" api rate_limit 2>/dev/null | python3 -c '
import json, sys
core = json.load(sys.stdin)["resources"]["core"]
print(int(core["remaining"]), int(core["reset"]))
' 2>/dev/null
}

attempt=0
while :; do
  "$@" >"$work/out" 2>"$work/err"
  code=$?
  if [ "$code" -eq 0 ] || [ "$attempt" -ge "$RETRIES" ]; then
    break
  fi
  grep -qiE 'HTTP 403|HTTP 429|Too Many Requests|rate limit' "$work/err" || break
  quota=$(core_quota) || break
  read -r remaining reset <<<"$quota"
  if [ "$remaining" -eq 0 ]; then
    wait_for=$((reset - $(date +%s) + 1))
    [ "$wait_for" -ge 1 ] || wait_for=1
    why="core quota is 0, resets $(TZ=Australia/Sydney date -d "@$reset" +'%H:%M %Z')"
  elif grep -qiE 'secondary rate limit|HTTP 429|Too Many Requests' "$work/err"; then
    wait_for="$SECONDARY"
    why="secondary rate limit ($remaining core left)"
  else
    break
  fi
  if [ "$wait_for" -gt "$MAX_WAIT" ]; then
    echo "gh-backoff: $why: that is longer than ${MAX_WAIT}s, not waiting" >&2
    break
  fi
  echo "gh-backoff: $why: waiting ${wait_for}s, then running again ($*)" >&2
  "$SLEEP" "$wait_for"
  attempt=$((attempt + 1))
done

cat "$work/out"
cat "$work/err" >&2
exit "$code"
