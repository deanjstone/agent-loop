#!/usr/bin/env bash
# Does each candidate opencode model answer right now, before a worker is launched on it?
# (example_conf#2265: five workers failed within seconds on 12 Dec 2026 because their free
# model was capped, and the thread showed only `failed`.)
#
#   bash scripts/opencode-preflight.sh <model> [<model> ...] [--timeout <seconds>]
#   bash scripts/opencode-preflight.sh --recent-errors [<minutes>]   (default 60)
#
# The first form runs `opencode run -m <model> "reply ok"` once per model from a scratch
# directory (60 s timeout by default), prints one line per model -- `<model> ok`,
# `<model> capped <reason>`, `<model> no-credit` or `<model> unavailable` -- then
# `pick: <first ok model>` (or `pick: none`). Exit 0 when a model is ok, 1 when none is,
# 2 on a usage error. Only the first error line of a capped model is printed, redacted
# and truncated, and no other model output is printed, so a key in an error message
# never reaches the terminal or a log.
#
# The second form reads ~/.local/share/opencode/opencode.db, table session_message
# (`$.error.message`, `$.retry.error.message`) and lists provider errors from the last
# <minutes> minutes with their session ids, so a stalled thread's cause is one command
# away. It prints nothing when there is nothing recent; exit 1 when the database or
# sqlite3 is missing or unreadable.
#
# A model whose real worker turn hit the free usage limit within the hold window is `capped`
# without a call and never picked (scripts/opencode-worker-limits.sh, config#2564).
#
# Env: OPENCODE_BIN (default `opencode` on PATH), OPENCODE_PREFLIGHT_TIMEOUT (60),
#      OPENCODE_PREFLIGHT_DB, OPENCODE_RECENT_ERRORS_MINUTES (60).
set -euo pipefail

print_usage() {
  cat <<'EOF'
usage: opencode-preflight.sh <model> [<model> ...] [--timeout <seconds>]
       opencode-preflight.sh --recent-errors [<minutes>]

For each model, run `opencode run -m <model> "reply ok"` once from a scratch directory
and print `<model> ok`, `<model> capped <reason>`, `<model> no-credit` or
`<model> unavailable`, then `pick: <first ok model>` (or `pick: none`).
Exit 0 when some model is ok, 1 when none is, 2 on a usage error.

--recent-errors [<minutes>]  list provider errors from ~/.local/share/opencode/opencode.db
                             (session_message) over the last <minutes> (default 60),
                             with session ids; prints nothing when there are none.

Env: OPENCODE_BIN, OPENCODE_PREFLIGHT_TIMEOUT (default 60), OPENCODE_PREFLIGHT_DB,
     OPENCODE_RECENT_ERRORS_MINUTES (default 60). Never prints a key.
EOF
}

usage_error() {
  print_usage >&2
  exit 2
}

# Strip anything shaped like a credential value before a line is printed. The capped
# reason is the only model output ever printed; the rest is classified, not echoed.
redact() {
  sed -E \
    -e 's/(api[_-]?key|access[_-]?token|refresh[_-]?token|authorization|bearer|token|secret|password)([[:space:]]*[:=][[:space:]]*)[^[:space:]]+/\1\2[redacted]/Ig' \
    -e 's/(Bearer)[[:space:]]+[^[:space:]]+/\1 [redacted]/Ig' \
    -e 's/sk-[A-Za-z0-9_-]{8,}/[redacted]/g' \
    -e 's/aest_[A-Za-z0-9_-]+/[redacted]/g'
}

# Flatten one captured line for printing: drop ANSI escapes, collapse whitespace,
# redact, truncate.
clean_line() {
  local line="$1"
  line="$(printf '%s' "$line" | sed -E $'s/\033\\[[0-9;]*m//g; s/[[:space:]]+/ /g; s/^ //; s/ $//' | redact)"
  printf '%s' "${line:0:200}"
}

no_credit_re='insufficient credits?|insufficient balance|no credits?|credits? (are )?(exhausted|depleted)|payment required'
capped_re='free usage limit|usage limit|limit reached|quota|rate.?limit|too many requests|requests per (day|minute)|\b429\b|daily limit|exceeded.*(limit|quota)'

first_matching_line() {
  local pattern="$1" file="$2" line=""
  line="$(grep -i -E -m 1 -- "$pattern" "$file" || true)"
  clean_line "$line"
}

timeout_s="${OPENCODE_PREFLIGHT_TIMEOUT:-60}"
recent_minutes="${OPENCODE_RECENT_ERRORS_MINUTES:-60}"
recent=0
models=()

while (( $# > 0 )); do
  case "$1" in
    -h | --help) print_usage; exit 0 ;;
    --recent-errors)
      recent=1; shift
      if (( $# > 0 )) && [[ "$1" =~ ^[0-9]+$ ]]; then recent_minutes="$1"; shift; fi
      ;;
    --recent-errors=*) recent=1; recent_minutes="${1#*=}"; shift ;;
    --timeout)
      (( $# >= 2 )) || usage_error
      timeout_s="$2"; shift 2 ;;
    --timeout=*) timeout_s="${1#*=}"; shift ;;
    --) shift; while (( $# > 0 )); do models+=("$1"); shift; done ;;
    -*) usage_error ;;
    *) models+=("$1"); shift ;;
  esac
done

if [[ ! "$timeout_s" =~ ^[0-9]+$ ]] || (( timeout_s <= 0 )); then usage_error; fi
if [[ ! "$recent_minutes" =~ ^[0-9]+$ ]] || (( recent_minutes <= 0 )); then usage_error; fi

if (( recent )); then
  (( ${#models[@]} == 0 )) || usage_error

  db_path="${OPENCODE_PREFLIGHT_DB:-}"
  if [[ -z "$db_path" ]]; then
    if [[ -n "${XDG_DATA_HOME:-}" ]]; then
      db_path="$XDG_DATA_HOME/opencode/opencode.db"
    else
      db_path="${HOME:-/nonexistent}/.local/share/opencode/opencode.db"
    fi
  fi
  [[ -f "$db_path" ]] || { echo "opencode-preflight: no opencode database at $db_path" >&2; exit 1; }
  command -v sqlite3 >/dev/null 2>&1 || { echo "opencode-preflight: sqlite3 is not on PATH (needed to read $db_path)" >&2; exit 1; }

  now_s="$(date +%s)"
  cutoff_s=$(( now_s - recent_minutes * 60 ))
  cutoff_ms=$(( cutoff_s * 1000 ))
  # time_created is epoch milliseconds in current opencode (13 digits); accept epoch
  # seconds too, so a row is never missed only for its unit.
  rows="$(sqlite3 -readonly -noheader -separator "$(printf '\t')" "$db_path" "
    SELECT session_id, time_created,
      replace(replace(coalesce(json_extract(data, '\$.error.message'),
                                json_extract(data, '\$.retry.error.message'), ''),
                      char(10), ' '), char(9), ' ')
    FROM session_message
    WHERE coalesce(json_extract(data, '\$.error.message'),
                   json_extract(data, '\$.retry.error.message')) IS NOT NULL
      AND (time_created >= ${cutoff_ms}
           OR (time_created >= ${cutoff_s} AND time_created < 100000000000))
    ORDER BY time_created DESC
    LIMIT 100;" 2>&1)" || { echo "opencode-preflight: could not read $db_path: $rows" >&2; exit 1; }

  [[ -n "$rows" ]] || exit 0
  while IFS=$'\t' read -r session_id created message; do
    [[ -n "$session_id" ]] || continue
    epoch_s="$created"
    if [[ "$created" =~ ^[0-9]+$ ]] && (( created >= 100000000000 )); then epoch_s=$(( created / 1000 )); fi
    stamp="$(date -u -d "@$epoch_s" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s' "$created")"
    printf '%s %s %s\n' "$session_id" "$stamp" "$(clean_line "$message")"
  done <<<"$rows"
  exit 0
fi

(( ${#models[@]} > 0 )) || usage_error

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -A worker_holds=()
if ! worker_limits="$(bash "$script_dir/opencode-worker-limits.sh")"; then
  echo "opencode-preflight: could not read recent opencode worker-turn limits; results may be stale" >&2
  worker_limits=""
fi
while IFS=$'\t' read -r held_model held_last held_retry; do
  [[ -n "$held_model" ]] || continue
  worker_holds["$held_model"]="$held_last $held_retry"
done <<<"$worker_limits"

opencode_bin="${OPENCODE_BIN:-opencode}"
have_bin=0
if [[ "$opencode_bin" == */* ]]; then
  [[ -x "$opencode_bin" ]] && have_bin=1
else
  command -v "$opencode_bin" >/dev/null 2>&1 && have_bin=1
fi
have_timeout=0
command -v timeout >/dev/null 2>&1 && have_timeout=1

scratch="$(mktemp -d "${TMPDIR:-/tmp}/opencode-preflight.XXXXXX")"
out_file="$(mktemp "${TMPDIR:-/tmp}/opencode-preflight-out.XXXXXX")"
trap 'rm -rf "$scratch" "$out_file"' EXIT

pick=""
for model in "${models[@]}"; do
  hold_key="$model"
  case "$model" in
    */*) ;;
    *) hold_key="opencode/$model" ;;
  esac
  if [[ -n "${worker_holds[$hold_key]:-}" ]]; then
    read -r held_last held_retry <<<"${worker_holds[$hold_key]}"
    printf '%s capped worker turn failed on the free usage limit at %s; not routable until %s\n' "$model" "$held_last" "$held_retry"
    continue
  fi
  if (( have_bin == 0 )); then
    printf '%s unavailable opencode-not-found\n' "$model"
    continue
  fi
  : >"$out_file"
  rc=0
  if (( have_timeout )); then
    (builtin cd "$scratch" && timeout --kill-after=5 "$timeout_s" "$opencode_bin" run -m "$model" "reply ok") >"$out_file" 2>&1 || rc=$?
  else
    (builtin cd "$scratch" && "$opencode_bin" run -m "$model" "reply ok") >"$out_file" 2>&1 || rc=$?
  fi

  if (( rc == 124 || rc == 137 )); then
    printf '%s unavailable timeout\n' "$model"
  elif grep -qiE -- "$no_credit_re" "$out_file"; then
    printf '%s no-credit\n' "$model"
  elif grep -qiE -- "$capped_re" "$out_file"; then
    reason="$(first_matching_line "$capped_re" "$out_file")"
    if [[ -n "$reason" ]]; then
      printf '%s capped %s\n' "$model" "$reason"
    else
      printf '%s capped\n' "$model"
    fi
  elif (( rc == 0 )); then
    printf '%s ok\n' "$model"
    [[ -n "$pick" ]] || pick="$model"
  else
    printf '%s unavailable\n' "$model"
  fi
done

if [[ -n "$pick" ]]; then
  printf 'pick: %s\n' "$pick"
  exit 0
fi
printf 'pick: none\n'
exit 1
