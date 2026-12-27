#!/usr/bin/env bash
# Picks a repo's T3 project from `t3_project_list` output (example_conf#1675).
#
#   t3-project-for.sh <owner/repo> [<list.json> ...]    (no file: the list is read from stdin)
#
# Matches `repositoryIdentity.canonicalKey` == `github.com/<owner>/<repo>` exactly (case-insensitive,
# as GitHub names are) and skips archived and deleted projects. It never matches on a title or a
# name prefix: the tick once took the archived `bapp_7` for `atto` that way and reported no project.
# Several files (pages of the list, or the hstb and exhosta lists) are merged. Pass the list of the
# host the slot runs on: a project id is only valid in its own T3 environment.
#
# Prints the project id on stdout. Exit 0 found; 2 usage error or unusable input (empty, not JSON,
# a page with no `projects` array, or a miss on a list whose last page still has a nextCursor):
# retry with the full list, and never read it as "no project" (config#2425); 3 no live project
# in a complete list (stderr names the key searched and any archived project that has it); 4 more
# than one live project has the key (stderr names the ids; the owner archives the extra one).
set -euo pipefail

usage() {
  echo "usage: t3-project-for.sh <owner/repo> [<list.json> ...]  (stdin when no file)" >&2
  exit 2
}

[ $# -ge 1 ] || usage
repo="$1"
shift
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
  echo "t3-project-for: repo must be owner/repo, got '${repo}'" >&2
  usage
}
key=$(printf 'github.com/%s' "$repo" | tr '[:upper:]' '[:lower:]')

input=$(mktemp)
trap 'rm -f "$input"' EXIT
if [ $# -eq 0 ]; then
  cat >"$input"
else
  for file in "$@"; do
    [ -r "$file" ] || {
      echo "t3-project-for: cannot read ${file}" >&2
      exit 2
    }
  done
  cat "$@" >"$input"
fi

# One jq run: every project of every page, then the ids that match, split by liveness.
# A page without a `projects` array is not a list, so it is an input error rather than a miss.
result=$(jq -rs --arg key "$key" '
  if length == 0 then error("no project list") else . end
  | if all(.[]; type == "object" and (.projects | type) == "array") then . else error("no projects array") end
  | (.[-1].nextCursor // null) as $more
  | [ .[] | .projects | .[] ]
  | map(select(((.repositoryIdentity.canonicalKey // "") | ascii_downcase) == $key))
  | { live: [ .[] | select(.archivedAt == null and .deletedAt == null) | .id ],
      gone: [ .[] | select(.archivedAt != null or .deletedAt != null) | .id ] }
  | "\(.live | length)|\(.live | join(","))|\(.gone | join(","))|\($more != null)"
' "$input" 2>&1) || {
  reason=$(grep -o 'no project list\|no projects array' <<<"$result" | head -n1 || true)
  case "$reason" in
    "no project list") echo "t3-project-for: no project list on the input (empty). Retry with the full t3_project_list result; this is not a missing project." >&2 ;;
    "no projects array") echo "t3-project-for: a page has no projects array. Retry with the full t3_project_list result; this is not a missing project." >&2 ;;
    *) echo "t3-project-for: the input is not t3_project_list JSON. Retry with the full t3_project_list result; this is not a missing project." >&2 ;;
  esac
  exit 2
}

IFS="|" read -r live_count live_ids gone_ids truncated <<<"$result"

case "$live_count" in
  1)
    printf '%s\n' "$live_ids"
    ;;
  0)
    if [ "$truncated" = "true" ]; then
      echo "t3-project-for: no match, but the last page still has a nextCursor, so the list is cut short. Fetch every page (raise limit) and retry; this is not a missing project." >&2
      exit 2
    fi
    msg="t3-project-for: no live T3 project has canonicalKey ${key}."
    [ -z "$gone_ids" ] || msg="${msg} Archived or deleted project(s) with that key, skipped: ${gone_ids//,/, }."
    echo "$msg The owner creates one for ${repo} on this host." >&2
    exit 3
    ;;
  *)
    echo "t3-project-for: ${live_count} live T3 projects have canonicalKey ${key}: ${live_ids//,/, }. Launch nothing; the owner archives the extra one." >&2
    exit 4
    ;;
esac
