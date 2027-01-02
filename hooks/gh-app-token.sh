#!/usr/bin/env bash
# Mint, cache and refresh a GitHub App installation token for one owner (example_conf#1704).
#
#   gh-app-token.sh <owner>              print the installation token for <owner>'s installation of the loop's App
#   gh-app-token.sh --configured [owner] exit 0 when an App id and private key are both available: for <owner>
#                                        (its own pair, else the old single pair), or with no owner for any owner
#   gh-app-token.sh --report             print one line per owner (acme-org, deanjstone) naming the pair it
#                                        uses (org-loop, pers-loop, legacy or none), never a value; exit 0 when
#                                        every owner has a pair
#   gh-app-token.sh --jwt [ID_VAR KEY_VAR]  print the App's own 9-minute JWT (no GitHub call, not cached), signed
#                                        with the id and key held in those two variables (default the old single
#                                        pair), for GET /app: a private App answers 404 anonymously and only its
#                                        own JWT reads its permissions and events (scripts/verify-apps.sh,
#                                        example_conf#1805)
#
# An installation token has its own REST quota (5,000/h, more with repos), belongs to no person and cannot be
# suspended as a user account is (the machine user of example_conf#1698 was). It lasts one hour. An installation
# belongs to one account, so the loop mints one token per owner (acme-org, deanjstone) and hooks/gh-loop.sh
# picks by the repo a gh call names.
#
# The App id and private key come from the environment, else from ~/.argus/private/<KEY> (mode 600, written by
# `scripts/private-value.sh --sync` from BWS; no hook calls BWS). One private App per owner (example_conf#1806):
#   acme-org  ARGUS_CONFIG_GH_APP_ORG_LOOP_ID,  ARGUS_CONFIG_GH_APP_ORG_LOOP_PRIVATE_KEY   (the org-loop App)
#   deanjstone     ARGUS_CONFIG_GH_APP_PERS_LOOP_ID, ARGUS_CONFIG_GH_APP_PERS_LOOP_PRIVATE_KEY  (the pers-loop App)
# The key is the PEM; a one-line copy with literal \n works too. An owner whose own pair is not complete (an id
# with no key, or neither) falls back to the old single pair, which any owner may use until the public App is
# retired: ARGUS_CONFIG_GH_APP_ID, ARGUS_CONFIG_GH_APP_PRIVATE_KEY. Any other owner uses the old pair only.
#
# The token is cached in ~/.argus/private/gh-app-token-<owner> (mode 600): line 1 its expiry (epoch seconds),
# line 2 the token. It is served while 10 minutes or more remain (GH_APP_REFRESH_SECONDS) and minted again
# below that. The installation id is cached beside it (gh-app-installation-<owner>) and looked up once.
# A failed mint leaves a marker so the next calls within 60 s (GH_APP_RETRY_SECONDS) fail at once instead of
# calling GitHub again.
#
# Exit codes: 0 token printed; 1 not configured or GitHub refused (reason on stderr); 2 bad arguments;
# 3 the App is not installed on <owner>. stdout carries the token and nothing else; stderr never carries a
# token or the key. Needs only openssl, curl, jq and flock.
#
# Env (tests): GH_APP_PRIVATE_DIR, GH_APP_CURL, GH_APP_API_URL, GH_APP_REFRESH_SECONDS, GH_APP_RETRY_SECONDS.
set -euo pipefail

PRIVATE_DIR="${GH_APP_PRIVATE_DIR:-$HOME/.argus/private}"
SETTINGS_FILE="${AGENT_LOOP_SETTINGS:-${HOME:-/nonexistent}/.config/agent-loop/settings.env}"
API="${GH_APP_API_URL:-https://api.github.com}"
CURL="${GH_APP_CURL:-curl}"
REFRESH_BELOW="${GH_APP_REFRESH_SECONDS:-600}"
RETRY_AFTER="${GH_APP_RETRY_SECONDS:-60}"

usage() { echo "usage: $0 <owner> | --configured [owner] | --report | --jwt [ID_VAR KEY_VAR]" >&2; exit 2; }
fail() { echo "gh-app-token: $*" >&2; exit "${2:-1}"; }

# resolve KEY: the environment variable, else the first-class private file, else nothing.
resolve() {
  local key="$1" value="${!1:-}"
  if [ -z "${value//[[:space:]]/}" ] && [ -r "$PRIVATE_DIR/$key" ]; then
    value="$(cat "$PRIVATE_DIR/$key")"
  fi
  printf '%s' "$value"
}

# require_setting KEY: read from env or AGENT_LOOP_SETTINGS; fail naming KEY and SETTINGS_FILE when missing.
require_setting() {
  local key="$1" value="${!1:-}"
  if [ -z "${value//[[:space:]]/}" ] && [ -r "$SETTINGS_FILE" ]; then
    value="$(sed -nE "s/^${key}=[\"']?([^\"'\r]*)[\"']?[[:space:]\r]*$/\1/p;T;q" "$SETTINGS_FILE")"
  fi
  value="${value//$'\r'/}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [ -z "$value" ]; then
    fail "$key is not set: add it as $key=<value> to $SETTINGS_FILE (see settings.example.env) or set it in the environment"
  fi
  printf '%s' "${value,,}"
}

GH_ORG=""
GH_OWNER=""
OWNERS_WITH_PAIRS=""

load_owners() {
  if [ -z "$OWNERS_WITH_PAIRS" ]; then
    GH_ORG="$(require_setting AGENT_LOOP_GH_ORG)" || exit 1
    GH_OWNER="$(require_setting AGENT_LOOP_GH_OWNER)" || exit 1
    OWNERS_WITH_PAIRS="$GH_ORG $GH_OWNER"
  fi
}

# pair_prefix OWNER: the BWS key prefix of the pair that belongs to OWNER, empty for an owner with none of its own.
pair_prefix() {
  load_owners
  if [ "$1" = "$GH_ORG" ]; then
    printf '%s' ARGUS_CONFIG_GH_APP_ORG_LOOP
  elif [ "$1" = "$GH_OWNER" ]; then
    printf '%s' ARGUS_CONFIG_GH_APP_PERS_LOOP
  fi
}

APP_ID=""
PRIVATE_KEY=""
PAIR=""

# load_pair ID_KEY KEY_KEY: set APP_ID and PRIVATE_KEY from those two keys; true when both are usable.
load_pair() {
  APP_ID="$(resolve "$1")"
  APP_ID="${APP_ID//[[:space:]]/}"
  PRIVATE_KEY="$(resolve "$2")"
  case "$PRIVATE_KEY" in
    *$'\n'*) ;;
    *) PRIVATE_KEY="${PRIVATE_KEY//\\n/$'\n'}" ;;
  esac
  [ -n "$APP_ID" ] && [[ "$PRIVATE_KEY" == *"PRIVATE KEY"* ]]
}

# load_config OWNER: the owner's own pair, else the old single pair. PAIR names the one chosen.
load_config() {
  load_owners
  local prefix
  prefix="$(pair_prefix "${1:-}")"
  if [ -n "$prefix" ] && load_pair "${prefix}_ID" "${prefix}_PRIVATE_KEY"; then
    PAIR="${prefix#ARGUS_CONFIG_GH_APP_}"
    PAIR="${PAIR,,}"
    PAIR="${PAIR//_/-}"
    return 0
  fi
  PAIR=legacy
  if load_pair ARGUS_CONFIG_GH_APP_ID ARGUS_CONFIG_GH_APP_PRIVATE_KEY; then
    return 0
  fi
  PAIR=none
  APP_ID=""
  PRIVATE_KEY=""
  return 1
}

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# make_jwt: the App's JWT (RS256, `iss` the App id, 9 minutes) on stdout. Needs APP_ID, PRIVATE_KEY and WORK.
make_jwt() {
  local now header payload unsigned signature
  now="$(date +%s)"
  header='{"alg":"RS256","typ":"JWT"}'
  payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$APP_ID")"
  unsigned="$(printf '%s' "$header" | b64url).$(printf '%s' "$payload" | b64url)"
  printf '%s\n' "$PRIVATE_KEY" >"$WORK/key.pem"
  signature="$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign "$WORK/key.pem" -binary | b64url)" || return 1
  rm -f "$WORK/key.pem"
  printf '%s.%s' "$unsigned" "$signature"
}

# --jwt [ID_VAR KEY_VAR]: print the JWT of the App whose id and key those two variables hold (env, else
# ~/.argus/private/<VAR>; default the old single pair), for GET /app, which answers a private App only to its own
# JWT (scripts/verify-apps.sh, example_conf#1805). No call to GitHub, nothing cached.
if [ "${1:-}" = "--jwt" ]; then
  [ "$#" -eq 1 ] || [ "$#" -eq 3 ] || usage
  ID_VAR="${2:-ARGUS_CONFIG_GH_APP_ID}"
  KEY_VAR="${3:-ARGUS_CONFIG_GH_APP_PRIVATE_KEY}"
  for var_name in "$ID_VAR" "$KEY_VAR"; do
    [[ "$var_name" =~ ^[A-Z][A-Z0-9_]*$ ]] || fail "--jwt takes upper-case variable names, got '$var_name'" 2
  done
  load_pair "$ID_VAR" "$KEY_VAR" || fail "no App configured under $ID_VAR and $KEY_VAR"
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  umask 077
  make_jwt || fail "could not sign the App JWT: is $KEY_VAR a valid RSA key?"
  printf '\n'
  exit 0
fi

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage

if [ "$1" = "--configured" ]; then
  load_owners
  if [ "$#" -eq 2 ]; then
    load_config "${2,,}"
    exit $?
  fi
  for owner in $OWNERS_WITH_PAIRS; do
    load_config "$owner" && exit 0
  done
  load_config ""
  exit $?
fi

if [ "$1" = "--report" ]; then
  [ "$#" -eq 1 ] || usage
  load_owners
  missing=0
  for owner in $OWNERS_WITH_PAIRS; do
    load_config "$owner" || missing=1
    printf '%s: %s\n' "$owner" "$PAIR"
  done
  exit "$missing"
fi

[ "$#" -eq 1 ] || usage
OWNER="$1"
[[ "$OWNER" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "owner must be a GitHub account name, got '$OWNER'" 2
OWNER="${OWNER,,}"

load_config "$OWNER" || fail "no GitHub App configured for $OWNER (ARGUS_CONFIG_GH_APP_ORG_LOOP_*, ARGUS_CONFIG_GH_APP_PERS_LOOP_* or the old ARGUS_CONFIG_GH_APP_ID and ARGUS_CONFIG_GH_APP_PRIVATE_KEY)"

CACHE="$PRIVATE_DIR/gh-app-token-$OWNER"
INSTALL_CACHE="$PRIVATE_DIR/gh-app-installation-$OWNER"
FAILED="$PRIVATE_DIR/gh-app-token-$OWNER.failed"

# cached_token: print the cached token when enough of its hour is left.
cached_token() {
  local expiry token
  [ -r "$CACHE" ] || return 1
  { IFS= read -r expiry && IFS= read -r token; } <"$CACHE" || return 1
  [[ "$expiry" =~ ^[0-9]+$ ]] && [ -n "$token" ] || return 1
  [ $((expiry - $(date +%s))) -ge "$REFRESH_BELOW" ] || return 1
  printf '%s\n' "$token"
}

if cached_token; then
  exit 0
fi

mkdir -p "$PRIVATE_DIR"
chmod 700 "$PRIVATE_DIR"

if [ -e "$FAILED" ]; then
  last="$(stat -c %Y "$FAILED" 2>/dev/null || echo 0)"
  if [ $(($(date +%s) - last)) -lt "$RETRY_AFTER" ]; then
    fail "the last mint for $OWNER failed under $RETRY_AFTER s ago; not calling GitHub again yet"
  fi
fi

# One minter per owner: a second caller waits, then finds the fresh token.
exec 9>"$CACHE.lock"
flock -w 30 9 || fail "could not take the mint lock for $OWNER"
if cached_token; then
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077

JWT="$(make_jwt)" || { touch "$FAILED"; fail "could not sign the App JWT: is the $PAIR private key a valid RSA key?"; }

# api METHOD PATH: the response body is in $WORK/body; returns 0 on a 2xx. The JWT goes in a header file, not argv.
api() {
  local code
  printf 'Authorization: Bearer %s\n' "$JWT" >"$WORK/headers"
  code="$("$CURL" -sS -X "$1" -H "@$WORK/headers" -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' -o "$WORK/body" -w '%{http_code}' "$API$2")" || return 1
  [ "${code:0:1}" = 2 ]
}

reason() { jq -r '.message // empty' "$WORK/body" 2>/dev/null | head -n 1; }

installation_id() {
  local id
  if [ -r "$INSTALL_CACHE" ] && IFS= read -r id <"$INSTALL_CACHE" && [[ "$id" =~ ^[0-9]+$ ]]; then
    printf '%s' "$id"
    return 0
  fi
  api GET "/app/installations?per_page=100" || { touch "$FAILED"; fail "listing the App's installations failed: $(reason)"; }
  id="$(jq -r --arg owner "$OWNER" '[.[] | select((.account.login | ascii_downcase) == $owner)][0].id // empty' "$WORK/body")"
  [ -n "$id" ] || fail "the App is not installed on $OWNER" 3
  printf '%s\n' "$id" >"$INSTALL_CACHE"
  printf '%s' "$id"
}

mint() {
  local id="$1"
  api POST "/app/installations/$id/access_tokens"
}

HAD_INSTALLATION_CACHE=0
[ -r "$INSTALL_CACHE" ] && HAD_INSTALLATION_CACHE=1
ID="$(installation_id)" || exit $?
if ! mint "$ID"; then
  # A removed and reinstalled App changes the installation id: a cached id is looked up again once.
  if [ "$HAD_INSTALLATION_CACHE" -eq 1 ]; then
    rm -f "$INSTALL_CACHE"
    ID="$(installation_id)" || exit $?
    mint "$ID" || { touch "$FAILED"; fail "minting an installation token for $OWNER failed: $(reason)"; }
  else
    touch "$FAILED"
    fail "minting an installation token for $OWNER failed: $(reason)"
  fi
fi

TOKEN="$(jq -r '.token // empty' "$WORK/body")"
EXPIRES_AT="$(jq -r '.expires_at // empty' "$WORK/body")"
[ -n "$TOKEN" ] && [ -n "$EXPIRES_AT" ] || { touch "$FAILED"; fail "GitHub's answer for $OWNER carried no token or expiry"; }
EXPIRY="$(date -d "$EXPIRES_AT" +%s)" || { touch "$FAILED"; fail "unreadable expiry '$EXPIRES_AT'"; }

STAGED="$(mktemp "$PRIVATE_DIR/.gh-app-token.XXXXXX")"
printf '%s\n%s\n' "$EXPIRY" "$TOKEN" >"$STAGED"
chmod 600 "$STAGED"
mv "$STAGED" "$CACHE"
rm -f "$FAILED"
printf '%s\n' "$TOKEN"
