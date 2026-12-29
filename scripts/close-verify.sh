#!/usr/bin/env bash
# The close checks of the orchestrator charter's "Verifying a close" as one call
# (example_conf#1557), so a slot close is not 8 hand-run commands.
#
#   close-verify.sh <owner/repo#N> --pr <N>                       [--post --settle <thread-id> | --no-settle]
#   close-verify.sh <owner/repo#N> --sha <head> [--base <sha>]    [--post --settle <thread-id> | --no-settle]
#
# <owner/repo#N> is the slot issue. --pr is the PR flow: `verify-claim.sh merged`,
# `resolution`, then `pushed` on the PR's merge SHA. --sha is the trunk flow: `pushed`
# on the landed head, `resolution`, and with --base (the SHA before the worker's first
# commit, as its Resolution states it) a check that nothing on main reverts any commit
# of <base>..<head>. Every check runs and every failure is named.
#
# Prints the `Verified:` line on stdout (one line, GitHub links as markdown links) and
# exits 0 when every check holds. A failed check prints `close-verify: FAILED <check>:
# <why>` on stderr and exits 1; exit 2 is a usage error. Per-check progress goes to stderr.
#
# With --post it then comments that line on the issue, closes the issue (a separate
# call), runs `verify-claim.sh closed` and, last, stops and settles the worker's thread with
# scripts/t3-settle-thread.sh (example_conf#1687: a close that left the settle to the model
# left 12 finished workers' threads in the owner's list). --post must say what to do with
# the thread, so it cannot be forgotten: `--settle <thread-id>` (the slot's worker thread, and
# a thread an earlier worker of the issue died in is a second call of that script by hand) or
# `--no-settle` (no thread to settle). Both need --post. A settle that fails after the close
# prints `close-verify: FAILED settle: ...` and exits 3: the issue is closed and the Verified
# line is printed, only the thread is left, and tick-read.sh's `unsettled_workers` lists it
# for the next sweep. Without --post nothing is written to GitHub or T3.
# It makes no loop-state call: the caller still passes the line to its slot-close tool.
#
# With --post and --settle the comment gets a second line, the slot's `Usage:` line from
# scripts/slot-usage.py (provider, model, tokens, elapsed; example_conf#2099). It is display only:
# when it cannot be read the comment says `Usage: unavailable (<reason>)` and the close goes on.
#
# Env: GH_BIN (default gh), VERIFY_CLAIM_BIN (default hooks/verify-claim.sh beside this
#      script), T3_SETTLE_BIN (default t3-settle-thread.sh beside this script), SLOT_USAGE_BIN
#      (default slot-usage.py beside this script).
set -uo pipefail
# The loop's own gh calls use its second token when there is one (example_conf#1698).
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-loop-env.sh"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
GH_BIN="${GH_BIN:-gh}"
VERIFY_CLAIM_BIN="${VERIFY_CLAIM_BIN:-$HOME/.claude/hooks/verify-claim.sh}"
T3_SETTLE_BIN="${T3_SETTLE_BIN:-$root/scripts/t3-settle-thread.sh}"
SLOT_USAGE_BIN="${SLOT_USAGE_BIN:-$root/scripts/slot-usage.py}"

usage() {
  sed -n 's/^#   close-verify.sh/usage: close-verify.sh/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

bad_usage() {
  echo "close-verify: $*" >&2
  usage
}

TARGET="${1:-}"
[ $# -ge 1 ] || usage
shift
[[ "$TARGET" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$ ]] \
  || bad_usage "target must be owner/repo#N, got '${TARGET}'"
SLUG="${BASH_REMATCH[1]}"
ISSUE_NUMBER="${BASH_REMATCH[2]}"

PR_NUMBER="" HEAD_ARG="" BASE_ARG="" POST=0 SETTLE_THREAD="" NO_SETTLE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --pr)
      [[ "${2:-}" =~ ^#?([0-9]+)$ ]] || bad_usage "--pr needs a PR number"
      PR_NUMBER="${BASH_REMATCH[1]}"
      shift 2
      ;;
    --sha)
      [[ "${2:-}" =~ ^[0-9a-fA-F]{7,40}$ ]] || bad_usage "--sha needs a 7 to 40 character hex SHA"
      HEAD_ARG=$(tr 'A-F' 'a-f' <<<"$2")
      shift 2
      ;;
    --base)
      [[ "${2:-}" =~ ^[0-9a-fA-F]{7,40}$ ]] || bad_usage "--base needs a 7 to 40 character hex SHA"
      BASE_ARG=$(tr 'A-F' 'a-f' <<<"$2")
      shift 2
      ;;
    --post)
      POST=1
      shift
      ;;
    --settle)
      [[ "${2:-}" =~ ^[A-Za-z0-9][A-Za-z0-9:%._-]*$ ]] || bad_usage "--settle needs a thread id"
      SETTLE_THREAD="$2"
      shift 2
      ;;
    --no-settle)
      NO_SETTLE=1
      shift
      ;;
    *) bad_usage "unknown argument '$1'" ;;
  esac
done
{ [ -n "$PR_NUMBER" ] || [ -n "$HEAD_ARG" ]; } || bad_usage "give --pr <N> or --sha <head>"
{ [ -z "$PR_NUMBER" ] || [ -z "$HEAD_ARG" ]; } || bad_usage "--pr and --sha are two flows: give one"
{ [ -z "$BASE_ARG" ] || [ -n "$HEAD_ARG" ]; } || bad_usage "--base goes with --sha"
{ [ -z "$SETTLE_THREAD" ] || [ "$NO_SETTLE" -eq 0 ]; } || bad_usage "--settle and --no-settle are two answers: give one"
{ [ "$POST" -eq 1 ] || { [ -z "$SETTLE_THREAD" ] && [ "$NO_SETTLE" -eq 0 ]; }; } || bad_usage "--settle and --no-settle go with --post"
{ [ "$POST" -eq 0 ] || [ -n "$SETTLE_THREAD" ] || [ "$NO_SETTLE" -eq 1 ]; } || bad_usage "--post needs --settle <thread-id> or --no-settle: a close that forgets the worker's thread leaves it in the owner's list"

FAILURES=()
fail_check() {
  FAILURES+=("$1: $2")
  echo "close-verify: FAILED $1: $2" >&2
}

# The message of a verify-claim line, without its ✅ or ❌.
strip_mark() {
  sed -E 's/^(✅|❌) //' <<<"$1"
}

# Runs one verify-claim check, leaving its exit status in CLAIM_RC and its one-line
# message in CLAIM_MESSAGE. Records nothing.
run_claim() {
  local output
  output=$("$VERIFY_CLAIM_BIN" "$@" 2>&1)
  CLAIM_RC=$?
  output=$(tail -n 1 <<<"$output")
  CLAIM_MESSAGE=$(strip_mark "$output")
  [ -n "$CLAIM_MESSAGE" ] || CLAIM_MESSAGE="verify-claim exited ${CLAIM_RC} with no output"
  return "$CLAIM_RC"
}

# run_claim, then records a failure under <label> or prints the progress line.
check_claim() {
  local label="$1"
  shift
  if run_claim "$@"; then
    echo "✅ ${label}: ${CLAIM_MESSAGE}" >&2
    return 0
  fi
  fail_check "$label" "$CLAIM_MESSAGE"
  return 1
}

# True when a `pushed` failure message lists only skipped runs: main skips the push of a
# PR's squash-merge by design, and the charter then allows a tree check.
only_skipped_runs() {
  local list="${1#*run(s) not green: }" item
  [ "$list" != "$1" ] || return 1
  while IFS= read -r item; do
    [[ "$item" == *"(skipped)" ]] || return 1
  done < <(printf '%s\n' "${list//, /$'\n'}")
  return 0
}

# Prints the full SHA of a 7 to 40 character one, or nothing when GitHub cannot say.
full_sha() {
  local sha="$1"
  if [ "${#sha}" -eq 40 ]; then
    echo "$sha"
    return 0
  fi
  "$GH_BIN" api "repos/${SLUG}/commits/${sha}" 2>/dev/null | jq -r '.sha // empty' 2>/dev/null
}

# The commits a compare lists, but only when it listed all of them: a cut-off list
# cannot rule a revert out. Prints the JSON, or fails with the reason on stderr.
read_compare() {
  local json total returned
  json=$("$GH_BIN" api "repos/${SLUG}/compare/$1...$2" 2>/dev/null) || {
    echo "could not read the compare $1...$2 in ${SLUG}" >&2
    return 1
  }
  jq -e 'type == "object" and (.commits | type == "array")' >/dev/null 2>&1 <<<"$json" || {
    echo "could not read the compare $1...$2 in ${SLUG}" >&2
    return 1
  }
  total=$(jq -r '.total_commits // .ahead_by // 0' <<<"$json")
  returned=$(jq -r '.commits | length' <<<"$json")
  [ "$returned" -ge "$total" ] || {
    echo "could not read all ${total} commits of $1...$2 (the API returned ${returned}), so a revert can't be ruled out" >&2
    return 1
  }
  echo "$json"
}

# Nothing on main says `This reverts commit <sha>` for a commit of base..head.
# Sets RANGE_MESSAGE; returns 1 with the reason in RANGE_MESSAGE on failure.
check_range() {
  local base="$1" head="$2" range_json main_json range_shas count reverting reason
  if ! range_json=$(read_compare "$base" "$head" 2>&1); then
    RANGE_MESSAGE="$range_json"
    return 1
  fi
  if ! main_json=$(read_compare "$base" main 2>&1); then
    RANGE_MESSAGE="$main_json"
    return 1
  fi
  range_shas=$(jq -c '[.commits[].sha | ascii_downcase]' <<<"$range_json")
  count=$(jq 'length' <<<"$range_shas")
  reverting=$(jq -r --argjson range "$range_shas" '[.commits[]
    | . as $c
    | [($c.commit.message // "") | scan("This reverts commit ([0-9a-fA-F]{7,40})") | .[0] | ascii_downcase] as $reverted
    | select($reverted | any(. as $r | $range | any(startswith($r))))
    | "\($c.sha[0:12]) reverts \($reverted | map(. as $r | $range | map(select(startswith($r))) | first // empty | .[0:12]) | join(", "))"]
    | first // empty' <<<"$main_json")
  if [ -n "$reverting" ]; then
    reason="main has a revert inside ${base:0:12}..${head:0:12}: ${reverting}"
    RANGE_MESSAGE="$reason"
    return 1
  fi
  RANGE_MESSAGE="range ${base:0:12}..${head:0:12}: ${count} commit(s), no revert on main"
  return 0
}

# Prints "[name](url)" for each push run of the SHA that succeeded.
run_links() {
  local sha="$1" runs_json
  runs_json=$("$GH_BIN" api "repos/${SLUG}/actions/runs?head_sha=${sha}&event=push&per_page=100" 2>/dev/null) || return 1
  jq -e '.workflow_runs | type == "array"' >/dev/null 2>&1 <<<"$runs_json" || return 1
  jq -r '[.workflow_runs[] | select(.conclusion == "success") | "[\(.name)](\(.html_url))"] | join(", ")' <<<"$runs_json"
}

commit_link() {
  echo "[${1:0:12}](https://github.com/${SLUG}/commit/${1})"
}

# Main CI on the merge SHA was skipped on every run by design (main skips a PR's
# squash-merge push): the charter's tree check. Passes when the merge tree equals the PR
# head tree and nothing reverts the merge commit. Sets TREE_MESSAGE; returns 1 on failure.
tree_check() {
  local merge="$1" pr_head="$2" merge_json head_json merge_tree head_tree parent
  merge_json=$("$GH_BIN" api "repos/${SLUG}/commits/${merge}" 2>/dev/null)
  head_json=$("$GH_BIN" api "repos/${SLUG}/commits/${pr_head}" 2>/dev/null)
  merge_tree=$(jq -r '.commit.tree.sha // empty' <<<"$merge_json" 2>/dev/null)
  head_tree=$(jq -r '.commit.tree.sha // empty' <<<"$head_json" 2>/dev/null)
  if [ -z "$merge_tree" ] || [ -z "$head_tree" ]; then
    TREE_MESSAGE="every push run was skipped, and the merge tree or the PR head tree could not be read"
    return 1
  fi
  if [ "$merge_tree" != "$head_tree" ]; then
    TREE_MESSAGE="every push run was skipped, and the merge tree ${merge_tree} differs from the PR head tree ${head_tree}: re-run the tests on the merge SHA in a clean detached worktree"
    return 1
  fi
  parent=$(jq -r '.parents[0].sha // empty' <<<"$merge_json" 2>/dev/null)
  if [ -z "$parent" ]; then
    TREE_MESSAGE="every push run was skipped, and the merge commit's parent could not be read to rule out a revert"
    return 1
  fi
  if ! check_range "$parent" "$merge"; then
    TREE_MESSAGE="every push run was skipped, and ${RANGE_MESSAGE}"
    return 1
  fi
  TREE_MESSAGE="every push run was skipped by design: merge tree ${merge_tree} equals the PR head tree, no revert on main"
  return 0
}

# The worker scripts leave a receipt in the GitHub text they post (example_conf#2215): open-pr.sh
# in the PR body, resolution.sh in the Resolution comment. A PR close without both is refused,
# so the tick reports it instead of closing it. Trunk closes have no PR and are not checked.
RECEIPT_OPEN_PR='<!-- t3-worker-receipt: open-pr.sh -->'
RECEIPT_RESOLUTION='<!-- t3-worker-receipt: resolution.sh -->'
check_receipts() {
  local pr="$1" pr_body comments missing=() labels
  # A research child is not a slot worker: its brief does not run the worker scripts, and the
  # owner's research verdict gate (step-details.md, config#2602) is its close check. Exempt by
  # its wayfinder:research label (config#2789).
  labels=$("$GH_BIN" issue view "$ISSUE_NUMBER" --repo "$SLUG" --json labels --jq '.labels[].name' 2>/dev/null) || {
    fail_check receipts "could not read the labels of ${TARGET}"
    return 1
  }
  if grep -qFx -- "wayfinder:research" <<<"$labels"; then
    echo "✅ receipts: not required for a wayfinder:research child" >&2
    return 0
  fi
  pr_body=$("$GH_BIN" pr view "$pr" --repo "$SLUG" --json body --jq .body 2>/dev/null) || {
    fail_check receipts "could not read the body of PR ${pr}"
    return 1
  }
  # Only a trusted author's comment can carry a receipt (audit, agent-loop).
  local trusted_logins
  trusted_logins=$(jq -c '[.trusted_authors[] | ascii_downcase]' "$root/hooks/trusted-issue-authors.json" 2>/dev/null) || {
    fail_check receipts "could not read hooks/trusted-issue-authors.json"
    return 1
  }
  comments=$("$GH_BIN" api "repos/${SLUG}/issues/${ISSUE_NUMBER}/comments?per_page=100" --jq "[.[] | select((.user.login // \"\" | ascii_downcase) as \$login | ${trusted_logins} | index(\$login)) | .body] | join(\"\\n\")" 2>/dev/null) || {
    fail_check receipts "could not read the comments of ${TARGET}"
    return 1
  }
  grep -qF -- "$RECEIPT_OPEN_PR" <<<"$pr_body" || missing+=("open-pr.sh (no receipt in the body of PR ${pr})")
  grep -qF -- "$RECEIPT_RESOLUTION" <<<"$comments" || missing+=("resolution.sh (no receipt on the Resolution of ${TARGET})")
  if [ "${#missing[@]}" -gt 0 ]; then
    fail_check receipts "not run through the worker script(s): $(IFS=', '; echo "${missing[*]}")"
    return 1
  fi
  echo "✅ receipts: open-pr.sh and resolution.sh receipts present" >&2
}

EVIDENCE=()
ISSUE_LINK="[${SLUG}#${ISSUE_NUMBER}](https://github.com/${SLUG}/issues/${ISSUE_NUMBER})"
LANDED_SHA=""

if [ -n "$PR_NUMBER" ]; then
  if check_claim merged merged "${SLUG}#${PR_NUMBER}"; then
    pr_json=$("$GH_BIN" pr view "$PR_NUMBER" --repo "$SLUG" --json url,mergeCommit,headRefOid 2>/dev/null)
    pr_url=$(jq -r '.url // empty' <<<"$pr_json" 2>/dev/null)
    pr_head=$(jq -r '.headRefOid // empty' <<<"$pr_json" 2>/dev/null)
    merge_sha=$(jq -r '.mergeCommit.oid // empty' <<<"$pr_json" 2>/dev/null)
    EVIDENCE+=("PR [${SLUG}#${PR_NUMBER}](${pr_url:-https://github.com/${SLUG}/pull/${PR_NUMBER}}) ${CLAIM_MESSAGE}")
    merged_log="${CI_WATCH_MERGED_LOG:-$HOME/.argus/loop-wake/ci-watch.merged}"
    if [ -n "$pr_url" ] && [ -f "$merged_log" ] && grep -Fxq -- "$pr_url" "$merged_log"; then
      EVIDENCE+=("merged by script (merge-on-green, ci-watch)")
    fi
    if [[ "$merge_sha" =~ ^[0-9a-f]{40}$ ]]; then
      LANDED_SHA="$merge_sha"
    else
      fail_check merged "PR ${PR_NUMBER} reports no merge commit"
    fi
  fi
  check_claim resolution resolution "$TARGET" && EVIDENCE+=("$CLAIM_MESSAGE")
  check_receipts "$PR_NUMBER"
  if [ -n "$LANDED_SHA" ]; then
    if run_claim pushed "${SLUG}@${LANDED_SHA}"; then
      echo "✅ pushed: ${CLAIM_MESSAGE}" >&2
      EVIDENCE+=("merge commit $(commit_link "$LANDED_SHA"): ${CLAIM_MESSAGE}")
    elif only_skipped_runs "$CLAIM_MESSAGE"; then
      if tree_check "$LANDED_SHA" "$pr_head"; then
        echo "✅ pushed: ${TREE_MESSAGE}" >&2
        EVIDENCE+=("merge commit $(commit_link "$LANDED_SHA"): ${TREE_MESSAGE}")
      else
        fail_check pushed "$TREE_MESSAGE"
      fi
    else
      fail_check pushed "$CLAIM_MESSAGE"
    fi
  fi
else
  LANDED_SHA=$(full_sha "$HEAD_ARG")
  if [[ "$LANDED_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    check_claim pushed pushed "${SLUG}@${LANDED_SHA}" && EVIDENCE+=("landed $(commit_link "$LANDED_SHA"): ${CLAIM_MESSAGE}")
    check_claim resolution resolution "$TARGET" && EVIDENCE+=("$CLAIM_MESSAGE")
    if [ -z "$BASE_ARG" ]; then
      EVIDENCE+=("no --base, range not checked")
    else
      base_sha=$(full_sha "$BASE_ARG")
      if [[ ! "$base_sha" =~ ^[0-9a-f]{40}$ ]]; then
        fail_check range "could not resolve --base ${BASE_ARG} to a full commit SHA in ${SLUG}"
      elif check_range "$base_sha" "$LANDED_SHA"; then
        echo "✅ range: ${RANGE_MESSAGE}" >&2
        EVIDENCE+=("$RANGE_MESSAGE")
      else
        fail_check range "$RANGE_MESSAGE"
      fi
    fi
  else
    fail_check pushed "could not resolve ${HEAD_ARG} to a full commit SHA in ${SLUG}"
    LANDED_SHA=""
  fi
fi

if [ "${#FAILURES[@]}" -eq 0 ] && [ -n "$LANDED_SHA" ]; then
  if links=$(run_links "$LANDED_SHA"); then
    [ -z "$links" ] || EVIDENCE+=("CI: ${links}")
  else
    fail_check "CI runs" "could not read the push runs of ${LANDED_SHA:0:12} for their URLs"
  fi
fi

if [ "${#FAILURES[@]}" -gt 0 ]; then
  echo "❌ close-verify ${TARGET}: ${#FAILURES[@]} check(s) failed, nothing verified" >&2
  exit 1
fi

line="Verified: ${ISSUE_LINK}"
for part in "${EVIDENCE[@]}"; do
  line+="; ${part}"
done
echo "$line"

[ "$POST" -eq 1 ] || exit 0

body=$(mktemp)
trap 'rm -f "$body"' EXIT
printf '%s\n' "$line" >"$body"
if [ -n "$SETTLE_THREAD" ]; then
  usage_rc=0
  usage_out=$("$SLOT_USAGE_BIN" "$SETTLE_THREAD" 2>&1) || usage_rc=$?
  if [ "$usage_rc" -eq 0 ]; then
    printf '%s\n' "$(tail -n 1 <<<"$usage_out")" >>"$body"
  else
    printf 'Usage: unavailable (%s)\n' "$(tail -n 1 <<<"$usage_out")" >>"$body"
  fi
fi
if ! "$GH_BIN" issue comment "$ISSUE_NUMBER" --repo "$SLUG" --body-file "$body" >&2; then
  fail_check comment "gh issue comment on ${TARGET} failed; the issue stays open"
  exit 1
fi
if ! "$GH_BIN" issue close "$ISSUE_NUMBER" --repo "$SLUG" >&2; then
  fail_check close "gh issue close on ${TARGET} failed; the Verified line is posted"
  exit 1
fi
check_claim closed closed "$TARGET" || exit 1

[ -n "$SETTLE_THREAD" ] || exit 0
settle_rc=0
settle_out=$("$T3_SETTLE_BIN" "$SETTLE_THREAD" 2>&1) || settle_rc=$?
if [ "$settle_rc" -eq 0 ]; then
  echo "✅ settle: ${settle_out//$'\t'/ }" >&2
  exit 0
fi
fail_check settle "thread ${SETTLE_THREAD} was not settled (exit ${settle_rc}: $(tail -n 1 <<<"$settle_out")); the issue is closed and the Verified line is printed, so settle the thread by hand (the T3 organize tool, action settle, with environmentId for a homelab thread)"
exit 3
