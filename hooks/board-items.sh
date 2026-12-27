#!/usr/bin/env bash
# Prints the Argus Ecosystem Backlog's open issues as `gh project item-list`-shaped
# JSON, from a short-lived shared cache.
#
# The backlog lives in wave:*/mode:* labels (example_conf#566); project board
# deanjstone/projects/2 was closed at the cutover (example_conf#574) and is never
# read. The items come from `backlog-labels.py items`: every open issue in the
# in-scope repos, with `wave`, `execution Mode` and `category` derived from its
# labels and `status` derived from assignment. The name and the item-list shape
# are kept so carryover-signal.sh reads it unchanged.
#
# It is cached because parallel session starts used to exhaust the 5000/hr
# GraphQL budget on their own when this was a ~506-point board read; the label
# read is a few points a page.
#
# BOARD_CACHE_TTL=0 forces a live read (and refreshes the cache).
# A failed or malformed read is retried once after BOARD_RETRY_DELAY seconds, and
# gh's own stderr goes to this script's stderr so the cause reaches the caller's
# log (example_conf#538). If both attempts fail, a cache up to BOARD_STALE_MAX
# seconds old (default 24h) is served instead, with a WARN line on stderr, exit 0,
# and its age written to the file named by BOARD_STALE_FLAG so a caller that must
# not act on old data can tell. It exits non-zero and prints nothing only when
# there is no usable cache; a failed or malformed read never replaces a good one.
set -uo pipefail

PROJECT_OWNER="${BOARD_PROJECT_OWNER:-deanjstone}"
CACHE_TTL="${BOARD_CACHE_TTL:-600}"
RETRY_DELAY="${BOARD_RETRY_DELAY:-20}"
STALE_MAX="${BOARD_STALE_MAX:-86400}"
STALE_FLAG="${BOARD_STALE_FLAG:-}"
CACHE_FILE="${BOARD_CACHE_FILE:-$HOME/.argus/cache/backlog-labels-${PROJECT_OWNER}.json}"
LABELS_SCRIPT="${BACKLOG_LABELS_SCRIPT:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/backlog-labels.py}"

# Hooks run outside an interactive login shell; resolve gh explicitly.
PATH="${HOME}/.local/bin:${PATH}"
GH_BIN="${GH_BIN:-$(command -v gh || true)}"
[[ -n "$GH_BIN" ]] || { echo "[board-items] ERROR: gh not found" >&2; exit 1; }

cache_is_fresh() {
  [[ -s "$CACHE_FILE" ]] || return 1
  local age=$(( $(date +%s) - $(stat -c %Y "$CACHE_FILE") ))
  (( age < CACHE_TTL ))
}

mkdir -p "$(dirname "$CACHE_FILE")"

# Parallel session starts would otherwise all miss the cache and all fetch. The
# lock makes the first one fetch while the rest wait, then read its result.
exec 9>"${CACHE_FILE}.lock"
flock 9

if cache_is_fresh; then
  cat "$CACHE_FILE"
  exit 0
fi

tmp="$(mktemp "${CACHE_FILE}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

is_board_json() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert isinstance(d.get("items"), list)' "$1" 2>/dev/null
}

# One read attempt into $tmp. gh's stderr is passed through, never discarded.
fetch_board() {
  if ! GH_BIN="$GH_BIN" BACKLOG_OWNER="$PROJECT_OWNER" python3 "$LABELS_SCRIPT" items >"$tmp"; then
    echo "[board-items] ERROR: could not read the labelled backlog for ${PROJECT_OWNER}" >&2
    return 1
  fi
  if ! is_board_json "$tmp"; then
    echo "[board-items] ERROR: the labelled backlog for ${PROJECT_OWNER} returned malformed JSON" >&2
    return 1
  fi
}

format_age() {
  local seconds="$1"
  if (( seconds >= 3600 )); then
    echo "$(( seconds / 3600 ))h$(( seconds % 3600 / 60 ))m"
  else
    echo "$(( seconds / 60 ))m"
  fi
}

if ! fetch_board; then
  echo "[board-items] retrying once in ${RETRY_DELAY}s" >&2
  sleep "$RETRY_DELAY"
  if ! fetch_board; then
    if [[ -s "$CACHE_FILE" ]] && is_board_json "$CACHE_FILE"; then
      age=$(( $(date +%s) - $(stat -c %Y "$CACHE_FILE") ))
      if (( age <= STALE_MAX )); then
        age_text="$(format_age "$age")"
        echo "[board-items] WARN: serving cached backlog from ${age_text} ago; the live read failed twice" >&2
        [[ -z "$STALE_FLAG" ]] || echo "$age_text" >"$STALE_FLAG"
        cat "$CACHE_FILE"
        exit 0
      fi
    fi
    exit 1
  fi
fi

mv "$tmp" "$CACHE_FILE"
cat "$CACHE_FILE"
