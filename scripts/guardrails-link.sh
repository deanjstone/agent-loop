#!/usr/bin/env bash
# Builds a real hooks directory for one host (config#2509): one symlink per guard hook into the
# pinned agent-guardrails tree, and one symlink per hook that stays in this repo, hooks/git
# included. Usage: guardrails-link.sh <dest-dir> <this-repo-hooks-dir>
#
# It fetches the pin before it touches anything, so a missing or mismatched pin leaves the
# destination as it was. A legacy symlink at the destination (the whole-directory link this
# replaces) is removed as a link only; the directory it pointed at is never touched. A pinned name
# wins over a local one of the same name. A link whose source has gone is pruned on the next run.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: guardrails-link.sh <dest-dir> <this-repo-hooks-dir>" >&2
  exit 2
fi

dest="$1"
repo_hooks="$2"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fail() {
  echo "guardrails-link: $*" >&2
  exit 1
}

tree="$(bash "$script_dir/guardrails-fetch.sh")" || fail "pinned tree unavailable; destination left as it was"
pinned_hooks="$tree/hooks"
[[ -d "$pinned_hooks" ]] || fail "pinned tree has no hooks/ directory: $tree"
[[ -d "$repo_hooks" ]] || fail "no hooks directory at $repo_hooks"

shopt -s nullglob
declare -A wanted=()
for entry in "$pinned_hooks"/*; do
  wanted["$(basename "$entry")"]="$entry"
done
for entry in "$repo_hooks"/*; do
  name="$(basename "$entry")"
  [[ -n "${wanted[$name]:-}" ]] || wanted["$name"]="$entry"
done

if [[ -L "$dest" ]]; then
  unlink "$dest"
fi
mkdir -p "$dest"

for existing in "$dest"/* "$dest"/.[!.]*; do
  [[ -e "$existing" || -L "$existing" ]] || continue
  name="$(basename "$existing")"
  if [[ -n "${wanted[$name]:-}" ]]; then
    continue
  fi
  if [[ -L "$existing" ]]; then
    unlink "$existing"
  else
    echo "guardrails-link: left unmanaged file $existing in place" >&2
  fi
done

linked=0
for name in "${!wanted[@]}"; do
  target="${wanted[$name]}"
  link="$dest/$name"
  if [[ -d "$link" && ! -L "$link" ]]; then
    fail "$link is a real directory; move it aside and re-run"
  fi
  ln -sfn "$target" "$link"
  linked=$((linked + 1))
done

echo "guardrails-link: $linked links in $dest"
