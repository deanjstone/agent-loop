#!/usr/bin/env bash
# Worker merge wrapper (config#1881, config#1821 step 3; closes the argus#104 hole).
#
#   bash ~/repos/agent-loop/scripts/worker/merge.sh [-R owner/repo] [--cwd <path>] <PR>
#
# Runs the merge gate INSIDE the script via scripts/worker/merge-gate-lib.sh
# (which delegates to hooks/merge-gate.py: rebase-only, no --admin/--auto, PR OPEN,
# no conflicts, every check on the head SHA green), executes
# `gh pr merge <PR> --rebase --delete-branch`, confirms state == MERGED, prints one
# `Verified:` line with a markdown PR link, and appends a JSON receipt to
# $(git rev-parse --git-path t3-worker)/steps.jsonl.
#
# Exit status:
#   0  merged and confirmed MERGED
#   1  blocked by merge gate, merge failed, or post-merge state != MERGED
#   2  usage error (missing PR, unknown flag, or forbidden merge option)
set -euo pipefail

usage() {
  cat <<'EOF'
usage: merge.sh [-R|--repo <owner/repo>] [--cwd <path>] <PR>
EOF
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/worker/merge-gate-lib.sh
source "$script_dir/merge-gate-lib.sh"

pr_arg=""
repo_slug=""
cwd_arg=""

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
    --cwd)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      cwd_arg="$2"
      shift 2
      ;;
    -*)
      echo "merge: unsupported option: $1 (only rebase merges through the gate are allowed)" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$pr_arg" ]; then
        echo "merge: unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      pr_arg="$1"
      shift
      ;;
  esac
done

if [ -z "$pr_arg" ]; then
  echo "merge: PR number or URL is required" >&2
  usage >&2
  exit 2
fi

if [ -n "$cwd_arg" ]; then
  [ -d "$cwd_arg" ] || { echo "merge: cwd not found: $cwd_arg" >&2; exit 2; }
  repo_root="$(cd "$cwd_arg" && pwd)"
else
  if repo_root="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    :
  else
    repo_root="$PWD"
  fi
fi

merge_gate_load_env

write_receipt() {
  local exit_code="$1" pr_ref="$2" head_sha="$3" merge_sha="$4" stage="$5"
  local git_worker_dir receipt_file
  git_worker_dir="$(git -C "$repo_root" rev-parse --git-path t3-worker 2>/dev/null || true)"
  [ -n "$git_worker_dir" ] || return 0
  case "$git_worker_dir" in
    /*) ;;
    *) git_worker_dir="$repo_root/$git_worker_dir" ;;
  esac
  mkdir -p "$git_worker_dir" 2>/dev/null || return 0
  receipt_file="$git_worker_dir/steps.jsonl"
  python3 -I - "$receipt_file" "$pr_ref" "$head_sha" "$merge_sha" "$exit_code" "$stage" <<'PY' 2>/dev/null || true
import datetime, json, sys
path, pr_ref, sha, merge_sha, rc, stage = sys.argv[1:7]
entry = {
    "step": "merge",
    "pr": pr_ref,
    "sha": sha,
    "merge_sha": merge_sha,
    "exit": int(rc),
    "stage": stage,
    "at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
with open(path, "a", encoding="utf-8") as f:
    f.write(json.dumps(entry, separators=(",", ":")) + "\n")
PY
}

# 0. Merge-on-green hand-over enforcement (config#2601): a slot worker does not
#    merge its own PR. Only the ci-watch caller (ARGUS_MERGE_CALLER=ci-watch) or
#    the fallback wake path (ARGUS_MERGE_CALLER=fallback: no handed-over slot, or
#    the watch refused and handed the merge back to the tick) may merge.
case "${ARGUS_MERGE_CALLER:-}" in
  ci-watch | fallback) ;;
  *)
    pr_url_ref=""
    if [[ "$pr_arg" =~ ^https?:// ]]; then
      pr_url_ref="$pr_arg"
    elif [[ "$pr_arg" =~ ^[0-9]+$ ]]; then
      url_repo="$repo_slug"
      if [ -z "$url_repo" ]; then
        origin_url="$(git -C "$repo_root" remote get-url origin 2>/dev/null || true)"
        case "$origin_url" in
          git@github.com:*) url_repo="${origin_url#git@github.com:}" ;;
          https://github.com/*) url_repo="${origin_url#https://github.com/}" ;;
        esac
        url_repo="${url_repo%.git}"
      fi
      if [ -n "$url_repo" ]; then
        pr_url_ref="https://github.com/${url_repo}/pull/${pr_arg}"
      fi
    fi
    pr_ref_display="${pr_url_ref:-$pr_arg}"
    fallback_cmd="ARGUS_MERGE_CALLER=fallback bash ~/repos/agent-loop/scripts/worker/merge.sh"
    [ -n "$repo_slug" ] && fallback_cmd="$fallback_cmd -R $repo_slug"
    fallback_cmd="$fallback_cmd $pr_arg"
    write_receipt 1 "$pr_arg" "" "" "refused"
    cat >&2 <<EOF
merge: refused: a slot worker does not merge its own PR. Hand it over instead:
  slot_await_ci(issue="<owner/repo#N>", thread_id="<this thread id>", ref="${pr_ref_display}", note="PR ready, checks green", merge_on_green: true)
Then end your turn; the merge-on-green watch merges it once every check is green.
Fallback (no handed-over slot, or the watch handed the merge back to the tick):
  ${fallback_cmd}
EOF
    exit 1
    ;;
esac

repo_flags=()
[ -n "$repo_slug" ] && repo_flags=(-R "$repo_slug")

# 0b. Merge hold (config#2798): a PR that refs an open hold:merge issue does not merge, on
#     either the watch path or the fallback. merge-hold.sh names the hold on stderr.
if ! bash "$script_dir/merge-hold.sh" "${repo_flags[@]}" "$pr_arg"; then
  write_receipt 1 "$pr_arg" "" "" "hold"
  exit 1
fi

# 1. Enforce the merge gate inside the script (closes the argus#104 gap).
head_sha=""
if ! head_sha="$(merge_gate_check --cwd "$repo_root" -- "$pr_arg" "${repo_flags[@]}" --rebase --delete-branch)"; then
  write_receipt 1 "$pr_arg" "" "" "gate"
  exit 1
fi

# 2. Mark a draft PR ready (config#2288): gh pr merge refuses a draft, and a handed-over
#    slot's PR is still a draft while its checks run. Only reached once the gate above passed.
gh_cmd="${GH_BIN:-gh}"
is_draft=""
if ! is_draft="$(cd "$repo_root" && "$gh_cmd" pr view "$pr_arg" "${repo_flags[@]}" --json isDraft --jq '.isDraft' 2>/dev/null)"; then
  is_draft=""
fi
if [ "$is_draft" = "true" ]; then
  if ! (cd "$repo_root" && "$gh_cmd" pr ready "$pr_arg" "${repo_flags[@]}"); then
    write_receipt 1 "$pr_arg" "$head_sha" "" "ready"
    exit 1
  fi
fi

# 3. Execute the rebase merge.
if ! (cd "$repo_root" && "$gh_cmd" pr merge "$pr_arg" "${repo_flags[@]}" --rebase --delete-branch); then
  write_receipt 1 "$pr_arg" "$head_sha" "" "merge"
  exit 1
fi

# 4. Confirm state == MERGED (`CLOSED` is a failed merge).
verified=""
if ! verified="$(merge_gate_verify_merged --cwd "$repo_root" "$pr_arg" "${repo_flags[@]}")"; then
  write_receipt 1 "$pr_arg" "$head_sha" "" "verify"
  exit 1
fi

IFS=$'\t' read -r pr_number pr_url merged_at merge_sha <<<"$verified"
pr_ref="${pr_url:-$pr_arg}"
write_receipt 0 "$pr_ref" "$head_sha" "$merge_sha" "merged"

pr_label="PR #${pr_number:-$pr_arg}"
if [ -n "$pr_url" ]; then
  if [[ "$pr_url" =~ https?://[^/]+/([^/]+/[^/]+)/pull/([0-9]+) ]]; then
    pr_label="${BASH_REMATCH[1]}#${BASH_REMATCH[2]}"
  fi
  pr_link="[${pr_label}](${pr_url})"
else
  pr_link="$pr_label"
fi

short_head="${head_sha:0:12}"
echo "Verified: merged ${pr_link} by rebase (head=${short_head}, mergedAt=${merged_at})"
exit 0
