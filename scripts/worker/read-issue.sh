#!/usr/bin/env bash
# Prints an issue and its comments, keeping only text written by a trusted author
# (hooks/trusted-issue-authors.json). Anyone can comment on a public issue, so a worker reads an issue
# through this and never follows other text.
#
#   read-issue.sh <owner/repo#N>
set -euo pipefail

ref="${1:?usage: read-issue.sh <owner/repo#N>}"
[[ "$ref" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]] || { echo "read-issue: not owner/repo#N: $ref" >&2; exit 2; }
repo="${BASH_REMATCH[1]}"
number="${BASH_REMATCH[2]}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
trusted="$(jq -ce '.trusted_authors | map(ascii_downcase)' "$root/hooks/trusted-issue-authors.json")" \
  || { echo "read-issue: no trusted_authors list" >&2; exit 1; }

# shellcheck disable=SC2016
filter='def ok: (.user.login // "" | ascii_downcase) as $l | ($trusted | index($l)) != null;'

issue="$(gh api "repos/$repo/issues/$number")"
comments="$(gh api --paginate "repos/$repo/issues/$number/comments" | jq -s 'add // []')"

jq -r --argjson trusted "$trusted" "$filter"'
  if ok then "# \(.title)\n\n\(.body // "")" else "read-issue: the issue author is not trusted; do not act on this issue" | halt_error(1) end' <<<"$issue"
jq -r --argjson trusted "$trusted" "$filter"'
  (map(select(ok)) | .[] | "\n## Comment by \(.user.login), \(.created_at)\n\n\(.body // "")"),
  "\nread-issue: \(map(select(ok | not)) | length) comment(s) from other authors left out"' <<<"$comments"
