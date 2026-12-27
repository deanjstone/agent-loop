#!/usr/bin/env bash
# Merge hold (config#2798): refuse a PR that refs an OPEN issue carrying the `hold:merge` label.
#
#   bash ~/repos/agent-loop/scripts/worker/merge-hold.sh [-R owner/repo] <PR>
#
# Reads the PR's title, body and commit messages, takes every `#N` / `owner/repo#N` ref, and reads
# each referenced item over the REST API. A ref that is an open issue carrying `hold:merge` holds
# the merge. A closed issue (the hold released) or one with no hold does not. A pull request ref is
# skipped. Any read that fails stops the merge (fail closed).
#
# Called by scripts/worker/merge.sh before the merge gate, so the worker fallback and the
# merge-on-green watch (hooks/ci-watch.py runs merge.sh) both pass through it.
#
# Exit status:
#   0  no open hold on any referenced issue
#   1  held (the holds are named on stderr), or the check could not be read
#   2  usage error
set -euo pipefail

HOLD_LABEL="hold:merge"

usage() {
  cat <<'EOF'
usage: merge-hold.sh [-R|--repo <owner/repo>] <PR>
EOF
}

pr_arg=""
repo_slug=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    -R | --repo)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      repo_slug="$2"
      shift 2
      ;;
    -*)
      echo "merge-hold: unsupported option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$pr_arg" ]; then
        echo "merge-hold: unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      pr_arg="$1"
      shift
      ;;
  esac
done

if [ -z "$pr_arg" ]; then
  echo "merge-hold: PR number or URL is required" >&2
  usage >&2
  exit 2
fi

gh_cmd="${GH_BIN:-gh}"
repo_flags=()
[ -n "$repo_slug" ] && repo_flags=(-R "$repo_slug")

if ! pr_json="$("$gh_cmd" pr view "$pr_arg" "${repo_flags[@]}" --json title,body,commits,url 2>/dev/null)"; then
  echo "merge-hold: could not read PR $pr_arg (fail closed: no merge)" >&2
  exit 1
fi

# Prints "<owner/repo> <number>" per referenced item, one per line, deduplicated.
refs_text="$(python3 -I - "$pr_json" <<'PY'
import json, re, sys

data = json.loads(sys.argv[1])
url = data.get("url") or ""
match = re.match(r"https?://[^/]+/([^/]+/[^/]+)/pull/\d+", url)
home_repo = match.group(1) if match else ""
texts = [data.get("title") or "", data.get("body") or ""]
for commit in data.get("commits") or []:
    texts.append(commit.get("messageHeadline") or "")
    texts.append(commit.get("messageBody") or "")
pattern = re.compile(r"(?:(?<![\w.-])([\w.-]+/[\w.-]+))?(?<![\w/])#(\d+)\b")
seen = []
for text in texts:
    for repo_part, number in pattern.findall(text):
        item = (repo_part or home_repo, number)
        if item[0] and item not in seen:
            seen.append(item)
for repo, number in seen:
    print(f"{repo} {number}")
PY
)"

holds=()
while read -r ref_repo ref_number; do
  [ -n "${ref_repo:-}" ] || continue
  if ! item_json="$("$gh_cmd" api "repos/$ref_repo/issues/$ref_number" 2>/dev/null)"; then
    echo "merge-hold: could not read $ref_repo#$ref_number (fail closed: no merge)" >&2
    exit 1
  fi
  verdict="$(python3 -I - "$item_json" "$HOLD_LABEL" <<'PY'
import json, sys

item = json.loads(sys.argv[1])
label = sys.argv[2]
if item.get("pull_request"):
    print("skip")
elif item.get("state") == "open" and any(entry.get("name") == label for entry in item.get("labels") or []):
    print("hold")
else:
    print("clear")
PY
)"
  if [ "$verdict" = "hold" ]; then
    holds+=("$ref_repo#$ref_number")
  fi
done <<<"$refs_text"

if [ "${#holds[@]}" -gt 0 ]; then
  for held in "${holds[@]}"; do
    echo "merge-hold: refused: $held is open with $HOLD_LABEL; the merge waits until it is closed (its Resolution releases the hold)." >&2
  done
  exit 1
fi
exit 0
