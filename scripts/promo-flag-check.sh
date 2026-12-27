#!/usr/bin/env bash
# The checks before `promotion_flag_raise` as one call (example_conf#1560), so a flag is not
# refused for a repo that is not enabled, a SHA not on main or an `issue` in the wrong form
# (27 refusals in 10 days).
#
#   promo-flag-check.sh <owner/repo>@<sha> [--thread <your thread id>] [--dispatch]
#
# Checks, all run, every failure named: (1) the repo is a line of example_hub's promotion-repos.txt
# (matched by repo name, so acme-org/x finds deanjstone/x), (2) the SHA is on main,
# (3) it is not yet in `deploy`, (4) every push-triggered run on it is green — or the SHA carries
# an owner waiver in envs/hstb/afk/trunk-waivers.txt, which clears its red push runs the way
# scripts/trunk-health.sh does and is named in the output and the note (config/1990); a run still
# queued or running is not waived — (5) the
# deploy...<sha> range changes something that deploys (not only .github/, tests and READMEs:
# scripts/deploy_benefit.py, the rule example_conf#1554 shares), (6) when the repo has
# .github/workflows/daily-full.yml on main, its newest completed run on main (events schedule or
# workflow_dispatch) is green and finished under 36 h ago: the Release gate's half 2
# (scripts/ci/release-gate.sh, example_conf#1595), checked here so no flag goes up that Release
# will refuse (example_conf#1622). A newer green run clears an older red one; age counts from
# the finish. Holds: daily-full-missing, daily-full-red, daily-full-stale, each saying when a run
# is in progress; daily-full-unreadable when GitHub does not answer. A 404 for the workflow file
# means the repo has not adopted the gate: no check, no hold, (7) no open issue in the repo
# carries `hold:promotion` (config#2702): holds `promotion-hold` naming each open issue, or
# `promotion-hold-unreadable` when GitHub does not answer.
#
# Ready: prints the `promotion_flag_raise` arguments as JSON on stdout (repo as GitHub names it
# now, `gh api repos/<repo> --jq .full_name`, so a repo that moved is flagged under its new name
# whichever name the caller or the hub's list still spells; the list's spelling only when GitHub
# gives none (example_conf#1666), the full sha, `issue` as owner/repo#N from the range's `Refs` lines, `items`
# with one line per issue, a `note` citing the green runs, author_thread when --thread is
# given) and exits 0. Hold: prints `promo-flag-check: HOLD <check>: <why>` on stderr per failed
# check and exits 1; stdout stays empty. Exit 2 is a usage error. It raises nothing, and
# calls only `gh` reads, except with --dispatch: on a daily-full hold with no daily run queued
# or in progress, it runs `gh workflow run daily-full.yml -R <owner/repo> --ref main`, at most
# once per repo per Sydney day (marker: <state dir>/daily-dispatch.json), and says on stderr
# that it dispatched or already had today. The exit code is the same with or without it.
#
# The repo list is read from example_hub's main through gh, because the deploy copy on a host goes
# stale (it held deanjstone/bapp_7 after main listed deanjstone/atto: a false HOLD,
# example_conf#1584). The local file is the fallback only when gh gives nothing, and the output
# says which source answered.
#
# Env: GH_BIN (default gh); PROMO_FLAG_CHECK_REPOS (the local fallback list file, default
#      ~/repos/example_hub/apps/example_hub/promotion-repos.txt); PROMO_FLAG_STATE_DIR (the dispatch
#      marker's directory, default ~/.argus/loop-wake); PROMO_FLAG_NOW (epoch seconds standing
#      in for the clock, tests); TRUNK_WAIVERS_FILE (the owner waivers, default
#      envs/hstb/afk/trunk-waivers.txt on origin/main; empty disables them, tests).
set -uo pipefail
# The loop's own gh calls use its second token when there is one (example_conf#1698).
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-loop-env.sh"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
GH_BIN="${GH_BIN:-gh}"
# The trusted logins as a jq array literal, lower-cased, for the Verified: comment filter. An unreadable list stops the
# check: with no trusted logins, no comment could clear a hold.
TRUSTED_LOGINS_JSON=$(jq -c '[.trusted_authors[] | ascii_downcase]' "$root/hooks/trusted-issue-authors.json" 2>/dev/null) || {
  echo "promo-flag-check: cannot read hooks/trusted-issue-authors.json" >&2
  exit 2
}
REPOS_FILE="${PROMO_FLAG_CHECK_REPOS:-$HOME/repos/example_hub/apps/example_hub/promotion-repos.txt}"
STATE_DIR="${PROMO_FLAG_STATE_DIR:-$HOME/.argus/loop-wake}"
NOW="${PROMO_FLAG_NOW:-$(date +%s)}"
DAILY_WORKFLOW="daily-full.yml"
DAILY_MAX_AGE_HOURS=36
HOLD_LABEL="hold:promotion"

usage() {
  sed -n 's/^#   promo-flag-check.sh/usage: promo-flag-check.sh/p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

bad_usage() {
  echo "promo-flag-check: $*" >&2
  usage
}

[ $# -ge 1 ] || usage
TARGET="$1"
shift
[[ "$TARGET" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)@([0-9a-fA-F]{7,40})$ ]] \
  || bad_usage "target must be owner/repo@<7 to 40 hex SHA>, got '${TARGET}'"
SLUG="${BASH_REMATCH[1]}"
SHA_ARG=$(tr 'A-F' 'a-f' <<<"${BASH_REMATCH[2]}")

THREAD=""
DISPATCH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --thread)
      [ -n "${2:-}" ] || bad_usage "--thread needs a thread id"
      THREAD="$2"
      shift 2
      ;;
    --dispatch)
      DISPATCH=1
      shift
      ;;
    *) bad_usage "unknown argument '$1'" ;;
  esac
done

FAILURES=0
hold() {
  FAILURES=$((FAILURES + 1))
  echo "promo-flag-check: HOLD $1: $2" >&2
}
ok() {
  echo "✅ $1: $2" >&2
}

# The owner's waiver line for a SHA, or nothing (exit 1). The waivers are read once, in this shell,
# by the loader trunk-health and verify-claim share (hooks/waivers-lib.sh).
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/waivers-lib.sh"
waivers_loaded=0
load_waivers() {
  [ "$waivers_loaded" -eq 1 ] && return 0
  waivers_load promo-flag-check "$SLUG"
  waivers_loaded=1
}

# The repo list text into list_text: example_hub's main through gh, else the local file.
# LIST_SOURCE says which. Not run in a subshell, so the source reaches the messages below.
LIST_SOURCE=""
list_text=""
read_repo_list() {
  local encoded
  encoded=$("$GH_BIN" api repos/acme-org/example_hub/contents/apps/example_hub/promotion-repos.txt --jq .content 2>/dev/null) || encoded=""
  list_text=$(base64 -d <<<"$encoded" 2>/dev/null) || list_text=""
  if [ -n "$list_text" ]; then
    LIST_SOURCE="promotion-repos.txt from example_hub main"
    return 0
  fi
  if [ -r "$REPOS_FILE" ]; then
    list_text=$(cat "$REPOS_FILE")
    LIST_SOURCE="promotion-repos.txt local copy ${REPOS_FILE} (GitHub unreachable: it may be stale)"
  fi
}

short_name() {
  local name="${1##*/}"
  echo "${name,,}"
}

# 1. enabled
LISTED=""
read_repo_list
if [ -z "$list_text" ]; then
  hold repo-not-enabled "the deploy repo list could not be read (GitHub unreachable, no local copy at ${REPOS_FILE})"
else
  want=$(short_name "$SLUG")
  while IFS= read -r line; do
    name=$(sed -E 's/#.*//; s/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$line")
    [ -n "$name" ] || continue
    if [ "$(short_name "$name")" = "$want" ]; then
      LISTED="$name"
      break
    fi
  done <<<"$list_text"
  if [ -n "$LISTED" ]; then
    ok repo-enabled "$LISTED is in the ${LIST_SOURCE}"
  else
    hold repo-not-enabled "$SLUG is not in the ${LIST_SOURCE}: the hub shows no card for it"
  fi
fi

# 2. the full SHA
SHA=""
commit_json=$("$GH_BIN" api "repos/${SLUG}/commits/${SHA_ARG}" 2>/dev/null) && SHA=$(jq -r '.sha // empty' <<<"$commit_json" 2>/dev/null)
if [ -z "$SHA" ]; then
  hold not-on-main "GitHub does not know ${SHA_ARG} in ${SLUG}"
  SHA="$SHA_ARG"
fi

# 3. on main
main_json=$("$GH_BIN" api "repos/${SLUG}/compare/${SHA}...main" 2>/dev/null) || main_json=""
main_state=$(jq -r '.status // empty' <<<"$main_json" 2>/dev/null)
# The SHAs a revert on main, past this SHA, undoes (config#2651): a commit in the range that main has
# reverted without its revert in the range is a substantive failure.
main_reverted=$(jq -r '.commits[]?.commit.message' <<<"$main_json" 2>/dev/null | grep -oE 'This reverts commit [0-9a-f]{7,40}' | awk '{print $4}')
case "$main_state" in
  identical | ahead) ok on-main "${SHA:0:7} is on main" ;;
  *) hold not-on-main "${SHA:0:7} is not on main of ${SLUG} (compare says '${main_state:-no answer}')" ;;
esac

# 4. not in deploy, and the range's files and commits
range_json=$("$GH_BIN" api "repos/${SLUG}/compare/deploy...${SHA}" 2>/dev/null) || range_json=""
range_state=$(jq -r '.status // empty' <<<"$range_json" 2>/dev/null)
RANGE_OK=0
RANGE_FLAG_OK=0
HEAD_SHA="$SHA"
case "$range_state" in
  ahead)
    RANGE_OK=1
    ok not-in-deploy "deploy is behind ${SHA:0:7}"
    ;;
  identical | behind) hold already-in-deploy "deploy is already at or past ${SHA:0:7}" ;;
  diverged) hold deploy-diverged "deploy has diverged from ${SHA:0:7}: it cannot be fast-forwarded" ;;
  *) hold deploy-unreadable "cannot compare deploy...${SHA:0:7} (${range_state:-no answer}; a repo with no deploy branch has never been promoted)" ;;
esac

# 5. CI of one commit, judged on its own push runs (config#2657). Sets CI_STATE: green, red,
# pending (a run still queued or running), all-skipped, none (no push run), check-run-red (a check run
# of the SHA is not completed with success, skipped or neutral, config/2210) or check-runs-unreadable. CI_RUN_URLS names
# its runs, CI_NOT_GREEN the runs that hold it, CI_WAIVER the owner waiver line that clears it.
ci_verdict() {
  local sha="$1" runs_json run_count check_runs_json
  CI_STATE=""
  CI_RUN_URLS=""
  CI_NOT_GREEN=""
  CI_WAIVER=""
  # The check runs decide first (config/2210): the hub's guard reads them, and a job with
  # continue-on-error leaves its workflow run green while its check run fails. A waiver does not
  # clear a failed check run, because the guard still shows it red.
  check_runs_json=$("$GH_BIN" api "repos/${SLUG}/commits/${sha}/check-runs?per_page=100" 2>/dev/null) || check_runs_json=""
  if ! jq -e '.check_runs | type == "array"' <<<"$check_runs_json" >/dev/null 2>&1; then
    CI_STATE=check-runs-unreadable
    return 0
  fi
  CI_NOT_GREEN=$(jq -r '.check_runs[]
    | select(.status != "completed" or ((.conclusion // "") | IN("success", "skipped", "neutral") | not))
    | "check \(.name) \(.conclusion // .status) \(.html_url // "")"' <<<"$check_runs_json")
  if [ -n "$CI_NOT_GREEN" ]; then
    CI_STATE=check-run-red
    return 0
  fi
  runs_json=$("$GH_BIN" run list --repo "$SLUG" --commit "$sha" --event push --json status,conclusion,url,workflowName 2>/dev/null) || runs_json=""
  run_count=$(jq 'length' <<<"$runs_json" 2>/dev/null || echo 0)
  if [ "${run_count:-0}" -eq 0 ]; then
    CI_STATE=none
    return 0
  fi
  CI_RUN_URLS=$(jq -r '[.[].url] | join(", ")' <<<"$runs_json")
  # A completed `skipped` run is neutral once another run succeeded: a PR squash-merge push
  # skips the README guard by design (its PR run already judged it). Queued, running, red and
  # cancelled runs still count; with no success at all, a skip is not green.
  CI_NOT_GREEN=$(jq -r '([.[] | select(.conclusion == "success")] | length > 0) as $any_success
    | .[] | select((.status == "completed" and .conclusion == "skipped" and $any_success) | not)
    | select(.status != "completed" or .conclusion != "success")
    | "\(.workflowName // "run") \(.conclusion // .status) \(.url)"' <<<"$runs_json")
  if [ -z "$CI_NOT_GREEN" ]; then
    CI_STATE=green
    return 0
  fi
  if [ "$(jq '[.[] | select(.status != "completed")] | length' <<<"$runs_json")" -gt 0 ]; then
    CI_STATE=pending
    return 0
  fi
  # The waivers are read here, in this shell, so a malformed line for this repo stops the run
  # with exit 2 instead of being swallowed by a command substitution.
  load_waivers
  if CI_WAIVER=$(waiver_for "$sha"); then
    CI_STATE=green
    return 0
  fi
  if [ "$(jq '[.[] | select(.conclusion != "skipped")] | length' <<<"$runs_json")" -eq 0 ]; then
    CI_STATE=all-skipped
    return 0
  fi
  CI_STATE=red
}

# The hold for the CI_* state of commit $1 (config#2657: a commit is judged on its own runs).
ci_hold() {
  local sha="$1" not_green_text
  not_green_text=$(tr '\n' ';' <<<"$CI_NOT_GREEN" | sed 's/;$//; s/;/; /g')
  case "$CI_STATE" in
    check-runs-unreadable) hold ci-not-green "cannot read the check runs of ${sha:0:7} on ${SLUG}" ;;
    check-run-red) hold ci-not-green "check run(s) not green on ${sha:0:7}: ${not_green_text}" ;;
    none) hold ci-not-green "no push-triggered run on ${sha:0:7} (queued late, or the repo runs none)" ;;
    all-skipped) hold ci-not-green "every run on ${sha:0:7} was skipped: cite the green Release run on its parent in the flag note, then raise by hand" ;;
    *) hold ci-not-green "not green: ${not_green_text}" ;;
  esac
}

# The flagged SHA's own CI as the ok or hold line (config#2657: never another commit's runs).
ci_report() {
  ci_verdict "$SHA"
  if [ "$CI_STATE" != green ]; then
    ci_hold "$SHA"
  elif [ -n "$CI_WAIVER" ]; then
    ok ci-green "${SHA:0:7} is waived by the owner: ${CI_WAIVER} (the red runs: $(tr '\n' ';' <<<"$CI_NOT_GREEN" | sed 's/;$//; s/;/; /g'))"
  else
    ok ci-green "every push run on ${SHA:0:7} succeeded (a skipped run beside a success is neutral)"
  fi
}

# 7. the daily full run, as the Release gate's half 2 reads it
DAILY_HOLD=""
DAILY_ACTIVE=0
DAILY_NOTE=""
daily_hold() {
  DAILY_HOLD="$1"
  hold "$1" "$2"
}
check_daily_full() {
  local file_err runs_json latest id conclusion finished finished_epoch age_seconds active_note
  if ! file_err=$("$GH_BIN" api "repos/${SLUG}/contents/.github/workflows/${DAILY_WORKFLOW}?ref=main" 2>&1 >/dev/null); then
    if grep -qiE '404|not found' <<<"$file_err"; then
      ok daily-full "${SLUG} has no .github/workflows/${DAILY_WORKFLOW} on main: the daily full gate is not adopted, nothing to check"
      return 0
    fi
    daily_hold daily-full-unreadable "cannot tell whether ${SLUG} has ${DAILY_WORKFLOW} on main ($(head -n1 <<<"$file_err"))"
    return 0
  fi
  if ! runs_json=$("$GH_BIN" api "repos/${SLUG}/actions/workflows/${DAILY_WORKFLOW}/runs?branch=main&per_page=30" 2>/dev/null) \
    || ! runs_json=$(jq -ce '[.workflow_runs[] | select(.head_branch == "main" and (.event | IN("schedule", "workflow_dispatch")))]' <<<"$runs_json" 2>/dev/null); then
    daily_hold daily-full-unreadable "cannot read the runs of ${DAILY_WORKFLOW} on ${SLUG}"
    return 0
  fi
  if [ "$(jq '[.[] | select(.status != "completed")] | length' <<<"$runs_json")" -gt 0 ]; then
    DAILY_ACTIVE=1
    active_note="; a run is in progress ($(jq -r '[.[] | select(.status != "completed") | .html_url // (.id | tostring)] | join(", ")' <<<"$runs_json")), wait for it"
  else
    active_note="; no run is in progress: dispatch ${DAILY_WORKFLOW} (or rerun with --dispatch)"
  fi
  latest=$(jq -c '[.[] | select(.status == "completed")] | sort_by(.created_at) | last // empty' <<<"$runs_json")
  if [ -z "$latest" ]; then
    daily_hold daily-full-missing "no completed ${DAILY_WORKFLOW} run on main of ${SLUG}: Release refuses without one${active_note}"
    return 0
  fi
  id=$(jq -r '.id' <<<"$latest")
  conclusion=$(jq -r '.conclusion' <<<"$latest")
  if [ "$conclusion" != success ]; then
    daily_hold daily-full-red "the newest daily full run ${id} is ${conclusion}: Release refuses until one is green${active_note}"
    return 0
  fi
  finished=$(jq -r '.updated_at' <<<"$latest")
  finished_epoch=$(jq -nr --arg t "$finished" '$t | fromdateiso8601' 2>/dev/null) \
    || { daily_hold daily-full-unreadable "cannot read the finish time of daily full run ${id} (${finished})"; return 0; }
  age_seconds=$((NOW - finished_epoch))
  if [ "$age_seconds" -ge $((DAILY_MAX_AGE_HOURS * 3600)) ]; then
    daily_hold daily-full-stale "the newest daily full run ${id} finished $((age_seconds / 3600))h ago (${finished}), over the ${DAILY_MAX_AGE_HOURS}h limit${active_note}"
    return 0
  fi
  DAILY_NOTE="daily full run ${id} green, finished $((age_seconds / 3600))h ago"
  ok daily-full "${DAILY_NOTE}"
}
check_daily_full

# --dispatch: one daily full run per repo per Sydney day, only when none is queued or running.
dispatch_daily_full() {
  local marker today key last tmp
  marker="${STATE_DIR}/daily-dispatch.json"
  today=$(TZ=Australia/Sydney date -d "@${NOW}" +%F)
  key="${SLUG,,}"
  last=$(jq -r --arg key "$key" '.[$key] // empty' "$marker" 2>/dev/null) || last=""
  if [ "$last" = "$today" ]; then
    echo "promo-flag-check: ${DAILY_WORKFLOW} already dispatched today (${today} Sydney) for ${SLUG}: not dispatching again" >&2
    return 0
  fi
  if ! "$GH_BIN" workflow run "$DAILY_WORKFLOW" -R "$SLUG" --ref main >/dev/null 2>&1; then
    echo "promo-flag-check: dispatch failed: gh workflow run ${DAILY_WORKFLOW} -R ${SLUG} --ref main" >&2
    return 0
  fi
  mkdir -p "$STATE_DIR"
  tmp=$(mktemp "${marker}.XXXXXX")
  { jq --arg key "$key" --arg day "$today" '. + {($key): $day}' "$marker" 2>/dev/null \
    || jq -n --arg key "$key" --arg day "$today" '{($key): $day}'; } >"$tmp" && mv "$tmp" "$marker"
  echo "promo-flag-check: dispatched ${DAILY_WORKFLOW} on main of ${SLUG}; rerun this check when it finishes" >&2
}
case "$DAILY_HOLD" in
  daily-full-missing | daily-full-red | daily-full-stale)
    if [ "$DISPATCH" -eq 1 ]; then
      if [ "$DAILY_ACTIVE" -eq 1 ]; then
        echo "promo-flag-check: a ${DAILY_WORKFLOW} run is already queued or in progress on ${SLUG}: not dispatching" >&2
      else
        dispatch_daily_full
      fi
    fi
    ;;
esac

# The canonical name, so a repo that moved is not flagged under its old key (example_conf#1666):
# GitHub follows the transfer redirect and answers with the repo's current full_name.
canonical=$("$GH_BIN" api "repos/${SLUG}" --jq .full_name 2>/dev/null) || canonical=""
if [[ "$canonical" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  REPO_OUT="$canonical"
else
  REPO_OUT="${LISTED:-$SLUG}"
fi

# 7b. open hold:promotion issues on the repo (config#2702): any open issue carrying the label
# refuses the promotion flag until it closes. Pull requests are ignored; an unreadable lookup
# fails closed.
check_promotion_hold() {
  local encoded_label hold_json open_holds summary
  encoded_label="${HOLD_LABEL//:/%3A}"
  if ! hold_json=$("$GH_BIN" api "repos/${SLUG}/issues?state=open&labels=${encoded_label}&per_page=100" 2>/dev/null) \
    || ! open_holds=$(jq -ce 'if type != "array" then error("expected array") else [.[] | select(.pull_request == null and (.state // "open") == "open")] | sort_by(.number) end' <<<"$hold_json" 2>/dev/null); then
    hold promotion-hold-unreadable "cannot read open ${HOLD_LABEL} issues on ${SLUG}"
    return 0
  fi
  if [ "$(jq 'length' <<<"$open_holds")" -gt 0 ]; then
    summary=$(jq -r --arg repo "$REPO_OUT" \
      '[.[] | "\($repo)#\(.number)" + (if (.title // "") != "" then " (\(.title | .[0:120]))" else "" end)] | join(", ")' \
      <<<"$open_holds")
    hold promotion-hold "open ${HOLD_LABEL} issue(s) hold promotion of ${REPO_OUT}: ${summary}"
    return 0
  fi
  ok promotion-hold "no open ${HOLD_LABEL} issue on ${REPO_OUT}"
}
check_promotion_hold

# 8. the range's verification (config#2641). Each commit's files and its tickets' states are read
# here; scripts/promo_range.py picks the flag SHA: the newest SHA below the first risky commit that
# is not verified. A range it cannot read is held. END_COUNT is how many commits the flag covers.
END_COUNT=0
RANGE_NOTE=""
ticket_state_json() {
  local repo_part="$1" number="$2" issue_json verified_at
  issue_json=$("$GH_BIN" api "repos/${repo_part}/issues/${number}" \
    --jq '{closed_completed: (.state == "closed" and .state_reason == "completed"), verified_at: null}' 2>/dev/null) \
    || issue_json='{"closed_completed": false, "verified_at": null}'
  # The newest comment that starts with `Verified:`, by a trusted author (hooks/trusted-issue-authors.json): a
  # `Verified: pending` line is not one, and an untrusted commenter's line is not read (audit, agent-loop).
  verified_at=$("$GH_BIN" api "repos/${repo_part}/issues/${number}/comments?per_page=100" \
    --jq "[.[] | select((.user.login // \"\" | ascii_downcase) as \$login | ${TRUSTED_LOGINS_JSON} | index(\$login)) | select((.body // \"\") | startswith(\"Verified:\")) | select((.body | startswith(\"Verified: pending\")) | not) | .created_at] | max // empty" 2>/dev/null) || verified_at=""
  jq --arg at "$verified_at" '.verified_at = (if $at == "" then null else $at end)' <<<"$issue_json"
}
# The tickets a commit's merged pull requests name (title and body), when its message names none.
# Fails when GitHub does not answer, so the range is held rather than read as ticketless.
pull_refs() {
  local sha="$1" pr_text
  pr_text=$("$GH_BIN" api "repos/${SLUG}/commits/${sha}/pulls" \
    --jq '[.[] | select(.merged_at != null) | (.title // "") + "\n" + (.body // "")] | join("\n")' 2>/dev/null) || return 1
  jq -Rsc --arg repo "$REPO_OUT" \
    '[match("refs?:? +([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)"; "gi").captures | ((.[0].string // $repo) + "#" + .[1].string)] | unique' \
    <<<"$pr_text"
}
range_verdict() {
  local count k sha date summary files_json refs_json ref repo_part number state_json input decision held flag_sha unverified_text kinds_text
  input='{"commits": [], "tickets": {}, "failures": []}'
  REVERT_PAIRS=()
  ROLLBACK_NOTE=""
  count=$(jq '.commits | length' <<<"$range_json")
  if [ "$count" -gt 100 ]; then
    hold range-unreadable "the range has ${count} commits: this check reads at most 100 one by one"
    return 0
  fi
  for ((k = 0; k < count; k++)); do
    sha=$(jq -r ".commits[$k].sha // empty" <<<"$range_json")
    date=$(jq -r ".commits[$k].commit.committer.date // empty" <<<"$range_json")
    if [ -z "$sha" ] || [ -z "$date" ]; then
      hold range-unreadable "commit ${k} of the range has no sha or date"
      return 0
    fi
    summary=$(jq -r ".commits[$k].commit.message | split(\"\n\")[0]" <<<"$range_json")
    files_json=$("$GH_BIN" api "repos/${SLUG}/commits/${sha}" --jq '[.files[]?.filename]' 2>/dev/null) \
      || { hold range-unreadable "cannot read the files of ${sha:0:7}"; return 0; }
    ci_verdict "$sha"
    refs_json=$(jq -c --arg repo "$REPO_OUT" \
      "[.commits[$k].commit.message | match(\"refs?:? +([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)\"; \"gi\").captures | ((.[0].string // \$repo) + \"#\" + .[1].string)] | unique" \
      <<<"$range_json")
    if [ "$(jq 'length' <<<"$refs_json")" -eq 0 ]; then
      refs_json=$(pull_refs "$sha") || { hold range-unreadable "cannot read the merged pull requests of ${sha:0:7}"; return 0; }
    fi
    input=$(jq -c --arg sha "$sha" --arg ci "$CI_STATE" --arg date "$date" --arg summary "${summary:0:500}" \
      --argjson files "$files_json" --argjson refs "$refs_json" \
      '.commits += [{sha: $sha, ci: $ci, summary: $summary, date: $date, files: $files, tickets: $refs}]' <<<"$input")
    # A commit main has reverted, with its revert past the range, withdraws the flag (config#2651).
    # A revert whose commit is in the range is paired and flags; a revert of a commit already in
    # deploy is a rollback, and flags with a note.
    while IFS= read -r reverted; do
      if [ -n "$reverted" ] && [[ "$sha" == "$reverted"* ]]; then
        input=$(jq -c --arg sha "$sha" '.failures += [{sha: $sha, kind: "substantive"}]' <<<"$input")
      fi
    done <<<"$main_reverted"
    revert_target=$(jq -r ".commits[$k].commit.message" <<<"$range_json" | grep -oE 'This reverts commit [0-9a-f]{7,40}' | awk '{print $4}' | head -n1)
    if [ -n "$revert_target" ]; then
      REVERT_PAIRS+=("${sha}:${revert_target}")
    fi
    for ref in $(jq -r '.[]' <<<"$refs_json"); do
      if [ "$(jq -r --arg key "$ref" '.tickets | has($key)' <<<"$input")" = true ]; then
        continue
      fi
      repo_part="${ref%#*}"
      number="${ref##*#}"
      state_json=$(ticket_state_json "$repo_part" "$number")
      input=$(jq -c --arg key "$ref" --argjson state "$state_json" '.tickets[$key] = $state' <<<"$input")
    done
  done
  range_shas=$(jq -r '.commits[].sha' <<<"$input")
  for pair in "${REVERT_PAIRS[@]}"; do
    revert_sha="${pair%%:*}"
    target="${pair#*:}"
    if ! grep -q "^${target}" <<<"$range_shas"; then
      ROLLBACK_NOTE+=" Rollback: ${revert_sha:0:7} reverts ${target:0:7}, already in deploy."
    fi
  done
  decision=$(python3 -I "$root/scripts/promo_range.py" decide <<<"$input") \
    || { hold range-unreadable "the range verdict could not be computed"; return 0; }
  if [ "$(jq -r '.withdraw' <<<"$decision")" = true ]; then
    hold substantive-failure "a revert sits in the range up to the flag SHA: withdraw the promotion flag; no SHA is flagged"
    return 0
  fi
  held=$(jq -r '.held // empty' <<<"$decision")
  if [ "$held" = no-green-commit ]; then
    # The head is the last commit read, so the CI_* state is its own: name its runs when they are the reason.
    ci_verdict "$HEAD_SHA"
    if [ "$CI_STATE" != green ]; then
      ci_hold "$HEAD_SHA"
    else
      hold no-green-commit "no commit up to the cut-off has its own CI green: a commit with a red, running or missing push run is never flagged"
    fi
    return 0
  fi
  if [ "$held" = risky-unverified ] && [ "$(jq '.held_tickets | length' <<<"$decision")" -eq 0 ]; then
    kinds_text=$(jq -r '.risky_kinds | join(", ")' <<<"$decision")
    hold risky-unverified "no ticket found for $(jq -r '.held_sha[0:7]' <<<"$decision"): neither its commit message nor its merged pull request names one (risky kinds: ${kinds_text:-none})"
    return 0
  fi
  if [ -n "$held" ]; then
    kinds_text=$(jq -r '.risky_kinds | join(", ")' <<<"$decision")
    hold risky-unverified "the first risky commit in the range is not verified; no SHA below it can be flagged (risky kinds: ${kinds_text:-none}). Verify its ticket, then rerun"
    return 0
  fi
  flag_sha=$(jq -r '.sha' <<<"$decision")
  END_COUNT=$(jq --arg sha "$flag_sha" '[.commits[].sha] | index($sha) + 1' <<<"$input")
  unverified_text=$(jq -r '[.unverified[] | (.issue // "no ticket") + " on " + (.sha[0:7])] | join("; ")' <<<"$decision")
  kinds_text=$(jq -r '.risky_kinds | join(", ")' <<<"$decision")
  if [ "$flag_sha" != "$HEAD_SHA" ]; then
    # The deploy benefit is judged on the range up to the flagged SHA, not the head's (config#2657).
    if ! range_json=$("$GH_BIN" api "repos/${SLUG}/compare/deploy...${flag_sha}" 2>/dev/null); then
      hold range-unreadable "cannot read deploy...${flag_sha:0:7} for the flagged range"
      return 0
    fi
  fi
  SHA="$flag_sha"
  RANGE_FLAG_OK=1
  RANGE_NOTE="Unverified in range: ${unverified_text:-none}. Risky kinds in range: ${kinds_text:-none}.${ROLLBACK_NOTE}"
  ok range-verdict "flag SHA ${flag_sha:0:7} (${END_COUNT} commits); ${RANGE_NOTE}"
  return 0
}
if [ "$RANGE_OK" -eq 1 ]; then
  END_COUNT=$(jq '.commits | length' <<<"$range_json")
  range_verdict
fi

# 5 (again). The flagged SHA's own CI; with no range (already in deploy, diverged) the head's.
if [ "$RANGE_OK" -eq 0 ] || [ "$RANGE_FLAG_OK" -eq 1 ]; then
  ci_report
fi

# 6. deploy benefit (the range up to the flagged SHA)
if [ "$RANGE_OK" -eq 1 ]; then
  file_total=$(jq '.files | length' <<<"$range_json" 2>/dev/null || echo 0)
  if [ "${file_total:-0}" -ge 300 ]; then
    ok deploy-benefit "the range lists 300 or more files: GitHub cuts the list, so it is treated as deployable"
  elif jq -r '.files[].filename' <<<"$range_json" | python3 -I "$root/scripts/deploy_benefit.py"; then
    ok deploy-benefit "the range changes deployable files"
  else
    hold no-deploy-benefit "deploy...${SHA:0:7} changes only .github/, tests and READMEs: CI-only, no deploy benefit"
  fi
fi


# 9. no issue the range's commits reference carries an open `hold:merge` (config#2798): a commit whose
# issue holds its merge is not promoted, so the flag never covers a held issue's commit. The open holds
# are read once from this repo; a lookup that fails closes the flag. Refs to other repos are not read here.
MERGE_HOLD_LABEL="hold:merge"
check_range_merge_holds() {
  local encoded_label hold_json held_numbers range_numbers number
  encoded_label="${MERGE_HOLD_LABEL//:/%3A}"
  if ! hold_json=$("$GH_BIN" api "repos/${SLUG}/issues?state=open&labels=${encoded_label}&per_page=100" 2>/dev/null) \
    || ! held_numbers=$(jq -r 'if type != "array" then error("expected array") else [.[] | select(.pull_request == null and (.state // "open") == "open") | .number] | .[] end' <<<"$hold_json" 2>/dev/null); then
    hold promotion-merge-hold-unreadable "cannot read open ${MERGE_HOLD_LABEL} issues on ${SLUG}"
    return 0
  fi
  range_numbers=$(jq -r --arg repo "$REPO_OUT" --argjson end "$END_COUNT" '
    [.commits[0:$end][].commit.message
     | [match("refs?:? +([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)"; "gi").captures]
     | .[]
     | select((.[0].string // $repo) == $repo)
     | .[1].string] | unique | .[]' <<<"$range_json" 2>/dev/null) || range_numbers=""
  for number in $held_numbers; do
    if grep -qx -- "$number" <<<"$range_numbers"; then
      hold promotion-merge-hold "${REPO_OUT}#${number} is open with ${MERGE_HOLD_LABEL}: its merge is held, so the range cannot be promoted"
    fi
  done
}
check_range_merge_holds

[ "$FAILURES" -eq 0 ] || exit 1

# The issues the range's commits reference, first seen first: Refs #N or Refs owner/repo#N.
items=$(jq --arg repo "$REPO_OUT" --argjson end "$END_COUNT" '
  [.commits[0:$end][].commit.message
   | . as $message
   | ($message | split("\n")[0]) as $subject
   | [match("refs?:? +([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#([0-9]+)"; "gi").captures]
   | .[]
   | {issue: ((.[0].string // $repo) + "#" + .[1].string), summary: ($subject | .[0:500])}]
  | reduce .[] as $item ([]; if any(.[]; .issue == $item.issue) then . else . + [$item] end)' <<<"$range_json")

if [ -n "$CI_WAIVER" ]; then
  note="CI waived on ${SHA:0:7}: the owner's waiver line '${CI_WAIVER}' covers its red push runs (${CI_RUN_URLS}); ${SHA:0:7} is on main, deploy is behind it and the range changes deployable files.${DAILY_NOTE:+ ${DAILY_NOTE}.}${RANGE_NOTE:+ ${RANGE_NOTE}}"
else
  note="CI green on ${SHA:0:7}: ${CI_RUN_URLS}; ${SHA:0:7} is on main, deploy is behind it and the range changes deployable files.${DAILY_NOTE:+ ${DAILY_NOTE}.}${RANGE_NOTE:+ ${RANGE_NOTE}}"
fi
args=$(jq -n --arg repo "$REPO_OUT" --arg sha "$SHA" --arg note "$note" --argjson items "$items" \
  '{repo: $repo, sha: $sha, note: $note}
   + (if ($items | length) > 0 then {issue: $items[0].issue, items: $items} else {} end)')
if [ -n "$THREAD" ]; then
  args=$(jq --arg thread "$THREAD" '. + {author_thread: $thread}' <<<"$args")
else
  echo "promo-flag-check: pass your own thread id as author_thread (promotion_flag_raise requires it); rerun with --thread to have it filled in" >&2
fi
if [ "$(jq 'has("issue")' <<<"$args")" = false ]; then
  echo "promo-flag-check: no Refs issue in the range: name the issues in the note, or omit issue" >&2
fi
echo "$args"
