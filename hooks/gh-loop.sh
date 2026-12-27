#!/usr/bin/env bash
# `gh`, run with the loop's GitHub App installation token for the owner the call names (example_conf#1704).
#
#   gh-loop.sh issue view 5 -R deanjstone/context          # GH_TOKEN = the App's installation on deanjstone
#   gh-loop.sh api repos/acme-org/argus/compare/a...b # ... on acme-org
#
# hooks/gh-loop-env.sh points GH_BIN here when an App is configured, so every loop script that calls "$GH_BIN"
# spends the App's quota. The owner comes from the first of: -R/--repo, an api path `repos/<owner>/...`, a
# github.com URL; a call that names none (`gh api rate_limit`, `gh repo list`) uses GH_LOOP_DEFAULT_OWNER
# (default acme-org). The App is the owner's own (acme-org: org-loop, deanjstone: pers-loop), else the
# old single one (hooks/gh-app-token.sh, example_conf#1806). A user-scoped api call (`gh api user/...`) keeps the caller's own login: an App has
# no user to answer it.
#
# When no token can be minted (no App configured, the App is not installed on that owner, GitHub refused) the
# call runs with whatever GH_TOKEN the caller had, so the loop degrades to the static loop token or the host's
# login instead of stopping. Every argument reaches gh unchanged; gh's exit status is this script's.
#
# Env: GH_LOOP_REAL_BIN (the gh to run, default gh), GH_LOOP_DEFAULT_OWNER.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
real="${GH_LOOP_REAL_BIN:-gh}"

# owner_of_repo VALUE: the owner of OWNER/REPO or HOST/OWNER/REPO.
owner_of_repo() {
  local value="$1"
  case "$value" in
    */*/*) value="${value#*/}" ;;
  esac
  printf '%s' "${value%%/*}"
}

# call_owner ARGS...: the owner to mint for, "-" when the call needs the caller's own login, else the default.
call_owner() {
  local prev="" arg path first="${1:-}"
  for arg in "$@"; do
    case "$prev" in
      -R | --repo) owner_of_repo "$arg"; return ;;
    esac
    case "$arg" in
      --repo=*) owner_of_repo "${arg#--repo=}"; return ;;
      repos/* | /repos/*)
        path="${arg#/}"; path="${path#repos/}"
        printf '%s' "${path%%/*}"; return ;;
      https://github.com/*)
        path="${arg#https://github.com/}"
        printf '%s' "${path%%/*}"; return ;;
      user | user/* | user\?*)
        [ "$first" = api ] && { printf '%s' "-"; return; } ;;
    esac
    prev="$arg"
  done
  printf '%s' "${GH_LOOP_DEFAULT_OWNER:-acme-org}"
}

owner="$(call_owner "$@")"
if [ "$owner" != "-" ] && token="$(bash "$here/gh-app-token.sh" "$owner" 2>/dev/null)" && [ -n "$token" ]; then
  export GH_TOKEN="$token"
fi
exec "$real" "$@"
