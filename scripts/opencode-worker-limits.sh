#!/usr/bin/env bash
# Which opencode models failed a real worker turn on the free usage limit -- or a Token Pass
# gateway model whose turn failed on a 429 or an exhausted allowance -- recently?
# (config#2564, Refs #2568)
#
#   bash scripts/opencode-worker-limits.sh [--help]
#
# A one-line `reply ok` probe can pass while a resumed worker session with a full context hits the
# free limit, so a probe `ok` is not proof a model is routable. This reads the assistant turns in
# opencode's session_message table and prints one line per model whose worker turn failed on a
# usage limit within the hold window:
#
#   <providerID>/<modelID><TAB><last failure, ISO UTC><TAB><retry time, ISO UTC>
#
# Two databases (Refs #2568). The global one is OPENCODE_PREFLIGHT_DB, default
# ~/.local/share/opencode/opencode.db, and its rows are the free-model cap (config#2564). The Token
# Pass gateway runs inside envs/hstb/bin/opencode-token-pass, which isolates XDG_DATA_HOME to
# ~/.local/share/opencode-token-pass, so its turns land in a second DB: OPENCODE_TOKEN_PASS_DB,
# default ~/.local/share/opencode-token-pass/opencode/opencode.db. A gateway row there whose turn
# failed on a rate limit, a 429, an exhausted allowance or a 403 (the Token Pass shapes; the key
# is Token Pass-scoped, so there is no fallback) is held the same way, printed as vercel/<model id>.
#
# The retry time is the last failure plus the hold (OPENCODE_LIMIT_HOLD_MINUTES, default 60). The
# probe and the preflight treat such a model as capped until that time. No database is not an
# error: nothing prints, exit 0. Exit 1 when a database exists but sqlite3 is missing or unreadable.
set -euo pipefail

print_usage() {
  cat <<'EOF'
usage: opencode-worker-limits.sh

Print `<model><TAB><last failure><TAB><retry time>` for each model whose worker turn hit the free
usage limit (opencode) or a 429 or an exhausted allowance (vercel, the Token Pass gateway) within
OPENCODE_LIMIT_HOLD_MINUTES (default 60). Prints nothing when there is none or no database exists.
Env: OPENCODE_PREFLIGHT_DB, OPENCODE_TOKEN_PASS_DB, OPENCODE_LIMIT_HOLD_MINUTES.
EOF
}

case "${1:-}" in
  -h | --help) print_usage; exit 0 ;;
  "") ;;
  *) print_usage >&2; exit 2 ;;
esac

hold_minutes="${OPENCODE_LIMIT_HOLD_MINUTES:-60}"
if [[ ! "$hold_minutes" =~ ^[0-9]+$ ]] || (( hold_minutes <= 0 )); then
  echo "opencode-worker-limits: OPENCODE_LIMIT_HOLD_MINUTES must be a positive integer" >&2
  exit 2
fi

db_path="${OPENCODE_PREFLIGHT_DB:-}"
if [[ -z "$db_path" ]]; then
  if [[ -n "${XDG_DATA_HOME:-}" ]]; then
    db_path="$XDG_DATA_HOME/opencode/opencode.db"
  else
    db_path="${HOME:-/nonexistent}/.local/share/opencode/opencode.db"
  fi
fi
token_pass_path="${OPENCODE_TOKEN_PASS_DB:-}"
if [[ -z "$token_pass_path" ]]; then
  token_pass_path="${HOME:-/nonexistent}/.local/share/opencode-token-pass/opencode/opencode.db"
fi

[[ -f "$db_path" || -f "$token_pass_path" ]] || exit 0
command -v sqlite3 >/dev/null 2>&1 || { echo "opencode-worker-limits: sqlite3 is not on PATH (needed to read the opencode databases)" >&2; exit 1; }

cutoff_ms=$(( ( $(date +%s) - hold_minutes * 60 ) * 1000 ))

# One query per DB, one error shape per DB. A failure to read either DB is fatal: a probe that
# cannot read a DB it gates on says so, instead of quietly reporting an empty hold.
#   free limit   the global DB: opencode's own usage-limit error (config#2564).
#   gateway      the token-pass DB: the Token Pass shapes (Vercel AI Gateway rate limits doc,
#                vercel.com/docs/ai-gateway/rate-limits; Token Pass doc: a 429 until the 5-hour
#                window resets, a 403 until the next billing period when the allowance is used
#                up, vercel.com/docs/ai-gateway/token-pass), never a fallback. Only exact error
#                types and whole phrases match: a bare substring like '%rate%' would match
#                'generate', and '%429%' or '%403%' would match a token count in any message,
#                holding a healthy model (Refs #2568).
FREE_LIMIT_WHERE="json_extract(data, '\$.error.type') = 'provider.free-limit'
  OR json_extract(data, '\$.error.message') LIKE '%usage limit%'"
GATEWAY_LIMIT_WHERE="lower(json_extract(data, '\$.error.type')) IN ('rate_limit', 'rate_limit_exceeded', 'usage_limit_exceeded', 'quota_exceeded', 'quota_for_entity_exceeded', 'insufficient_quota')
  OR lower(json_extract(data, '\$.error.message')) LIKE '%rate limit%'
  OR lower(json_extract(data, '\$.error.message')) LIKE '%too many requests%'
  OR lower(json_extract(data, '\$.error.message')) LIKE '%allowance%'
  OR lower(json_extract(data, '\$.error.message')) LIKE '%5-hour limit%'
  OR lower(json_extract(data, '\$.error.message')) LIKE '%limit is used up%'"

read_rows() {
  local path="$1" error_where="$2" rows
  rows="$(sqlite3 -readonly -noheader -separator "$(printf '\t')" "$path" "
    SELECT json_extract(data, '\$.model.providerID') || '/' || json_extract(data, '\$.model.id'),
           max(time_created)
    FROM session_message
    WHERE type = 'assistant'
      AND time_created >= ${cutoff_ms}
      AND (${error_where})
      AND json_extract(data, '\$.model.id') IS NOT NULL
    GROUP BY 1
    ORDER BY 1;" 2>&1)" || { echo "opencode-worker-limits: could not read $path: $rows" >&2; return 1; }
  [[ -n "$rows" ]] && printf '%s\n' "$rows" || true
}

all_rows=""
add_rows() {
  local rows
  if ! rows="$(read_rows "$1" "$2")"; then exit 1; fi
  if [[ -n "$rows" ]]; then
    all_rows+="${all_rows:+$'\n'}$rows"
  fi
}
if [[ -f "$db_path" ]]; then
  add_rows "$db_path" "$FREE_LIMIT_WHERE"
fi
if [[ -f "$token_pass_path" ]]; then
  add_rows "$token_pass_path" "$GATEWAY_LIMIT_WHERE"
fi

[[ -n "${all_rows//[[:space:]]/}" ]] || exit 0
while IFS=$'\t' read -r model last_ms; do
  [[ -n "$model" ]] || continue
  last_s=$(( last_ms / 1000 ))
  last_iso="$(date -u -d "@$last_s" +%Y-%m-%dT%H:%M:%SZ)"
  retry_iso="$(date -u -d "@$(( last_s + hold_minutes * 60 ))" +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s\t%s\t%s\n' "$model" "$last_iso" "$retry_iso"
done <<<"$all_rows"