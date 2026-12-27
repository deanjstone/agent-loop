#!/usr/bin/env bash
# Sourced merge-gate library for worker scripts (config#1881, config#1821 step 3).
#
#   source "$(dirname "${BASH_SOURCE[0]}")/merge-gate-lib.sh"
#   merge_gate_load_env
#   head_sha="$(merge_gate_check --cwd "$repo_root" -- "$pr" --rebase --delete-branch)"
#   merge_gate_verify_merged "$pr" [-R owner/repo]
#
# Reuses hooks/merge-gate.py (`check_merge_gate` / `merge_violation`) as the single
# source of truth so scripts that call `gh pr merge` enforce the exact same gate as
# the PreToolUse hook (closing the argus#104 gap where a Bash hook cannot parse a
# merge hidden inside a script).
#
# Env (optional overrides, mainly for tests):
#   MERGE_GATE_PY        path to hooks/merge-gate.py
#   MERGE_GATE_LOOP_ENV  path to hooks/gh-loop-env.sh (set to /dev/null to skip)

_merge_gate_lib_dir() {
  cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
}

_merge_gate_config_root() {
  local dir
  dir="$(_merge_gate_lib_dir)"
  cd "$dir/../.." && pwd
}

# Source hooks/gh-loop-env.sh so worker gh calls use the loop's token rather than
# the owner's, and tag calls with GH_CALLER=worker for quota accounting.
merge_gate_load_env() {
  local root env_file
  root="$(_merge_gate_config_root)"
  env_file="${MERGE_GATE_LOOP_ENV:-$root/hooks/gh-loop-env.sh}"
  export GH_CALLER="${GH_CALLER:-worker}"
  if [ "$env_file" != "/dev/null" ] && [ -r "$env_file" ]; then
    # shellcheck disable=SC1090
    source "$env_file"
  fi
}

# Run the merge gate checks (rebase-only, no --admin/--auto, PR OPEN, no conflicts,
# every check on the head SHA green) via hooks/merge-gate.py --check-merge.
#
# Usage: merge_gate_check [--cwd <dir>] -- <gh-pr-merge-args...>
# Prints headRefOid on stdout and returns 0 when allowed; prints the reason on
# stderr and returns 1 when blocked (fails closed if merge-gate.py is missing).
merge_gate_check() {
  local root gate_py cwd="$PWD"
  root="$(_merge_gate_config_root)"
  gate_py="${MERGE_GATE_PY:-$HOME/.claude/hooks/merge-gate.py}"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cwd)
        if [ "$#" -lt 2 ]; then
          echo "merge-gate: --cwd requires a directory" >&2
          return 2
        fi
        cwd="$2"
        shift 2
        ;;
      --)
        shift
        break
        ;;
      *)
        break
        ;;
    esac
  done

  if [ "$#" -eq 0 ]; then
    echo "merge-gate: merge_gate_check requires gh pr merge arguments" >&2
    return 2
  fi
  if [ ! -f "$gate_py" ]; then
    echo "merge-gate: gate script not found at $gate_py (fail closed)" >&2
    return 1
  fi

  python3 "$gate_py" --check-merge --cwd "$cwd" -- "$@"
}

# Confirm a PR's post-merge state via one `gh pr view` call.
# Fails if state != MERGED or mergedAt is empty (`CLOSED` is a failed merge).
#
# Usage: merge_gate_verify_merged [--cwd <dir>] <pr> [-R <owner/repo>]
# Prints tab-separated: number\turl\tmergedAt\tmergeCommitOid
merge_gate_verify_merged() {
  local cwd="$PWD" pr="" repo=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cwd)
        if [ "$#" -lt 2 ]; then
          echo "merge-gate: --cwd requires a directory" >&2
          return 2
        fi
        cwd="$2"
        shift 2
        ;;
      -R | --repo)
        if [ "$#" -lt 2 ]; then
          echo "merge-gate: -R requires owner/repo" >&2
          return 2
        fi
        repo="$2"
        shift 2
        ;;
      *)
        if [ -z "$pr" ]; then
          pr="$1"
        fi
        shift
        ;;
    esac
  done

  if [ -z "$pr" ]; then
    echo "merge-gate: merge_gate_verify_merged requires a PR selector" >&2
    return 2
  fi

  local gh_cmd="${GH_BIN:-gh}"
  local args=(pr view "$pr")
  [ -n "$repo" ] && args+=(-R "$repo")
  args+=(--json "number,url,state,mergedAt,mergeCommit")

  local view
  if ! view="$(cd "$cwd" && "$gh_cmd" "${args[@]}")"; then
    echo "merge-gate: could not verify merged state for PR $pr (gh pr view failed)" >&2
    return 1
  fi

  python3 -I - "$pr" "$view" <<'PY'
import json, sys

pr = sys.argv[1]
raw = sys.argv[2]
try:
    data = json.loads(raw)
except ValueError as err:
    print(f"merge-gate: unreadable post-merge PR response for {pr} ({err})", file=sys.stderr)
    sys.exit(1)

state = data.get("state") or ""
merged_at = data.get("mergedAt") or ""
number = data.get("number")
url = data.get("url") or ""
merge_commit = data.get("mergeCommit") or {}
merge_sha = merge_commit.get("oid") if isinstance(merge_commit, dict) else ""

if state != "MERGED":
    print(f"merge-gate: post-merge check failed for PR {pr}: state is {state or 'unknown'}, not MERGED", file=sys.stderr)
    sys.exit(1)
if not merged_at:
    print(f"merge-gate: post-merge check failed for PR {pr}: state is MERGED but mergedAt is empty", file=sys.stderr)
    sys.exit(1)

print(f"{number or ''}\t{url}\t{merged_at}\t{merge_sha or ''}")
PY
}
