#!/usr/bin/env bash
# Write the sample_board device tokens from Bitwarden Secrets Manager to the
# files the clients read (argus#477): the MCP headersHelper
# (hooks/sample_board-mcp-headers.mjs) and the SessionStart hook (argus#476).
#
#   ~/.argus/sample_board/token                    sample_board-token-hstb
#   <Windows home>/.argus/sample_board/token       sample_board-token-windows
#   ~/.argus/sample_board/token (on exhosta)       sample_board-token-exhosta
#
# Run on HSTB or on the exhosta. Windows has no bws, so its token is written
# over /mnt/c from HSTB, the same way sync-settings.sh reaches the Windows
# settings file. The machine is told apart by /mnt/c (WSL interop): present
# means hstb, absent means exhosta. NOTICE_BOARD_DEVICE overrides it.
# Override the Windows home with NOTICE_BOARD_WINDOWS_HOME; a missing one is
# skipped with a warning. Re-run after rotating a token.
#
# Usage: bash scripts/sample_board-client-token.sh [--dry-run]
set -euo pipefail

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

# Non-interactive callers lack ~/.local/bin; append so a caller's PATH keeps precedence.
export PATH="${PATH}:${HOME}/.local/bin"

BWS_TOKEN_FILE="${BWS_TOKEN_FILE:-${HOME}/.bws_token}"
if [[ -d /mnt/c ]]; then DEFAULT_DEVICE=hstb; else DEFAULT_DEVICE=exhosta; fi
DEVICE="${NOTICE_BOARD_DEVICE:-$DEFAULT_DEVICE}"
WINDOWS_HOME="${NOTICE_BOARD_WINDOWS_HOME:-/mnt/c/Users/${WINDOWS_USER:-example}}"

fail() { echo "✗ $*" >&2; exit 1; }

[[ -f "$BWS_TOKEN_FILE" ]] || fail "BWS token file ${BWS_TOKEN_FILE} not found"
set -a
# shellcheck source=/dev/null
source "$BWS_TOKEN_FILE"
set +a
[[ -n "${BWS_ACCESS_TOKEN:-}" ]] || fail "BWS_ACCESS_TOKEN not set in ${BWS_TOKEN_FILE}"
command -v bws >/dev/null || fail "bws not found"
command -v jq >/dev/null || fail "jq not found"

SECRETS_JSON="$(bws secret list -o json)"
secret() { jq -r --arg key "$1" '.[] | select(.key == $key) | .value' <<<"$SECRETS_JSON"; }

# Write via a temp file in the same directory, so a reader never sees a partial token.
write_token() {
  local key="$1" home="$2" value dir tmp
  value="$(secret "$key")"
  [[ -n "$value" ]] || fail "${key} is missing from BWS"
  dir="${home}/.argus/sample_board"
  if (( DRY_RUN )); then
    echo "  [dry-run] write ${key} to ${dir}/token"
    return 0
  fi
  mkdir -p "$dir"
  chmod 700 "$dir"
  tmp="$(mktemp "${dir}/token.XXXXXX")"
  chmod 600 "$tmp"
  printf '%s\n' "$value" > "$tmp"
  mv "$tmp" "${dir}/token"
  echo "  ✓ ${key} → ${dir}/token"
}

if [[ "$DEVICE" != "hstb" ]]; then
  write_token "sample_board-token-${DEVICE}" "$HOME"
  exit 0
fi

write_token sample_board-token-hstb "$HOME"
if [[ -d "$WINDOWS_HOME" ]]; then
  write_token sample_board-token-windows "$WINDOWS_HOME"
else
  echo "  ⚠  no Windows home at ${WINDOWS_HOME} — skipped the Windows token (set NOTICE_BOARD_WINDOWS_HOME)"
fi
