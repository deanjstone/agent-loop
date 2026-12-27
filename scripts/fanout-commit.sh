#!/usr/bin/env bash
# Commits one change into a repo's branch the way a multi-repo fan-out must (example_conf#1723,
# still true on branch + PR: a rebase-merge lands every commit on main, so each carries the line):
# a conventional subject, `Refs <owner/repo#N>`, and the `README: not needed because ...` line
# the README guard reads. The guard checks the commit messages of the whole push range, so a
# vendored-script sync, a workflow edit or a rename pushed without the line goes red in every
# target repo at once (19 red SHAs, 19-26 Nov 2026).
#
#   bash scripts/fanout-commit.sh commit <repo-checkout> "<type: subject>" <owner/repo#N> \
#        [--reason "<why no README change>"] [--dry-run]
#   bash scripts/fanout-commit.sh verify <repo-checkout>
#
# commit: stages everything in <repo-checkout> and runs that repo's own vendored
# .github/scripts/readme-guard.sh (this repo's copy when it has none) over the staged change and
# the message. With --reason the message gets the README line. Without one, a change the guard
# calls README-relevant is refused (exit 1, nothing committed, the index left as it was).
# --dry-run prints the message and the verdict and commits nothing. It never pushes.
#
# verify: run it before the push. It fetches origin/main and runs the same guard over
# origin/main..HEAD, as CI does for the push, so a sibling commit without the line is caught
# too. Exit 0 passes, 1 fails with the guard's output. Run the repo's own local check as well.
#
# Exit codes: 0 ok, 1 refused or failed, 2 bad usage.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

usage() {
  cat >&2 <<'EOF'
usage: fanout-commit.sh commit <repo-checkout> "<type: subject>" <owner/repo#N> [--reason "<text>"] [--dry-run]
       fanout-commit.sh verify <repo-checkout>
EOF
  exit 2
}

guard_for() { # <repo>: the repo's vendored guard, else this repo's
  if [ -f "$1/.github/scripts/readme-guard.sh" ]; then
    echo "$1/.github/scripts/readme-guard.sh"
  else
    echo "$root/.github/scripts/readme-guard.sh"
  fi
}

[ "$#" -ge 2 ] || usage
mode="$1"
repo="$2"
shift 2
if [ ! -d "$repo" ] || ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
  echo "fanout-commit: $repo is not a git checkout" >&2
  exit 2
fi

case "$mode" in
verify)
  [ "$#" -eq 0 ] || usage
  git -C "$repo" fetch -q origin main
  base=origin/main
  if [ -z "$(git -C "$repo" rev-list "$base..HEAD")" ]; then
    echo "fanout-commit: nothing ahead of $base in $repo"
    exit 0
  fi
  text=$(git -C "$repo" log --format=%B "$base..HEAD")
  if git -C "$repo" diff --name-only --no-renames "$base" HEAD |
    (cd "$repo" && README_GUARD_TEXT="$text" README_GUARD_BASE="$base" README_GUARD_HEAD=HEAD bash "$(guard_for "$repo")"); then
    echo "fanout-commit: README guard passes for $base..HEAD in $repo"
  else
    exit 1
  fi
  ;;
commit)
  [ "$#" -ge 2 ] || usage
  subject="$1"
  refs="$2"
  shift 2
  reason=""
  dry_run=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --reason)
      [ "$#" -ge 2 ] || usage
      reason="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    *) usage ;;
    esac
  done
  if ! [[ "$subject" =~ ^(feat|fix|chore|docs|refactor|test|ci|perf):\ [^[:space:]] ]]; then
    echo "fanout-commit: the subject must be 'type: subject' (feat, fix, chore, docs, refactor, test, ci, perf)" >&2
    exit 2
  fi
  if ! [[ "$refs" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]+$ ]]; then
    echo "fanout-commit: the issue must be written owner/repo#N, e.g. acme-org/example_conf#1723" >&2
    exit 2
  fi
  if [ -z "$(git -C "$repo" status --porcelain)" ]; then
    echo "fanout-commit: nothing to commit in $repo" >&2
    exit 1
  fi

  message="$subject"$'\n\n'"Refs $refs"
  if [ -n "$reason" ]; then
    message+=$'\n'"README: not needed because $reason"
  fi

  # Judge the staged change in a scratch index, so a refusal or a dry run leaves the real one alone.
  scratch=$(mktemp -d)
  trap 'rm -rf "$scratch"' EXIT
  git_dir=$(git -C "$repo" rev-parse --absolute-git-dir)
  if [ -f "$git_dir/index" ]; then cp "$git_dir/index" "$scratch/index"; fi
  tree=$(cd "$repo" && GIT_INDEX_FILE="$scratch/index" git add -A && GIT_INDEX_FILE="$scratch/index" git write-tree)
  paths=$(cd "$repo" && git diff-tree -r --name-only --no-renames HEAD "$tree")

  if ! (cd "$repo" && README_GUARD_TEXT="$message" README_GUARD_BASE=HEAD README_GUARD_HEAD="$tree" \
    bash "$(guard_for "$repo")" <<<"$paths"); then
    echo >&2
    echo "fanout-commit: nothing committed. Pass --reason \"<why no README change>\" or update the README in $repo." >&2
    exit 1
  fi

  if [ "$dry_run" -eq 1 ]; then
    echo "fanout-commit: dry run, nothing committed in $repo. The message would be:"
    echo
    printf '%s\n' "$message"
    exit 0
  fi
  git -C "$repo" add -A
  git -C "$repo" commit -q -F - <<<"$message"
  echo "fanout-commit: committed $(git -C "$repo" rev-parse --short HEAD) in $repo"
  ;;
*) usage ;;
esac
