#!/usr/bin/env bash
# Worker start (config#1883, config#1821 step 5): creates the worker's own worktree off origin/main.
#
#   bash ~/repos/agent-loop/scripts/worker/start.sh <branch> <repo-dir>
#
# <branch> needs a commit-type prefix (feat/, fix/, chore/, docs/, refactor/, test/, ci/, perf/).
# The worktree goes to ~/.t3/worktrees/<repo>/<branch-slug>, where the slug is the branch with
# `/` replaced by `-`. Fetches origin first, so the branch starts from the current origin/main.
# Refuses an existing branch or path, and a repo-dir that is not a git checkout.
# Prints the worktree path on stdout.
#
# Exit status:
#   0  worktree created
#   1  refused (branch exists, path exists, fetch failed, or worktree add failed)
#   2  usage error
set -euo pipefail

usage() {
  cat <<'EOF'
usage: start.sh <branch> <repo-dir>
EOF
}

[ "$#" -eq 2 ] || { usage >&2; exit 2; }
branch="$1"
repo_dir="$2"

case "$branch" in
  feat/* | fix/* | chore/* | docs/* | refactor/* | test/* | ci/* | perf/*) ;;
  *) echo "start: branch must start with a commit-type prefix (feat/, fix/, chore/, docs/, refactor/, test/, ci/, perf/): ${branch}" >&2; exit 2 ;;
esac
[ "$branch" != "main" ] || { echo "start: refused: never work on main" >&2; exit 2; }

[ -d "$repo_dir" ] || { echo "start: repo-dir not found: $repo_dir" >&2; exit 2; }
repo_root="$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null)" || { echo "start: not a git checkout: $repo_dir" >&2; exit 2; }
repo_name="$(basename "$repo_root")"
slug="${branch//\//-}"
worktree_path="$HOME/.t3/worktrees/${repo_name}/${slug}"

if git -C "$repo_root" show-ref --verify --quiet "refs/heads/${branch}"; then
  echo "start: refused: branch ${branch} already exists" >&2
  exit 1
fi
if [ -e "$worktree_path" ]; then
  echo "start: refused: path already exists: ${worktree_path}" >&2
  exit 1
fi

if ! git -C "$repo_root" fetch --prune origin >/dev/null 2>&1; then
  echo "start: refused: git fetch origin failed" >&2
  exit 1
fi

mkdir -p "$(dirname "$worktree_path")"
if ! git -C "$repo_root" worktree add "$worktree_path" -b "$branch" origin/main >/dev/null 2>&1; then
  echo "start: git worktree add failed for ${worktree_path}" >&2
  exit 1
fi

echo "$worktree_path"
