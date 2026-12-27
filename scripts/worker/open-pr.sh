#!/usr/bin/env bash
# Worker PR opener (config#1883, config#1821 step 5).
#
#   bash ~/repos/agent-loop/scripts/worker/open-pr.sh --issue <owner/repo#N> --title <title> --body-file <file> [--cwd <path>]
#
# Opens a draft PR for the current branch through scripts/gh-safe-post.sh (so the body scan
# runs), refuses a title or body that carries a closing keyword for the issue, and requires
# the body to say `Refs #N`. Prints one `PR: <url>` line on stdout. The worker then links the
# thread with pull_request_create or link_pull_request.
#
# Exit status:
#   0  draft PR opened (or the existing open PR for the branch is returned)
#   1  refused: closing keyword, missing `Refs #N`, or the push or gh call failed
#   2  usage error
set -euo pipefail

usage() {
  cat <<'EOF'
usage: open-pr.sh --issue <owner/repo#N> --title <title> --body-file <file> [--cwd <path>]
EOF
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
gh_bin="${GH_BIN:-gh}"
# The receipt the tick's close check reads from the PR body (example_conf#2215).
open_pr_receipt='<!-- t3-worker-receipt: open-pr.sh -->'

issue_arg=""
title_arg=""
body_file=""
cwd_arg=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --issue)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      issue_arg="$2"
      shift 2
      ;;
    --title)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      title_arg="$2"
      shift 2
      ;;
    --body-file)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      body_file="$2"
      shift 2
      ;;
    --cwd)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      cwd_arg="$2"
      shift 2
      ;;
    *)
      echo "open-pr: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "$issue_arg" =~ ^([^/]+/[^#]+)#([0-9]+)$ ]] || { echo "open-pr: --issue must be owner/repo#N" >&2; usage >&2; exit 2; }
repo_slug="${BASH_REMATCH[1]}"
issue_number="${BASH_REMATCH[2]}"
[ -n "$title_arg" ] || { echo "open-pr: --title is required" >&2; usage >&2; exit 2; }
[ -f "$body_file" ] || { echo "open-pr: --body-file not found: $body_file" >&2; exit 2; }

repo_dir="${cwd_arg:-$PWD}"
[ -d "$repo_dir" ] || { echo "open-pr: --cwd not found: $repo_dir" >&2; exit 2; }

closing_keyword='(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+'
closing_pattern="${closing_keyword}(([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)?#[0-9]+|(\\[[^]]*\\]\\()?https?://[^[:space:])]+/issues/[0-9]+)"
if printf '%s\n' "$title_arg" | grep -qiE "$closing_pattern" || grep -qiE "$closing_pattern" "$body_file"; then
  echo "open-pr: refused: a closing keyword for an issue is in the title or body (write Refs #${issue_number})" >&2
  exit 1
fi

if ! grep -qE "Refs #${issue_number}([^0-9]|$)" "$body_file"; then
  echo "open-pr: refused: the body must contain Refs #${issue_number}" >&2
  exit 1
fi

branch="$(git -C "$repo_dir" rev-parse --abbrev-ref HEAD)"
[ "$branch" != "HEAD" ] && [ "$branch" != "main" ] || { echo "open-pr: refused: not on a feature branch (got ${branch})" >&2; exit 1; }

if ! git -C "$repo_dir" push -u origin "$branch" >/dev/null 2>&1; then
  echo "open-pr: push of ${branch} failed" >&2
  exit 1
fi

existing_url="$(cd "$repo_dir" && "$gh_bin" pr view "$branch" -R "$repo_slug" --json url,state --jq 'select(.state == "OPEN") | .url' 2>/dev/null || true)"
if [ -n "$existing_url" ]; then
  echo "PR: ${existing_url}"
  exit 0
fi

receipt_body="$(mktemp)"
trap 'rm -f "$receipt_body"' EXIT
cp "$body_file" "$receipt_body"
printf '\n%s\n' "$open_pr_receipt" >>"$receipt_body"
create_output="$(cd "$repo_dir" && bash "$script_dir/../gh-safe-post.sh" pr create --draft -R "$repo_slug" --head "$branch" --title "$title_arg" --body-file "$receipt_body")" || {
  echo "open-pr: gh pr create refused or failed" >&2
  exit 1
}
pr_url="$(grep -E '^https://' <<< "$create_output" | tail -n 1 || true)"
[ -n "$pr_url" ] || { echo "open-pr: gh pr create returned no PR URL" >&2; exit 1; }
echo "PR: ${pr_url}"
