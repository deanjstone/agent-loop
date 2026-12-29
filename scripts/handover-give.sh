#!/usr/bin/env bash
# The mechanical half of `/aquila-handover give` (example_conf#1637): save every running slot's
# work to GitHub with no worker turn, in parallel, so the owner can shut down at once. The old give
# asked each worker, in a model turn in another thread, to commit and push; that took over a
# minute for one slot, and a shutdown cut the run off before anything else was written.
#
#   handover-give.sh < slots.json
#
# stdin: a JSON array, one object per running slot:
#   {"issue": "owner/repo#N", "worktree": "/abs/path", "slug": "optional, ignored"}
# The tick reads each slot's worktree from T3 (`t3_thread_read`, `t3_worktree_list`). The branch
# pushed is the worktree's own branch: the PR branch is the handover (example_conf#1785, map
# example_conf#1763), so there is no backup ref and no slug in a branch name.
#
# For each slot, all at once:
#   0. discover any other linked worktree in the same repo (and any sibling checkout under
#      WORKTREE_ROOT/<repo>/) that has recent or slot-matching uncommitted/unpushed work
#      (acme-org/config#1914), so work in a worktree the worker created itself is not missed;
#   1. any uncommitted change to a tracked file is committed as `chore: wip snapshot` with `Refs #N`
#      (commit hooks skipped: a slow hook must not hold up a shutdown). Untracked files go in only
#      after a gitleaks scan (scripts/public-safe.gitleaks.toml) finds nothing in them; with a
#      finding, or no gitleaks, they are left on disk, unpushed, and the slot is `failed` naming
#      their paths (never a value), so the owner is not told it is safe;
#   2. HEAD is pushed to the worktree's own branch (the PR branch): never forced, hooks skipped,
#      cut off after HANDOVER_PUSH_TIMEOUT seconds (default 40). A detached HEAD, or a worktree on
#      main, master or deploy, is `failed`: there is no PR branch to hand over. A branch with
#      nothing ahead of origin/main is not pushed (`no-work`).
#   3. After a push, an open PR for that branch is looked up with gh; with none, a draft PR is
#      opened (`Refs #N`, no closing keyword). The script links no thread, merges nothing and
#      comments on nothing. gh missing or failing leaves the slot `pushed` (the push saved the
#      work) and names the reason in `pr_error`; the tick opens the PR itself then.
#   4. After all pushes finish, re-check every worktree of every slot's repo with the same
#      blocking rule as shutdown-check.sh --only worktrees: safe_to_shut_down is never true while
#      any recent or slot-matching worktree still has uncommitted or unpushed work.
#
# stdout, one JSON object, input slots in input order followed by any discovered worktrees:
#   {"safe_to_shut_down": bool, "seconds": n, "slots": [
#     {"issue", "worktree", "status": "pushed|no-work|failed", "branch": "<PR branch>"|null,
#      "head": sha, "base": origin/main merge-base sha, "snapshot": bool, "discovered": bool,
#      "error": string|null, "pr": url|null, "pr_created": bool, "pr_error": string|null}]}
# safe_to_shut_down is true when no slot failed and every input slot has a result: a slot whose
# subshell died without writing one is counted as failed ("slot ended without a result"). Exit 0 when safe, 1 when a slot failed, 2 on bad
# input (nothing on stdout). A second run is cheap and idempotent: the tick runs it again after it
# stops the workers, and uses that run's head SHAs for the handoff comments.
#
# Flag: --no-discover (config#2154) skips step 0 and the sibling part of step 4: only the named
# worktrees are saved. A dead-worker save uses it; shutdown handover keeps discovery.
#
# Env: HANDOVER_PUSH_TIMEOUT (seconds), HANDOVER_GIT_BIN (default git; the tests wrap it),
# HANDOVER_GITLEAKS_BIN (default gitleaks), HANDOVER_GH_BIN (default gh), HANDOVER_GH_TIMEOUT
# (seconds per gh call, default 20), HANDOVER_BASE_BRANCH (the draft PR's base, default main),
# WORKTREE_ROOT (default ~/.t3/worktrees), AT_RISK_WINDOW_H (default 24).
set -euo pipefail

: "${HANDOVER_PUSH_TIMEOUT:=40}"
: "${HANDOVER_GIT_BIN:=git}"
: "${HANDOVER_GITLEAKS_BIN:=gitleaks}"
: "${HANDOVER_GH_BIN:=gh}"
: "${HANDOVER_GH_TIMEOUT:=20}"
: "${HANDOVER_BASE_BRANCH:=main}"
: "${WORKTREE_ROOT:=$HOME/.t3/worktrees}"
: "${AT_RISK_WINDOW_H:=24}"
# The shared scrub rules come from the pinned agent-guardrails tree; an empty path makes gitleaks fail, so
# the untracked files stay on disk, unpushed.
scan_config="$(bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guardrails-path.sh" scripts/public-safe.gitleaks.toml 2>/dev/null)" || scan_config=""
export GIT_TERMINAL_PROMPT=0

usage_error() {
  echo "handover-give: $1" >&2
  exit 2
}

command -v jq >/dev/null 2>&1 || usage_error "jq is not installed"

# --no-discover (acme-org/config#2154): save only the named worktrees. A dead-worker save passes
# it, so no sibling worktree of the repo is swept into the slot; the post-push sibling gate is skipped too.
no_discover=false
if [ "${1:-}" = "--no-discover" ]; then
  no_discover=true
  shift
fi
[ "$#" -eq 0 ] || usage_error "unexpected argument: $1"

input="$(cat)"
jq -e 'type == "array" and all(.[]; type == "object"
  and (.issue | type == "string" and test("^[^/#[:space:]]+/[^/#[:space:]]+#[0-9]+$"))
  and (.worktree | type == "string" and length > 0))' >/dev/null 2>&1 <<<"$input" ||
  usage_error 'stdin must be a JSON array of {"issue": "owner/repo#N", "worktree": "/abs/path", "slug"?}'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git_in() {
  local worktree="$1"
  shift
  "$HANDOVER_GIT_BIN" -C "$worktree" "$@"
}

# emit <outfile> <issue> <worktree> <status> <branch|""> <head> <base> <snapshot> <error|""> [discovered]
# A slot with untracked files it did not save (`untracked_note`, set by process_slot) is always
# `failed`, whatever else happened, so safe_to_shut_down cannot be true with work left on disk.
# The PR fields (`pr_url`, `pr_created`, `pr_error`) are read from process_slot's locals.
# Written to a temp file and moved, so a slot killed mid-write leaves no half result.
emit() {
  local status="$4" error="$9" discovered="${10:-${slot_discovered:-false}}"
  if [ -n "${untracked_note:-}" ]; then
    status=failed
    error="${error:+$error; }$untracked_note"
  fi
  jq -n -c --arg issue "$2" --arg worktree "$3" --arg status "$status" --arg branch "$5" \
    --arg head "$6" --arg base "$7" --argjson snapshot "$8" --argjson discovered "$discovered" \
    --arg error "$error" --arg pr "${pr_url:-}" --argjson pr_created "${pr_created:-false}" \
    --arg pr_error "${pr_error:-}" '{
      issue: $issue, worktree: $worktree, status: $status,
      branch: (if $branch == "" then null else $branch end),
      head: $head, base: $base, snapshot: $snapshot, discovered: $discovered,
      error: (if $error == "" then null else $error end),
      pr: (if $pr == "" then null else $pr end), pr_created: $pr_created,
      pr_error: (if $pr_error == "" then null else $pr_error end)}' >"$1.tmp"
  mv "$1.tmp" "$1"
}

canon_path() {
  (builtin cd "$1" 2>/dev/null && pwd -P)
}

repo_common_dir() {
  local wt="$1" gd
  gd="$(git_in "$wt" rev-parse --git-common-dir 2>/dev/null)" || return 1
  (builtin cd "$wt" 2>/dev/null && builtin cd "$gd" 2>/dev/null && pwd -P)
}

# wt_unpushed_count <worktree>: commits no remote ref holds and whose patch is not already on the
# remote default branch. Matches envs/wsl2/skills/hstc-power-cycle/scripts/lib.sh so handover-give
# and shutdown-check --only worktrees agree on what counts as unpushed.
wt_unpushed_count() {
  local wt="$1" base="" candidate shas cherry_plus
  shas="$(git_in "$wt" rev-list HEAD --not --remotes 2>/dev/null)" || { echo 0; return; }
  [ -n "$shas" ] || { echo 0; return; }
  base="$(git_in "$wt" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -z "$base" ]; then
    for candidate in origin/main origin/master; do
      if git_in "$wt" rev-parse -q --verify "$candidate" >/dev/null 2>&1; then
        base="$candidate"
        break
      fi
    done
  fi
  if [ -z "$base" ]; then
    grep -c . <<<"$shas" || true
    return
  fi
  cherry_plus="$(git_in "$wt" cherry "$base" HEAD 2>/dev/null | sed -n 's/^+ //p' || true)"
  [ -n "$cherry_plus" ] || { echo 0; return; }
  grep -cxFf <(printf '%s\n' "$cherry_plus") <<<"$shas" || true
}

# wt_probe_blocking <worktree> <slot_numbers_csv>: succeed and print "dirty|unpushed" when the
# worktree would block shutdown-check.sh --only worktrees (dirty or unpushed, and either recent
# within AT_RISK_WINDOW_H or matching one of the slot issue numbers).
wt_probe_blocking() {
  local wt="$1" slot_numbers="$2" status_lines dirty=0 unpushed now ctime newest mtime age window
  local slot_match=0 subjects branch
  [ -d "$wt" ] || return 1
  status_lines="$(git_in "$wt" status --short -uall 2>/dev/null | grep -Ev '^\?\? (.*/)?__pycache__/|^\?\? .*\.pyc$' || true)"
  if [ -n "$status_lines" ]; then
    dirty="$(grep -c . <<<"$status_lines" || true)"
  fi
  unpushed="$(wt_unpushed_count "$wt")"
  if [ "$dirty" -eq 0 ] && [ "$unpushed" -eq 0 ]; then
    return 1
  fi
  now="$(date +%s)"
  ctime="$(git_in "$wt" log -1 --format=%ct 2>/dev/null || echo 0)"
  newest="${ctime:-0}"
  if [ "$dirty" -gt 0 ]; then
    mtime="$(
      builtin cd "$wt" || exit 0
      sed -E 's/^...//; s/^.* -> //; s#/$##' <<<"$status_lines" | head -n 2000 | tr '\n' '\0' |
        xargs -0 -r stat -c %Y 2>/dev/null | sort -n | tail -n1
    )"
    if [ -n "$mtime" ] && [ "$mtime" -gt "$newest" ]; then
      newest="$mtime"
    fi
  fi
  age=$((now - newest))
  window=$((AT_RISK_WINDOW_H * 3600))
  if [ -n "$slot_numbers" ]; then
    subjects="$(git_in "$wt" log --format='%s %b' HEAD --not --remotes 2>/dev/null || true)"
    branch="$(git_in "$wt" symbolic-ref --short -q HEAD 2>/dev/null || true)"
    if grep -Eq "#(${slot_numbers//,/|})([^0-9]|$)" <<<"$subjects $(basename "$wt") $branch"; then
      slot_match=1
    fi
  fi
  if [ "$slot_match" -eq 1 ] || [ "$age" -lt "$window" ]; then
    printf '%s|%s\n' "$dirty" "$unpushed"
    return 0
  fi
  return 1
}

# list_repo_worktrees <sample_wt> <repo_wt_dir>: print every linked worktree of the repo (skipping
# the primary checkout whose .git is a directory) plus any checkout under WORKTREE_ROOT/<repo>/.
list_repo_worktrees() {
  local sample_wt="$1" repo_wt_dir="$2" wt d
  if [ -n "$sample_wt" ] && [ -d "$sample_wt" ]; then
    while IFS= read -r wt; do
      [ -n "$wt" ] || continue
      [ -f "$wt/.git" ] && printf '%s\n' "$wt"
    done < <(git_in "$sample_wt" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  fi
  if [ -n "$repo_wt_dir" ] && [ -d "$repo_wt_dir" ]; then
    shopt -s nullglob
    for d in "$repo_wt_dir"/*/; do
      [ -e "${d}.git" ] && printf '%s\n' "${d%/}"
    done
    shopt -u nullglob
  fi
}

# scan_untracked <worktree>: succeed only when gitleaks ran and found nothing in the untracked,
# not-ignored files. Prints the reason on failure; never a file's content.
scan_untracked() {
  local worktree="$1" dir code=0
  command -v "$HANDOVER_GITLEAKS_BIN" >/dev/null 2>&1 || {
    echo "gitleaks not found"
    return 1
  }
  dir="$(mktemp -d "$work/scan.XXXXXX")"
  git_in "$worktree" ls-files -z --others --exclude-standard |
    tar -C "$worktree" --null -T - -cf - 2>/dev/null | tar -x -C "$dir"
  "$HANDOVER_GITLEAKS_BIN" dir "$dir" --config "$scan_config" --redact=100 --no-banner \
    --log-level error --exit-code 1 >/dev/null 2>&1 || code=$?
  rm -rf "$dir"
  if [ "$code" -eq 1 ]; then
    echo "scan found a secret or personal value"
    return 1
  elif [ "$code" -ne 0 ]; then
    echo "scan failed (exit $code)"
    return 1
  fi
}

# ensure_pr <repo> <worktree> <branch> <head> <base> <number>: set process_slot's pr_url,
# pr_created and pr_error. Finds the branch's open PR, else opens a draft one. Never fails the slot.
ensure_pr() {
  local repo="$1" worktree="$2" branch="$3" head="$4" base="$5" number="$6"
  local listing subjects title body_file created
  if ! command -v "$HANDOVER_GH_BIN" >/dev/null 2>&1; then
    pr_error="gh not found"
    return
  fi
  if ! listing="$(timeout -k 2 "$HANDOVER_GH_TIMEOUT" "$HANDOVER_GH_BIN" pr list -R "$repo" \
    --head "$branch" --state open --json url,number 2>&1)"; then
    pr_error="pr list failed: $(tail -n1 <<<"$listing")"
    return
  fi
  pr_url="$(jq -r '.[0].url // ""' <<<"$listing" 2>/dev/null || true)"
  [ -z "$pr_url" ] || return 0
  subjects=""
  [ -z "$base" ] || subjects="$(git_in "$worktree" log --reverse --format=%s "$base..$head" 2>/dev/null || true)"
  title="${subjects%%$'\n'*}"
  : "${title:=chore: handover of $branch}"
  body_file="$(mktemp "$work/body.XXXXXX")"
  printf 'Refs #%s\n\nDraft PR opened by the handover so the branch has one: continue on this branch and this PR.\n' \
    "$number" >"$body_file"
  if ! created="$(timeout -k 2 "$HANDOVER_GH_TIMEOUT" "$HANDOVER_GH_BIN" pr create -R "$repo" --draft \
    --head "$branch" --base "$HANDOVER_BASE_BRANCH" --title "$title" --body-file "$body_file" 2>&1)"; then
    pr_error="pr create failed: $(tail -n1 <<<"$created")"
    return
  fi
  pr_url="$(tail -n1 <<<"$created")"
  pr_created=true
}

process_slot() {
  local outfile="$1" issue="$2" worktree="$3" slot_discovered="${4:-false}"
  local number="${issue##*#}" branch head base="" snapshot=false error
  local pr_url="" pr_created=false pr_error=""

  if [ ! -d "$worktree" ] || ! git_in "$worktree" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    emit "$outfile" "$issue" "$worktree" failed "" "" "" false "worktree not found or not a git worktree" "$slot_discovered"
    return
  fi

  branch="$(git_in "$worktree" symbolic-ref --short -q HEAD || true)"
  if [ -z "$branch" ]; then
    emit "$outfile" "$issue" "$worktree" failed "" "" "" false "worktree is on no branch (detached HEAD): no PR branch to hand over" "$slot_discovered"
    return
  fi
  case "$branch" in
    main | master | deploy)
      emit "$outfile" "$issue" "$worktree" failed "" "" "" false "refusing to push $branch: not a PR branch" "$slot_discovered"
      return
      ;;
  esac

  local untracked_note="" untracked_count scan_reason
  untracked_count="$(git_in "$worktree" ls-files --others --exclude-standard | wc -l)"
  if [ "$untracked_count" -gt 0 ]; then
    if scan_reason="$(scan_untracked "$worktree")"; then
      git_in "$worktree" add -A >/dev/null 2>&1 || true
    else
      untracked_note="$untracked_count untracked file(s) not saved ($scan_reason): $(git_in "$worktree" ls-files --others --exclude-standard | head -n5 | paste -sd, -)"
      git_in "$worktree" add -u >/dev/null 2>&1 || true
    fi
  else
    git_in "$worktree" add -u >/dev/null 2>&1 || true
  fi
  if ! git_in "$worktree" diff --cached --quiet 2>/dev/null; then
    if ! error="$(git_in "$worktree" commit -q --no-verify \
      -m "chore: wip snapshot" -m "Refs #$number" 2>&1)"; then
      emit "$outfile" "$issue" "$worktree" failed "" "" "" false "snapshot failed: $(tail -n1 <<<"$error")" "$slot_discovered"
      return
    fi
    snapshot=true
  fi

  head="$(git_in "$worktree" rev-parse HEAD)"
  base="$(git_in "$worktree" merge-base HEAD origin/main 2>/dev/null || true)"
  if [ -n "$base" ] && [ "$base" = "$head" ]; then
    emit "$outfile" "$issue" "$worktree" no-work "" "$head" "$base" "$snapshot" "" "$slot_discovered"
    return
  fi

  local code=0
  error="$(timeout -k 2 "$HANDOVER_PUSH_TIMEOUT" "$HANDOVER_GIT_BIN" -C "$worktree" push -q --no-verify \
    origin "HEAD:refs/heads/$branch" 2>&1)" || code=$?
  if [ "$code" -eq 124 ] || [ "$code" -eq 137 ]; then
    emit "$outfile" "$issue" "$worktree" failed "" "$head" "$base" "$snapshot" "push timed out after $HANDOVER_PUSH_TIMEOUT s" "$slot_discovered"
  elif [ "$code" -ne 0 ]; then
    emit "$outfile" "$issue" "$worktree" failed "" "$head" "$base" "$snapshot" "push failed: $(tail -n1 <<<"$error")" "$slot_discovered"
  else
    ensure_pr "${issue%#*}" "$worktree" "$branch" "$head" "$base" "$number"
    emit "$outfile" "$issue" "$worktree" pushed "$branch" "$head" "$base" "$snapshot" "" "$slot_discovered"
  fi
}

wt_root_real=""
if [ -d "$WORKTREE_ROOT" ]; then
  wt_root_real="$(canon_path "$WORKTREE_ROOT" || true)"
fi

declare -a run_issues=() run_worktrees=() run_discovered=() run_prefail=()
declare -A seen_worktrees=() repo_sample_wt=() repo_wt_dirs=() repo_issues_map=() repo_nums_map=()
declare -a repo_keys=()

count="$(jq 'length' <<<"$input")"
for ((index = 0; index < count; index++)); do
  issue="$(jq -r ".[$index].issue" <<<"$input")"
  worktree="$(jq -r ".[$index].worktree" <<<"$input")"
  run_issues+=("$issue")
  run_worktrees+=("$worktree")
  run_discovered+=(false)
  run_prefail+=("")

  wt_real=""
  if [ -d "$worktree" ]; then
    wt_real="$(canon_path "$worktree" || true)"
  fi
  [ -z "$wt_real" ] || seen_worktrees["$wt_real"]=1

  rkey=""
  if [ -d "$worktree" ] && rkey="$(repo_common_dir "$worktree")"; then
    if [ -z "${repo_sample_wt[$rkey]:-}" ]; then
      repo_keys+=("$rkey")
      repo_sample_wt["$rkey"]="$worktree"
      repo_issues_map["$rkey"]="$issue"
      repo_nums_map["$rkey"]="${issue##*#}"
    else
      repo_issues_map["$rkey"]="${repo_issues_map[$rkey]},$issue"
      repo_nums_map["$rkey"]="${repo_nums_map[$rkey]},${issue##*#}"
    fi
    if [ -n "$wt_root_real" ] && [ -n "$wt_real" ] && [[ "$wt_real" == "$wt_root_real"/*/* ]]; then
      rel="${wt_real#"$wt_root_real"/}"
      repo_wt_dirs["$rkey"]="$wt_root_real/${rel%%/*}"
    fi
  fi
done

# Discover any sibling worktree in each slot's repo (linked worktrees + WORKTREE_ROOT/<repo>/*)
# that has recent or slot-matching uncommitted/unpushed work.
for rkey in "${repo_keys[@]}"; do
  [ "$no_discover" = false ] || break
  IFS=',' read -ra r_issues <<<"${repo_issues_map[$rkey]}"
  r_nums="${repo_nums_map[$rkey]}"
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    cand_real="$(canon_path "$cand" || true)"
    [ -n "$cand_real" ] || continue
    [ -z "${seen_worktrees[$cand_real]:-}" ] || continue
    seen_worktrees["$cand_real"]=1

    if ! wt_probe_blocking "$cand" "$r_nums" >/dev/null; then
      continue
    fi

    matched_issue=""
    if [ "${#r_issues[@]}" -eq 1 ]; then
      matched_issue="${r_issues[0]}"
    else
      cand_subjects="$(git_in "$cand" log --format='%s %b' HEAD --not --remotes 2>/dev/null || true)"
      cand_branch="$(git_in "$cand" symbolic-ref --short -q HEAD 2>/dev/null || true)"
      cand_base="$(basename "$cand")"
      matches=()
      for r_issue in "${r_issues[@]}"; do
        r_num="${r_issue##*#}"
        if grep -Eq "#${r_num}([^0-9]|$)" <<<"$cand_subjects" ||
          grep -Eq "(^|[^0-9])${r_num}([^0-9]|$)" <<<"$cand_base $cand_branch"; then
          matches+=("$r_issue")
        fi
      done
      if [ "${#matches[@]}" -eq 1 ]; then
        matched_issue="${matches[0]}"
      fi
    fi

    if [ -n "$matched_issue" ]; then
      run_issues+=("$matched_issue")
      run_worktrees+=("$cand")
      run_discovered+=(true)
      run_prefail+=("")
    else
      run_issues+=("${r_issues[0]%#*}")
      run_worktrees+=("$cand")
      run_discovered+=(true)
      run_prefail+=("discovered worktree with unpushed or uncommitted work could not be matched to one slot (${repo_issues_map[$rkey]}): $cand")
    fi
  done < <(list_repo_worktrees "${repo_sample_wt[$rkey]}" "${repo_wt_dirs[$rkey]:-}")
done

total="${#run_issues[@]}"
for ((index = 0; index < total; index++)); do
  outfile="$work/$(printf '%04d' "$index").json"
  if [ -n "${run_prefail[$index]}" ]; then
    emit "$outfile" "${run_issues[$index]}" "${run_worktrees[$index]}" failed "" "" "" false "${run_prefail[$index]}" "${run_discovered[$index]}"
  else
    process_slot "$outfile" "${run_issues[$index]}" "${run_worktrees[$index]}" "${run_discovered[$index]}" &
  fi
done
wait

# Every slot must have a valid result. A slot subshell that died (a failed command under
# set -e, a kill) writes none: that slot is counted as failed, never dropped.
for ((index = 0; index < total; index++)); do
  result="$work/$(printf '%04d' "$index").json"
  if ! jq -e 'type == "object" and (.status | type == "string")' >/dev/null 2>&1 <"$result"; then
    emit "$result" "${run_issues[$index]}" "${run_worktrees[$index]}" \
      failed "" "" "" false "slot ended without a result" "${run_discovered[$index]}"
  fi
done

# Post-push safety gate: re-check every worktree of every slot's repo with the same blocking
# rule as shutdown-check.sh --only worktrees. safe_to_shut_down can never be true while any
# recent or slot-matching worktree still has uncommitted or unpushed work.
declare -A failed_worktrees=() post_checked=()
for ((index = 0; index < total; index++)); do
  result="$work/$(printf '%04d' "$index").json"
  if [ "$(jq -r '.status' <"$result")" = failed ]; then
    fw="$(jq -r '.worktree' <"$result")"
    fw_real="$(canon_path "$fw" 2>/dev/null || printf '%s' "$fw")"
    failed_worktrees["$fw_real"]=1
  fi
done

for rkey in "${repo_keys[@]}"; do
  [ "$no_discover" = false ] || break
  IFS=',' read -ra r_issues <<<"${repo_issues_map[$rkey]}"
  r_nums="${repo_nums_map[$rkey]}"
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    cand_real="$(canon_path "$cand" || true)"
    [ -n "$cand_real" ] || continue
    [ -z "${post_checked[$cand_real]:-}" ] || continue
    post_checked["$cand_real"]=1
    [ -z "${failed_worktrees[$cand_real]:-}" ] || continue
    if probe="$(wt_probe_blocking "$cand" "$r_nums")"; then
      p_dirty="${probe%%|*}"
      p_unpushed="${probe#*|}"
      outfile="$work/$(printf '%04d' "$total").json"
      emit "$outfile" "${r_issues[0]}" "$cand" failed "" "" "" false \
        "worktree still has uncommitted or unpushed work after handover (${p_dirty} uncommitted, ${p_unpushed} unpushed)" true
      total=$((total + 1))
    fi
  done < <(list_repo_worktrees "${repo_sample_wt[$rkey]}" "${repo_wt_dirs[$rkey]:-}")
done

if [ "$total" -eq 0 ]; then
  slots='[]'
else
  slots="$(jq -s -c '.' "$work"/[0-9][0-9][0-9][0-9].json)"
fi

jq -n --argjson slots "$slots" --argjson seconds "$SECONDS" '{
  safe_to_shut_down: ($slots | all(.[]; .status != "failed")),
  seconds: $seconds,
  slots: $slots}'

jq -e 'all(.[]; .status != "failed")' >/dev/null <<<"$slots"
