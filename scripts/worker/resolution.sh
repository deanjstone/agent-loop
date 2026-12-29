#!/usr/bin/env bash
# Worker Resolution poster (config#1883, config#1821 step 5).
#
#   bash ~/repos/agent-loop/scripts/worker/resolution.sh --issue <owner/repo#N> --body-file <file>
#
# Checks the Resolution body has the owner-first shape, in order: a first line, an optional
# `## Owner steps`, `## What now works`, then `## Resolution evidence` last. Refuses a closing
# keyword for the issue. Posts it as an issue comment through scripts/gh-safe-post.sh, then runs
# `verify-claim.sh resolution` on the issue and fails if that does not pass.
#
# Exit status:
#   0  posted and verify-claim passed
#   1  refused by a shape or keyword check, post failed, or verify-claim failed
#   2  usage error
set -euo pipefail

usage() {
  cat <<'EOF'
usage: resolution.sh --issue <owner/repo#N> --body-file <file>
EOF
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
verify_bin="${VERIFY_CLAIM_BIN:-$HOME/.claude/hooks/verify-claim.sh}"

issue_arg=""
body_file=""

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
    --body-file)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      body_file="$2"
      shift 2
      ;;
    *)
      echo "resolution: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "$issue_arg" =~ ^([^/]+/[^#]+)#([0-9]+)$ ]] || { echo "resolution: --issue must be owner/repo#N" >&2; usage >&2; exit 2; }
repo_slug="${BASH_REMATCH[1]}"
issue_number="${BASH_REMATCH[2]}"
[ -f "$body_file" ] || { echo "resolution: --body-file not found: $body_file" >&2; exit 2; }

first_line="$(head -n 1 "$body_file")"
[ -n "$first_line" ] || { echo "resolution: refused: the first line is empty (owner's next action, or 'Nothing for you to do.')" >&2; exit 1; }

headings="$(grep -n '^## ' "$body_file" || true)"
last_heading="$(printf '%s\n' "$headings" | tail -n 1)"
case "$last_heading" in
  *"## Resolution evidence") ;;
  *) echo "resolution: refused: '## Resolution evidence' must be the last section" >&2; exit 1 ;;
esac
grep -q '^## What now works$' "$body_file" || { echo "resolution: refused: missing '## What now works'" >&2; exit 1; }

what_line="$(grep -n '^## What now works$' "$body_file" | cut -d: -f1)"
evidence_line="$(grep -n '^## Resolution evidence$' "$body_file" | cut -d: -f1)"
[ "$what_line" -lt "$evidence_line" ] || { echo "resolution: refused: sections out of order" >&2; exit 1; }
if grep -q '^## Owner steps$' "$body_file"; then
  owner_steps_line="$(grep -n '^## Owner steps$' "$body_file" | cut -d: -f1)"
  [ "$owner_steps_line" -lt "$what_line" ] || { echo "resolution: refused: '## Owner steps' must come before '## What now works'" >&2; exit 1; }
fi

if grep -q '^## Owner steps$' "$body_file"; then
  owner_steps_block="$(awk '/^## Owner steps$/{on=1;next} /^## /{on=0} on' "$body_file")"
  if printf '%s\n' "$owner_steps_block" | grep -E 'install-(wsl2|homelab)\.sh' | grep -qv 'break-glass'; then
    echo "resolution: refused: an owner step re-runs the installer (install-wsl2.sh or install-homelab.sh); the deploy workflow already runs it on every deploy push (config#2353). Raise a break-glass item with its reason instead, or drop the step" >&2
    exit 1
  fi
fi

closing_pattern='(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)?#[0-9]+'
if grep -qiE "$closing_pattern" "$body_file"; then
  echo "resolution: refused: a closing keyword is in the body; the orchestrator closes the issue" >&2
  exit 1
fi

main_claim_pattern='(on|to|into)[[:space:]]+`?main`?([^[:alnum:]_-]|$)'
if grep -qiE "$main_claim_pattern" "$body_file"; then
  pr_urls="$(grep -oE 'https://github\.com/[^[:space:])]+/pull/[0-9]+' "$body_file" | sort -u || true)"
  [ -n "$pr_urls" ] || { echo "resolution: refused: the body says a change is on main but has no PR linked; name the merged PR (MERGED) or drop the claim" >&2; exit 1; }
  while IFS= read -r pr_url; do
    pr_state="$("${GH_BIN:-gh}" pr view "$pr_url" --json state --jq .state 2>/dev/null || true)"
    if [ "$pr_state" != "MERGED" ]; then
      echo "resolution: refused: the body says a change is on main, but ${pr_url} is ${pr_state:-unreadable}, not MERGED; say the PR is open or wait for the merge" >&2
      exit 1
    fi
  done <<<"$pr_urls"
fi

receipt_body="$(mktemp)"
trap 'rm -f "$receipt_body"' EXIT
cp "$body_file" "$receipt_body"
printf '\n%s\n' '<!-- t3-worker-receipt: resolution.sh -->' >>"$receipt_body"
if ! bash "$script_dir/../gh-safe-post.sh" issue comment "$issue_number" -R "$repo_slug" --body-file "$receipt_body" >/dev/null; then
  echo "resolution: post failed or refused by the body scan" >&2
  exit 1
fi

if [ ! -x "$verify_bin" ]; then
  echo "resolution: posted, but verify-claim.sh not found at ${verify_bin}" >&2
  exit 1
fi
if ! "$verify_bin" resolution "${repo_slug}#${issue_number}"; then
  echo "resolution: posted, but verify-claim resolution failed" >&2
  exit 1
fi
echo "Resolution: posted on ${repo_slug}#${issue_number}"
