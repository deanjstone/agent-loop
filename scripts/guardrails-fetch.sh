#!/usr/bin/env bash
# Fetches the agent-guardrails tree that guardrails.pin names and prints its cache path (config#2509).
# The installers take the moved guard hooks from that path. It fails closed: a missing, malformed or
# mismatched pin, or an unreachable upstream, exits non-zero, so the install stops and the working
# hooks stay in place. The cache is written only after the pinned commit is checked out, and it is
# keyed by that commit, so a cached path is always the pinned tree.
#
# Environment (tests and mirrors only):
#   ARGUS_GUARDRAILS_TREE      a local checkout to use as the pinned tree (skips the pin; tests, CI)
#   ARGUS_GUARDRAILS_PIN_FILE  the pin file (default: guardrails.pin at the repo root)
#   ARGUS_GUARDRAILS_URL       the clone URL (default: https://github.com/<repo>.git)
#   ARGUS_GUARDRAILS_CACHE     the cache root (default: ~/.cache/argus/agent-guardrails)
set -euo pipefail

# A git hook exports these for the repository it runs in. The clone and checkout below must not
# read them, or they would check out the hook's repository instead of the pinned upstream.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -n "${ARGUS_GUARDRAILS_TREE:-}" ]]; then
  if [[ ! -d "$ARGUS_GUARDRAILS_TREE" ]]; then
    echo "guardrails-fetch: ARGUS_GUARDRAILS_TREE is not a directory: $ARGUS_GUARDRAILS_TREE" >&2
    exit 1
  fi
  printf '%s\n' "$ARGUS_GUARDRAILS_TREE"
  exit 0
fi

pin_file="${ARGUS_GUARDRAILS_PIN_FILE:-$repo_root/guardrails.pin}"
cache_root="${ARGUS_GUARDRAILS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/argus/agent-guardrails}"

fail() {
  echo "guardrails-fetch: $*" >&2
  exit 1
}

if [[ ! -f "$pin_file" ]]; then
  fail "no pin file at $pin_file"
fi

repo="$(sed -n 's/^repo=//p' "$pin_file" | head -n 1)"
sha="$(sed -n 's/^sha=//p' "$pin_file" | head -n 1)"

if [[ -z "$repo" ]]; then
  fail "pin file $pin_file has no repo= line"
fi
if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
  fail "pin sha is not a full 40-hex commit: '$sha'"
fi

url="${ARGUS_GUARDRAILS_URL:-https://github.com/$repo.git}"
dest="$cache_root/$sha"

if [[ -d "$dest" ]]; then
  printf '%s\n' "$dest"
  exit 0
fi

mkdir -p "$cache_root"
staging="$(mktemp -d "$cache_root/.fetch-XXXXXX")"
trap 'rm -rf "$staging"' EXIT

attempts="${ARGUS_GUARDRAILS_CLONE_ATTEMPTS:-3}"
cloned=0
for ((attempt = 1; attempt <= attempts; attempt++)); do
  if git clone --quiet --no-checkout "$url" "$staging/tree"; then
    cloned=1
    break
  fi
  rm -rf "$staging/tree"
  if ((attempt < attempts)); then
    sleep "${ARGUS_GUARDRAILS_RETRY_DELAY:-5}"
  fi
done
if [[ "$cloned" -ne 1 ]]; then
  fail "clone of $url failed after $attempts attempt(s)"
fi
if ! git -C "$staging/tree" -c advice.detachedHead=false checkout --quiet --detach "$sha"; then
  fail "pin $sha is not in $repo"
fi

actual="$(git -C "$staging/tree" rev-parse HEAD)"
if [[ "$actual" != "$sha" ]]; then
  fail "checked out $actual, pin is $sha"
fi

mv "$staging/tree" "$dest"
printf '%s\n' "$dest"
