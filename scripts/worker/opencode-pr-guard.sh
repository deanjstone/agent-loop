#!/usr/bin/env bash
# Pre-merge guard for an opencode slot (config#2291 step 5). Run by hooks/ci-watch.py before merge-on-green,
# so a PR from a slot that ran on opencode merges only with a real change and real test output.
#
#   bash scripts/worker/opencode-pr-guard.sh <PR URL> <owner/repo#N>
#
# Passes (exit 0) when the PR has a non-empty diff (changed files, and additions or deletions) and test output:
# a pass-count line such as `14 passed` in the PR body or in any comment on the issue (the Resolution).
# Refuses (exit 1) with one reason line on stderr. Exit 2 is a usage error. Reads only: gh pr view, gh issue view.
set -euo pipefail

usage() {
  echo "usage: opencode-pr-guard.sh <PR URL> <owner/repo#N>" >&2
}

if [ "$#" -ne 2 ]; then
  usage
  exit 2
fi

pr_url="$1"
issue_ref="$2"
gh_cmd="${GH_BIN:-gh}"

if [[ ! "$issue_ref" =~ ^([^#]+)#([0-9]+)$ ]]; then
  echo "opencode-pr-guard: issue must be owner/repo#N, got: $issue_ref" >&2
  usage
  exit 2
fi
issue_repo="${BASH_REMATCH[1]}"
issue_number="${BASH_REMATCH[2]}"

pr_json="$("$gh_cmd" pr view "$pr_url" --json additions,deletions,changedFiles,body)"
issue_json="$("$gh_cmd" issue view "$issue_number" -R "$issue_repo" --json comments)"

# The verdict is one line: `ok`, or `refuse: <reason>`.
trusted_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hooks/trusted-issue-authors.json"
verdict="$(python3 -I - "$pr_json" "$issue_json" "$trusted_file" <<'PY'
import json
import re
import sys

pr = json.loads(sys.argv[1])
issue = json.loads(sys.argv[2])
with open(sys.argv[3], encoding="utf-8") as handle:
    trusted = {login.lower() for login in json.load(handle)["trusted_authors"]}
test_output = re.compile(r"\b\d+ (tests? )?passed\b", re.IGNORECASE)

changed_lines = int(pr.get("additions") or 0) + int(pr.get("deletions") or 0)
changed_files = int(pr.get("changedFiles") or 0)
if changed_files == 0 or changed_lines == 0:
    print("refuse: empty diff (no changed files or no changed lines on the PR)")
    raise SystemExit(0)

evidence = [pr.get("body") or ""] + [
    c.get("body") or "" for c in issue.get("comments") or []
    if str((c.get("author") or {}).get("login") or "").lower() in trusted
]
if not any(test_output.search(text) for text in evidence):
    print("refuse: no test output (a `N passed` line) in the PR body or the issue")
    raise SystemExit(0)

print("ok")
PY
)"

if [ "$verdict" = "ok" ]; then
  echo "opencode-pr-guard: ok ($pr_url)"
  exit 0
fi
echo "opencode-pr-guard: ${verdict#refuse: }" >&2
exit 1
