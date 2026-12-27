#!/usr/bin/env bash
# Source this: it points the loop's own `gh` calls at the loop's second token (example_conf#1698).
#
#   source "$(dirname "${BASH_SOURCE[0]}")/gh-loop-env.sh"        # from a script in hooks/
#
# One shared token's 5,000/h REST core quota ran out on 22 Nov and twice on 25 Nov 2026, with the
# owner chat, walkthroughs, workers and the tick all spending it (example_conf#1610, #1698). Owner
# decision on #1698, 25 Nov 2026 ~10:45 AEDT: the tick and workers get their own token.
#
# example_conf#1704 (owner decision, 25 Nov 2026 ~14:10 AEDT): the machine user was suspended at
# its first sign-in, so the loop now uses a GitHub App's installation tokens: own quota, no person to suspend.
# With an App id and private key available for any owner (hooks/gh-app-token.sh says how: a pair per owner, org-loop
# and pers-loop, example_conf#1806, else the old single EXAMPLE_REPO_GH_APP_ID / _PRIVATE_KEY pair),
# GH_BIN is set to hooks/gh-loop.sh and GH_LOOP_AUTH to app. The static token below stays the fallback behind it.
#
# The static token is looked up, in order:
#   1. $EXAMPLE_REPO_GH_LOOP_TOKEN (the BWS key of the same name; export it for a one-off run)
#   2. the first line of $GH_LOOP_TOKEN_FILE (default ~/.argus/private/EXAMPLE_REPO_GH_LOOP_TOKEN, mode 600:
#      `scripts/private-value.sh --sync` writes it from BWS, and the installers run that)
# When one is set and non-blank it is exported as GH_TOKEN, over any GH_TOKEN already there. When neither the App
# nor a token is set, nothing changes: the script keeps the owner's login, so a host before the App exists, a CI
# runner and a test all behave as before. GH_LOOP_AUTH (app, loop-token or login) records which one a script got.
#
# GitHub's primary limit is per USER, shared by every token of that user: the loop token must belong
# to a separate machine user, or it shares the owner's 5,000/h and changes nothing.
# It prints nothing: a token never reaches a transcript.

gh_loop_token() {
  local token="${EXAMPLE_REPO_GH_LOOP_TOKEN:-}" file="${GH_LOOP_TOKEN_FILE:-$HOME/.argus/private/EXAMPLE_REPO_GH_LOOP_TOKEN}"
  if [ -z "${token//[[:space:]]/}" ] && [ -r "$file" ]; then
    IFS= read -r token <"$file" || true
  fi
  token="${token//[[:space:]]/}"
  [ -z "$token" ] || printf '%s' "$token"
}

gh_loop_token_apply() {
  local token here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  token="$(gh_loop_token)"
  [ -z "$token" ] || export GH_TOKEN="$token"
  # The App (example_conf#1704): GH_BIN becomes hooks/gh-loop.sh, which mints and caches an installation token
  # per owner and falls back to GH_TOKEN (the static token above, else the host's login) when it cannot. A
  # GH_BIN already set (a test's stub, a custom gh) is left alone. Nothing here calls GitHub.
  if bash "$here/gh-app-token.sh" --configured >/dev/null 2>&1; then
    export GH_LOOP_AUTH=app
    [ -n "${GH_BIN:-}" ] || export GH_BIN="$here/gh-loop.sh"
  elif [ -n "$token" ]; then
    export GH_LOOP_AUTH=loop-token
  else
    export GH_LOOP_AUTH=login
  fi
  return 0
}

gh_loop_token_apply
