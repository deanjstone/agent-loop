#!/usr/bin/env bash
# Write the loop-state MCP's role tokens from Bitwarden Secrets Manager to the files its
# headersHelper (hooks/loop-state-mcp-headers.mjs) reads (example_conf#669):
#
#   ~/.argus/loop-state/afk.token         loop-state-token-afk
#   ~/.argus/loop-state/direction.token   loop-state-token-direction
#   ~/.argus/loop-state/worker.token      loop-state-token-worker
#
# The same three secrets feed the server's LOOP_STATE_TOKENS (argus
# apps/loop-state-mcp/deploy.sh). Run on HSTB and on the exhosta (the standby threads, #770), after
# the server is deployed and after rotating a token. Every token is checked before any
# file is written.
#
# Usage: bash scripts/loop-state-client-token.sh [--dry-run]
set -euo pipefail

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

# Non-interactive callers lack ~/.local/bin; append so a caller's PATH keeps precedence.
export PATH="${PATH}:${HOME}/.local/bin"

BWS_TOKEN_FILE="${BWS_TOKEN_FILE:-${HOME}/.bws_token}"
ROLES=(afk direction worker)
DIR="${HOME}/.argus/loop-state"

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

for role in "${ROLES[@]}"; do
  [[ -n "$(secret "loop-state-token-${role}")" ]] || fail "loop-state-token-${role} is missing from BWS"
done

if (( DRY_RUN )); then
  for role in "${ROLES[@]}"; do echo "  [dry-run] write loop-state-token-${role} to ${DIR}/${role}.token"; done
  exit 0
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
# Write via a temp file in the same directory, so a reader never sees a partial token.
for role in "${ROLES[@]}"; do
  tmp="$(mktemp "${DIR}/${role}.token.XXXXXX")"
  chmod 600 "$tmp"
  printf '%s\n' "$(secret "loop-state-token-${role}")" > "$tmp"
  mv "$tmp" "${DIR}/${role}.token"
  echo "  ✓ loop-state-token-${role} → ${DIR}/${role}.token"
done
