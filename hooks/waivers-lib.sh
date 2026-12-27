#!/usr/bin/env bash
# The owner's waivers on a repo's main (example_conf#1099, config/1990): the reading rules of
# envs/hstb/afk/trunk-waivers.txt, sourced by scripts/trunk-health.sh, scripts/promo-flag-check.sh
# and hooks/verify-claim.sh, so a SHA the owner waived is judged the same way in all three. It is
# sourced, never run.
#
#   waivers_load <label> <owner/repo>
#       Reads the waivers for one repo into WAIVERS_JSON (a JSON array of {sha, reason}, every SHA
#       lowercase) and WAIVERS_COUNT. <label> prefixes a malformed line's message, so the caller's
#       own name is what the owner reads.
#
#   waiver_for <sha>
#       Prints `<sha> <reason>` for the waiver <sha> falls under (a waiver is a prefix of the full
#       SHA, 7 to 40 hex), or nothing and exit 1 when there is none.
#
# A repo moved from deanjstone to acme-org keeps its waivers (example_conf#1479): the two
# owners compare equal, so a line under either name applies to either name. example_conf renamed
# to config is one repo too (example_conf#1405).
#
# The file: an explicit TRUNK_WAIVERS_FILE wins — a set one must exist (exit 2), an empty one
# disables the file. Unset, the default is envs/hstb/afk/trunk-waivers.txt as origin/main of the
# repo this lib sits in holds it, not the checkout's copy (example_conf#1710): the loop runs its
# scripts from the deploy copy, which rests at origin/deploy, so an owner ruling landed on main
# would otherwise wait for the next promotion. The loop's deploy-copy sync fetches origin/main
# each poll (scripts/sync-deploy-copy.sh); this lib fetches nothing, as concurrent fetches into
# one repo fail. With no origin/main (not a git checkout, never fetched) the checkout's file is
# read; an origin/main that holds no such file means no waivers.
#
# A malformed line for the repo being judged is exit 2 (that repo only); a line for another repo
# is ignored; a line with no readable owner/repo is skipped with a warning on stderr
# (example_conf#1752). `#` comments and blank lines are skipped.
#
# The file is owner-only: it changes through a commit the owner approves.

WAIVERS_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WAIVERS_PATH="envs/hstb/afk/trunk-waivers.txt"
WAIVERS_JSON='[]'
WAIVERS_COUNT=0

# waivers_repo_key <owner/repo>: the name waivers compare under, so a moved or renamed repo is one
# repo to its owner's rulings.
waivers_repo_key() {
  case "$1" in
    # renamed (example_conf#1405): the two names are one repo
    deanjstone/example_conf | acme-org/example_conf) printf 'deanjstone/config\n' ;;
    acme-org/*) printf 'deanjstone/%s\n' "${1#*/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

waivers_die() {
  echo "$1: $2" >&2
  exit 2
}

# waivers_parse <label> <owner/repo>: reads the file on stdin into WAIVERS_JSON.
waivers_parse() {
  local label="$1" repo="$2" line line_number=0 line_repo line_sha line_reason jsonl=""
  while IFS= read -r line || [ -n "$line" ]; do
    line_number=$((line_number + 1))
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    read -r line_repo line_sha line_reason <<<"$line"
    # A line whose repo cannot be read belongs to no repo we can name: skip it with a warning,
    # never stop every repo's check on it (example_conf#1752).
    if ! [[ "$line_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
      echo "$label: waivers file line ${line_number}: no readable owner/repo, skipped" >&2
      continue
    fi
    # Another repo's line is that repo's to get right: judge only the lines for this repo.
    [ "$(waivers_repo_key "$line_repo")" = "$(waivers_repo_key "$repo")" ] || continue
    [ -n "$line_sha" ] || waivers_die "$label" "waivers file line ${line_number}: want 'owner/repo sha reason'"
    [[ "$line_sha" =~ ^[0-9a-fA-F]{7,40}$ ]] \
      || waivers_die "$label" "waivers file line ${line_number}: bad SHA '${line_sha}'"
    jsonl+=$(jq -nc --arg sha "${line_sha,,}" --arg reason "$line_reason" '{sha: $sha, reason: $reason}')$'\n'
  done
  WAIVERS_JSON=$(printf '%s' "$jsonl" | jq -sc '.')
  WAIVERS_COUNT=$(jq 'length' <<<"$WAIVERS_JSON")
}

# waivers_load <label> <owner/repo>: the waivers for one repo, from the file the rules above name.
waivers_load() {
  [ $# -ge 2 ] || return 2
  local label="$1" repo="$2"
  WAIVERS_JSON='[]'
  WAIVERS_COUNT=0
  if declare -p TRUNK_WAIVERS_FILE >/dev/null 2>&1; then
    [ -n "$TRUNK_WAIVERS_FILE" ] || return 0
    [ -f "$TRUNK_WAIVERS_FILE" ] || waivers_die "$label" "waivers file not found: ${TRUNK_WAIVERS_FILE}"
    waivers_parse "$label" "$repo" <"$TRUNK_WAIVERS_FILE"
  elif git -C "$WAIVERS_LIB_DIR" rev-parse --verify -q "refs/remotes/origin/main^{commit}" >/dev/null 2>&1; then
    waivers_parse "$label" "$repo" < <(git -C "$WAIVERS_LIB_DIR" show "origin/main:${WAIVERS_PATH}" 2>/dev/null)
  elif [ -f "${WAIVERS_LIB_DIR}/../${WAIVERS_PATH}" ]; then
    waivers_parse "$label" "$repo" <"${WAIVERS_LIB_DIR}/../${WAIVERS_PATH}"
  fi
}

# waiver_for <sha>: the owner's waiver line for a SHA, as `<sha> <reason>`, or nothing (exit 1).
waiver_for() {
  local sha="${1,,}"
  [ "$WAIVERS_COUNT" -gt 0 ] || return 1
  jq -er --arg sha "$sha" \
    'first(.[] | .sha as $w | select($sha | startswith($w)) | "\($w) \(.reason)") // empty' \
    <<<"$WAIVERS_JSON"
}
