#!/usr/bin/env bash
# The standing health check on the main of a repo (example_conf#1013 map, #1017; made a
# standing check by #1177; reworked for branch + PR by #1778). Aquila runs it each tick for each
# active repo to decide whether to pause filling slots in it. The name is kept, and so is the work
# order's `trunk_health` key; every repo is branch + PR now (example_conf#1763), and what it judges is
# the red `main` after a merge.
#
# Usage: trunk-health.sh [--waive <sha>[:<reason>]]... <owner/repo> <since-iso>
#   <since-iso> starts the window the guards look at (any `date -d` timestamp):
#           14 days ago.
#   --waive records an owner ruling (example_conf#1099). A waived SHA (7-40 hex,
#           a prefix of the full SHA) leaves the reds, the
#           3-reds-in-a-day and the broken-deploy checks (a failed
#           deploy-push run on it), and the
#           force-push check when it is the head a force-push to main left
#           (an owner's "resume <repo>" after a force-push, example_conf#1575:
#           only that push is waived, a later force-push to a different head
#           still fails; the waiver is per head, so it holds in every fresh tick
#           session and ages out with the window). The report
#           still counts the push and lists the waiver, with its reason, under
#           `waived:`. Repeatable. A bad SHA is exit 2.
#   The waivers file envs/hstb/afk/trunk-waivers.txt holds the same rulings as
#   `owner/repo sha reason` lines, so ticks pick them up with no flag. A malformed line for
#   <owner/repo> is exit 2 (that repo only); a line for another repo is ignored, and a line
#   with no readable owner/repo is skipped with a warning on stderr (example_conf#1752). It is read from
#   origin/main of the repo this script sits in, so a ruling landed on main applies at once,
#   without waiting for example_conf to be promoted to deploy (example_conf#1710); a checkout
#   with no origin/main reads its own copy. HEALTH_WAIVERS_FILE names another file instead
#   (empty disables it). `#` comments and blank lines are skipped; only lines for
#   <owner/repo> apply. The file is owner-only: it changes through a commit the owner approves.
#
# Prints the numbers, then a last line:
#   HEALTH: ok                 no guard holds
#   HEALTH: soft <criterion>   the soft pause: 3 reds in one Sydney day (example_conf#1456)
#   HEALTH: fail <criterion>   a guard holds: the hard pause
# Exit: 0 for ok, 1 for fail, 3 for soft, 2 for a usage or GitHub-read error (no HEALTH line:
# an unreadable repo is not a verdict).
#
# The guards (standing auto-pause, the trunk trial's fail criteria, kept after it was adopted and
# narrowed to a red `main` after a merge by example_conf#1778):
#   a force-push to main; a broken deploy (a failed push-triggered run on the
#   deploy branch, example_conf#1504); 4 reds in one day (Sydney time), the hard pause.
#   3 reds in one day is the soft pause: it allows one more merge that day, by one Sonnet worker
#   that has run the full local check, and the report counts the merges made since the 3rd red
#   (reverts left out) so the tick can tell whether that one is used. A red revert of a red head
#   folds into that red so revert-first counts as one incident for the 3-reds/4-reds guards
#   (example_conf#1799). A hard guard wins over soft.
#   There is no end state and no success verdict. The red rate, the closes and a
#   slow or open red (flagged "OVER 30m") are reported but never pause a repo.
#
# Definitions:
#   merge         an activity-API `pr_merge` to main (the way every repo's work lands, rebase-merged,
#                 example_conf#1763) or a `push` by a non-bot actor (the exempt automation that
#                 still pushes to main itself, such as memory_remember into example_memory). A bot's
#                 push is a bot's, and is not counted.
#   close         a unique `Closes #N` (or owner/repo#N) in a merge's commits (a worker writes
#                 `Refs #N`, so this is mostly 0).
#   red push      a merge whose head SHA has a failed push-triggered run, the run main starts
#                 after the merge (deploy-branch runs are judged separately). Rate = red / merges.
#   red fixed     at the first later green main run, or at a later merge whose commits say
#                 "This reverts commit <sha>" (the revert PR), whichever is earlier; minutes from
#                 the red merge to then (or to now, if still open).
#   broken deploy a workflow whose newest completed run failed, timed out or
#                 failed to start, triggered by a push to the deploy branch
#                 (every workflow a promotion starts, not only the one that
#                 deploys). A later green run of the same workflow supersedes an
#                 earlier failure (example_conf#1705). Cancelled and still-running
#                 runs say nothing: a newer promotion replaces them. No version
#                 tag is read; what is live is the deploy head SHA plus the hub's
#                 history.
#
#   re-run red    a run on main or deploy whose latest attempt passed but an earlier one
#                 failed, timed out or failed to start (example_conf#1724). The run list shows
#                 only the latest attempt, so each in-window run with run_attempt > 1 has its
#                 earlier attempts read (actions/runs/<id>/attempts/<n>, one call each). They
#                 are listed under `re-run reds` and `deploy-run re-run reds`, never in
#                 red-on-push or the reds list. Report only by default: flaky is red, but a
#                 recovered re-run is not a standing red. HEALTH_RERUN_REDS=count also lets a
#                 main re-run red count toward the reds of one day. The broken-deploy check is
#                 unchanged (newest run only), whichever the mode.
#
# Env: GH_BIN (default gh); HEALTH_NOW pins the clock (ISO, for tests);
#      HEALTH_RERUN_REDS (report, the default, or count) whether re-run reds count toward the reds of one day;
#      HEALTH_WAIVERS_FILE (default: envs/hstb/afk/trunk-waivers.txt on origin/main) the waivers file.
#      The file is read by hooks/waivers-lib.sh, which scripts/promo-flag-check.sh and
#      hooks/verify-claim.sh share, so a waived SHA clears the red push runs in all three
#      (config/1990); those two name the override TRUNK_WAIVERS_FILE.
set -uo pipefail
# The loop's own gh calls use its second token when there is one (example_conf#1698).
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-loop-env.sh"

GH_BIN="${GH_BIN:-gh}"
# Conditional requests (example_conf#1726): a plain `gh api` GET of the plain gh or the App's gh-loop.sh goes through
# hooks/gh-etag.sh, which sends If-None-Match and answers a 304 from the last body, so an unchanged repo costs no
# quota. A GH_BIN that is anything else (a test's stub) is left alone; HEALTH_NO_ETAG turns it off.
case "$GH_BIN" in
  gh | */gh-loop.sh)
    if [ -z "${HEALTH_NO_ETAG:-}" ]; then
      export GH_ETAG_REAL_BIN="$GH_BIN" GH_ETAG_CALLER="${GH_ETAG_CALLER:-trunk-health}"
      GH_BIN="$(dirname "${BASH_SOURCE[0]}")/../hooks/gh-etag.sh"
    fi
    ;;
esac

usage() {
  echo "usage: trunk-health.sh [--waive <sha>[:<reason>]]... <owner/repo> <since-iso>" >&2
  exit 2
}

die() {
  echo "trunk-health: $*" >&2
  exit 2
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# add_waiver <sha> <reason>: validate and append one waiver as a JSON line.
add_waiver() {
  local sha="$1" reason="$2"
  [[ "$sha" =~ ^[0-9a-fA-F]{7,40}$ ]] || die "bad --waive SHA '${sha}': want 7-40 hex characters"
  jq -nc --arg sha "${sha,,}" --arg reason "$reason" '{sha: $sha, reason: $reason}' >>"$tmp/waivers.jsonl"
}

: >"$tmp/waivers.jsonl"
positionals=()
while [ $# -gt 0 ]; do
  case "$1" in
    --waive)
      [ $# -ge 2 ] || die "--waive needs <sha>[:<reason>]"
      spec="$2"
      shift 2
      add_waiver "${spec%%:*}" "$([[ "$spec" == *:* ]] && printf '%s' "${spec#*:}")"
      ;;
    -*) usage ;;
    *)
      positionals+=("$1")
      shift
      ;;
  esac
done
[ ${#positionals[@]} -eq 2 ] || usage
repo="${positionals[0]}"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
since_epoch=$(date -u -d "${positionals[1]}" +%s 2>/dev/null) || die "can't parse since: ${positionals[1]}"
now_epoch=$(date -u -d "${HEALTH_NOW:-now}" +%s 2>/dev/null) || die "can't parse HEALTH_NOW: ${HEALTH_NOW}"
# The request URLs name the start of the UTC day the window opens on, not the window's own start (example_conf#1726):
# `since` moves every poll, and a URL that changes each time can never be answered by a 304. The reads are a little
# wider than the window and every later step keeps filtering on ${since_epoch}, so the report is the same.
query_since_epoch=$((since_epoch / 86400 * 86400))
query_since_iso=$(date -u -d "@${query_since_epoch}" +%FT%TZ)
rerun_mode="${HEALTH_RERUN_REDS:-report}"
case "$rerun_mode" in
  report | count) ;;
  *) die "HEALTH_RERUN_REDS '${rerun_mode}': want report or count" ;;
esac

# The waivers file, read by the loader promo-flag-check and verify-claim share, so a SHA the owner
# waived is judged the same way in all three (config/1990). It holds the rules: an explicit file
# wins, else origin/main of the repo this script sits in rather than the deploy copy's checkout
# (example_conf#1710), else the checkout's copy; only this repo's lines apply, and a repo moved
# from deanjstone to acme-org keeps its waivers (example_conf#1479). HEALTH_WAIVERS_FILE is
# this script's older name for that override, mapped to the loader's TRUNK_WAIVERS_FILE.
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../hooks/waivers-lib.sh"
if declare -p HEALTH_WAIVERS_FILE >/dev/null 2>&1; then
  # shellcheck disable=SC2034 # read by hooks/waivers-lib.sh, sourced below
  TRUNK_WAIVERS_FILE="$HEALTH_WAIVERS_FILE"
fi
waivers_load trunk-health "$repo"
jq -c '.[]' <<<"$WAIVERS_JSON" >>"$tmp/waivers.jsonl"

# gh api --paginate prints one JSON document per page; slurp them into one.
# $1 output file, $2 jq slurp expression, rest: the gh api arguments.
fetch() {
  local out="$1" expr="$2"
  shift 2
  "$GH_BIN" api --paginate "$@" >"$tmp/raw" 2>"$tmp/err" \
    || die "gh api $1 failed: $(head -n 1 "$tmp/err")"
  jq -s "$expr" "$tmp/raw" >"$out" 2>/dev/null || die "gh api $1 returned something that is not JSON"
}

age_days=$(((now_epoch - since_epoch) / 86400 + 1))
if [ "$age_days" -le 1 ]; then
  period=day
elif [ "$age_days" -le 7 ]; then
  period=week
elif [ "$age_days" -le 30 ]; then
  period=month
elif [ "$age_days" -le 90 ]; then
  period=quarter
else
  period=year
fi

fetch "$tmp/activity.json" 'add // []' "repos/${repo}/activity?ref=refs/heads/main&time_period=${period}&per_page=100"
fetch "$tmp/force.json" 'add // []' "repos/${repo}/activity?ref=refs/heads/main&activity_type=force_push&time_period=${period}&per_page=100"
fetch "$tmp/runs.json" '[.[] | .workflow_runs[]?]' "repos/${repo}/actions/runs?branch=main&event=push&created=%3E%3D${query_since_iso}&per_page=100"
fetch "$tmp/deploy-runs.json" '[.[] | .workflow_runs[]?]' "repos/${repo}/actions/runs?branch=deploy&event=push&created=%3E%3D${query_since_iso}&per_page=100"

# Re-run-hidden reds (example_conf#1724). The run list shows only a run's latest attempt, so a
# red whose re-run went green is invisible in it. Each in-window run on main or deploy with
# run_attempt > 1 whose latest attempt did not fail has its earlier attempts read
# (actions/runs/<id>/attempts/<n>); each one that failed is kept as a line of attempt-fails.jsonl.
# A run whose latest attempt failed is already a red and is not read again.
: >"$tmp/attempt-fails.jsonl"
read_earlier_attempts() { # $1 runs file, $2 kind (main|deploy)
  local id attempt head_sha created name n conclusion url
  while IFS=$'\t' read -r id attempt head_sha created name; do
    [ -n "$id" ] || continue
    for ((n = 1; n < attempt; n++)); do
      fetch "$tmp/attempt.json" '.[0]' "repos/${repo}/actions/runs/${id}/attempts/${n}"
      conclusion=$(jq -r '.conclusion // ""' "$tmp/attempt.json")
      case "$conclusion" in
        failure | timed_out | startup_failure)
          url=$(jq -r '.html_url // ""' "$tmp/attempt.json")
          jq -nc --arg kind "$2" --arg id "$id" --arg name "$name" --arg head_sha "$head_sha" \
            --arg created_at "$created" --argjson attempt "$n" --arg conclusion "$conclusion" --arg url "$url" \
            '{kind: $kind, id: $id, name: $name, head_sha: $head_sha, created_at: $created_at, attempt: $attempt, conclusion: $conclusion, url: $url}' \
            >>"$tmp/attempt-fails.jsonl"
          ;;
      esac
    done
  done < <(jq -r --argjson since "$since_epoch" \
    '.[] | select((.run_attempt // 1) > 1
        and ((.conclusion // "") | IN("failure", "timed_out", "startup_failure") | not)
        and (.created_at | fromdateiso8601) >= $since)
      | [.id, .run_attempt, .head_sha, .created_at, .name] | @tsv' "$1")
}
read_earlier_attempts "$tmp/runs.json" main
read_earlier_attempts "$tmp/deploy-runs.json" deploy

# The commits of each direct push: before...after is exactly what the push added.
# One paged read of main's commits (from a day before the window, so a push's
# `before` is in it) answers every push whose range is a plain chain: walk the
# first parents from `after` to `before`. A push the list cannot settle (a merge
# commit in the range, a `before` outside the list, a rewritten history) falls back
# to one `compare` call each. A call per push took 200 s on deanjstone/context
# (300+ pushes in a window), past tick-prep's 180 s limit (example_conf#1307).
echo '{}' >"$tmp/detail.json"
: >"$tmp/pending.tsv"
read -r -d '' PUSH_DEFS <<'JQ'
def direct_pushes: [.[] | select((.activity_type | IN("push", "pr_merge"))
    and ((.actor.type // "") != "Bot")
    and ((.actor.login // "") | test("\\[bot\\]$|^semantic-release-bot$") | not)
    and (.timestamp | fromdateiso8601) >= $since)];
JQ
read -r -d '' SETTLE <<'JQ'
($commits_file[0] | map({(.sha): {parents: [.parents[]?.sha], message: .commit.message}}) | add // {}) as $by_commit
| def settle($before; $after):
    {cur: $after, messages: [], fail: false, done: false}
    | until(.done;
        if .cur == $before then .done = true
        elif $by_commit[.cur] == null or ($by_commit[.cur].parents | length) != 1 then .done = true | .fail = true
        else .messages += [$by_commit[.cur].message] | .cur = $by_commit[.cur].parents[0] end)
    | if .fail then null else .messages end;
$activity_file[0] | direct_pushes | map({before, after})
| reduce .[] as $p ({detail: {}, pending: []};
    if ($p.before | test("^0+$")) then .detail[$p.after] = []
    else settle($p.before; $p.after) as $messages
      | if $messages == null then .pending += [[$p.before, $p.after]] else .detail[$p.after] = $messages end
    end)
JQ
if [ "$(jq --argjson since "$since_epoch" "${PUSH_DEFS} direct_pushes | length" "$tmp/activity.json")" -gt 0 ]; then
  fetch "$tmp/commits.json" 'add // []' "repos/${repo}/commits?sha=main&since=$(date -u -d "@$((query_since_epoch - 86400))" +%FT%TZ)&per_page=100"
  jq -n --argjson since "$since_epoch" --slurpfile activity_file "$tmp/activity.json" --slurpfile commits_file "$tmp/commits.json" \
    "${PUSH_DEFS} ${SETTLE}" >"$tmp/settled.json" || die "could not read the commits of the pushes"
  jq '.detail' "$tmp/settled.json" >"$tmp/detail.json"
  jq -r '.pending[] | @tsv' "$tmp/settled.json" >"$tmp/pending.tsv"
fi
while IFS=$'\t' read -r before after; do
  [ -n "$after" ] || continue
  "$GH_BIN" api "repos/${repo}/compare/${before}...${after}" >"$tmp/compare.json" 2>"$tmp/err" \
    || die "gh api compare ${before:0:7}...${after:0:7} failed: $(head -n 1 "$tmp/err")"
  messages=$(jq '[.commits[]?.commit.message]' "$tmp/compare.json" 2>/dev/null) || die "compare ${after:0:7} returned something that is not JSON"
  jq --arg after "$after" --argjson messages "$messages" '. + {($after): $messages}' "$tmp/detail.json" >"$tmp/detail.new" \
    && mv "$tmp/detail.new" "$tmp/detail.json"
done <"$tmp/pending.tsv"

read -r -d '' PROGRAM <<'JQ'
def ts: fromdateiso8601;
# Local (Sydney) wall time. The zone label comes from the UTC offset, not %Z:
# jq 1.7 prints AEST for a daylight-saving instant, jq 1.8 prints AEDT.
def aedt: . as $t | (($t | localtime | mktime) - $t) as $offset
  | ($t | localtime | strftime("%Y-%m-%d %H:%M")) + " "
    + (if $offset == 39600 then "AEDT" elif $offset == 36000 then "AEST" else "UTC+" + ($offset / 3600 | tostring) end);
def day: localtime | strftime("%Y-%m-%d");
def failed: IN("failure", "timed_out", "startup_failure");
def mins($seconds): ($seconds / 60 | floor);
def closes_in: [scan("(?i)\\bclos(?:es|ed|e)\\s+(?:([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+))?#([0-9]+)")
  | {repo: (.[0] // $repo), n: .[1]}];
def reverted_shas: [scan("This reverts commit ([0-9a-fA-F]{7,40})") | .[0] | ascii_downcase];
def short: .[0:7];
# The waiver a SHA falls under, if any: a waiver is a prefix of the full SHA.
def waiver_for($sha): first($waivers[] | select(. as $w | $sha | startswith($w.sha))) // null;
# One line per head: its failed earlier attempts, "CI attempt 1 failure".
def rerun_lines: group_by(.head_sha)
  | map("  " + (.[0].head_sha | short) + " run " + (map(.created_at | ts) | min | aedt) + ": "
        + (map(.name + " attempt \(.attempt) " + .conclusion) | join(", ")) + " -> green on re-run");
def ref_name: if .repo == $repo then "#" + .n else .repo + "#" + .n end;

# Push-triggered main runs per head SHA. A cancelled run says nothing (a newer
# push cancels it), so it is dropped.
($runs | map(select(.conclusion != "cancelled"))
  | group_by(.head_sha)
  | map({sha: .[0].head_sha,
         created: (map(.created_at | ts) | min),
         done: (map(.updated_at | ts) | max),
         state: (if any(.[]; .conclusion | failed) then "red"
                 elif any(.[]; .status != "completed") then "pending"
                 elif any(.[]; .conclusion == "success") then "green"
                 else "none" end)})) as $heads
| ($heads | map({(.sha): .}) | add // {}) as $by_sha

| ([$activity[]
    | select((.activity_type | IN("push", "pr_merge"))
        and ((.actor.type // "") != "Bot")
        and ((.actor.login // "") | test("\\[bot\\]$|^semantic-release-bot$") | not)
        and (.timestamp | ts) >= $since)]
   | sort_by(.timestamp)
   | map(. + {t: (.timestamp | ts), msgs: ($detail[.after] // []), state: ($by_sha[.after].state // "none")})) as $pushes

| ([$pushes[].msgs[] | closes_in[] | ref_name] | unique | sort_by(split("#") | .[-1] | tonumber)) as $closes
| ($pushes | map(select(.state == "red" and waiver_for(.after) == null))) as $red_pushes
| ($pushes | map(select(.state == "red" and waiver_for(.after) != null))) as $waived_red_pushes
| ([$pushes[].msgs[] | select(test("This reverts commit [0-9a-fA-F]{7,40}"))] | length) as $revert_count

| ($red_pushes | map(. as $p
    | ([$heads[] | select(.state == "green" and .sha != $p.after and .created > $p.t)] | sort_by(.done) | first) as $green
    | ([$pushes[] | select(.t > $p.t and any(.msgs[]; reverted_shas | any(. as $r | $p.after | startswith($r))))] | sort_by(.t) | first) as $revert
    | ([(if $green then {at: $green.done, how: ("green " + ($green.sha | short))} else empty end),
        (if $revert then {at: $revert.t, how: ("reverted by " + ($revert.after | short))} else empty end)]
       | sort_by(.at) | first) as $fix
    | {sha: $p.after, t: $p.t,
       open: ($fix == null),
       how: ($fix.how // "STILL RED"),
       minutes: (if $fix then mins($fix.at - $p.t) else mins($now - $p.t) end)}
    | . + {over: (.minutes > 30)})) as $reds

# Re-run-hidden reds on main: a head with a failed earlier attempt whose newest runs did not fail.
# A head already red through another run is counted once, as a red.
| ($attempt_fails | map(select(.kind == "main" and (($by_sha[.head_sha].state // "none") != "red")))) as $hidden_main_all
| ($hidden_main_all | map(select(waiver_for(.head_sha) == null))) as $hidden_main
| ($hidden_main_all | map(select(waiver_for(.head_sha) != null))) as $waived_hidden_main
| ($attempt_fails | map(select(.kind == "deploy"))) as $hidden_deploy_all
| ($hidden_deploy_all | map(select(waiver_for(.head_sha) == null))) as $hidden_deploy
| ($hidden_deploy_all | map(select(waiver_for(.head_sha) != null))) as $waived_hidden_deploy
| ($hidden_main | map(.head_sha) | unique) as $hidden_main_shas
| (if $rerun_mode == "count"
   then $pushes | map(select(. as $p | $p.state != "red" and waiver_for($p.after) == null and ($hidden_main_shas | index($p.after)) != null))
   else [] end) as $counted_hidden_pushes

# A red revert of an earlier counted red head folds into that incident for the 3-reds/4-reds
# pause guards, so revert-first does not double-count one incident (example_conf#1799).
| (($red_pushes + $counted_hidden_pushes) | sort_by(.t)
   | reduce .[] as $p ({kept: [], folded: {}};
       ([.kept[] | . as $orig | select($orig.t < $p.t
         and any($p.msgs[]; reverted_shas | any(. as $r | ($orig.after | ascii_downcase) | startswith($r))))] | first) as $orig
       | if $orig then .folded[$p.after] = $orig.after
         else .kept += [$p] end)) as $red_fold
| $red_fold.kept as $counted_reds
| $red_fold.folded as $folded_reverts

| ($counted_reds | group_by(.t | day) | map({day: (.[0].t | day), n: length, reds: sort_by(.t)})) as $red_days
# 3 reds in one Sydney day is a soft pause; a 4th is the hard one (example_conf#1456).
| ($red_days | map(select(.n >= 4)) | first) as $hard_day
| ($red_days | map(select(.n == 3)) | first) as $soft_day
# What the soft pause allows is one more push that day: the pushes after the 3rd red, a revert left out.
| (if $soft_day then ($pushes | map(select(.t > $soft_day.reds[2].t and (.t | day) == $soft_day.day
      and (any(.msgs[]; test("This reverts commit [0-9a-fA-F]{7,40}")) | not))) | length) else 0 end) as $soft_pushes
| ($force | map(select(.ref == "refs/heads/main" and (.timestamp | ts) >= $since))) as $all_forces
| ($all_forces | map(select(waiver_for(.after) == null)) | length) as $force_count
| ($all_forces | map(select(waiver_for(.after) != null))) as $waived_forces
# Only the newest completed run of each workflow is judged (example_conf#1705): a
# later green run supersedes an earlier failure. A cancelled or still-running run
# says nothing yet, so it neither fails nor supersedes.
| ($deploy_runs
    | map(select((.created_at | ts) >= $since and .status == "completed" and .conclusion != "cancelled"))
    | group_by(.workflow_id // .path // .name)
    | map(sort_by(.created_at | ts) | last)
    | map(select(.conclusion | failed))) as $all_deploy_failures
| ($all_deploy_failures | map(select(waiver_for(.head_sha) == null))) as $deploy_failures

# One line per waiver: what it took out of the checks.
| ($waivers | map(. as $w
    | ($waived_red_pushes | map(select(.after | startswith($w.sha))) | length) as $red_n
    | ($all_deploy_failures | map(select(.head_sha | startswith($w.sha))) | length) as $fail_n
    | ($waived_forces | map(select(.after | startswith($w.sha))) | length) as $force_n
    | (($waived_hidden_main + $waived_hidden_deploy) | map(select(.head_sha | startswith($w.sha)) | .head_sha) | unique | length) as $rerun_n
    | ([ (if $red_n > 0 then "\($red_n) red push" + (if $red_n > 1 then "es" else "" end) else empty end),
         (if $force_n > 0 then "\($force_n) force-push" + (if $force_n > 1 then "es" else "" end) else empty end),
         (if $fail_n > 0 then "\($fail_n) failed deploy run" + (if $fail_n > 1 then "s" else "" end) else empty end),
         (if $rerun_n > 0 then "\($rerun_n) re-run red" + (if $rerun_n > 1 then "s" else "" end) else empty end) ]) as $hit
    | "  " + ($w.sha | short) + " " + (if $w.reason == "" then "no reason given" else $w.reason end)
      + " -> " + (if ($hit | length) > 0 then "left out: " + ($hit | join(", ")) else "matched nothing in the window" end))) as $waiver_lines

| ($pushes | length) as $n
| ($red_pushes | length) as $r
| ($closes | length) as $close_count
| (if $n == 0 then "n/a" else "\(($r * 100 / $n) | round)%" end) as $rate

| ([ (if $force_count > 0 then "force-push" else empty end),
     (if ($deploy_failures | length) > 0 then "broken-deploy" else empty end),
     (if $hard_day then "4-reds-in-one-day " + $hard_day.day else empty end) ]) as $fails
| (if ($fails | length) > 0 then {line: ("HEALTH: fail " + $fails[0]), exit: 1}
   elif $soft_day then {line: ("HEALTH: soft 3-reds-in-one-day " + $soft_day.day), exit: 3}
   else {line: "HEALTH: ok", exit: 0} end) as $verdict

| {exit: $verdict.exit,
   text: ([
     "Trunk health: " + $repo,
     "window: since " + ($since | aedt) + ", now " + ($now | aedt),
     "merges to main (non-bot): \($n)"]
     + ($pushes | map("  " + (.t | aedt) + " " + (.after | short) + " " + .actor.login + " " + (if .state == "none" then "no-run" else .state end)
         + (([.msgs[] | closes_in[] | ref_name] | unique | sort_by(split("#") | .[-1] | tonumber)) as $c | if ($c | length) > 0 then " closes " + ($c | join(" ")) else "" end)))
     + ["issues closed: \($close_count)" + (if $close_count > 0 then " (" + ($closes | join(", ")) + ")" else "" end),
        "red-on-push: \($r)/\($n) = \($rate)"]
     + (if ($reds | length) > 0 then ["reds:"] + ($reds | map("  red " + (.sha | short) + " pushed " + (.t | aedt) + " -> "
         + (if .open then "STILL RED" else .how end) + " after \(.minutes)m" + (if .over then " OVER 30m" else "" end)
         + (if $folded_reverts[.sha] then " (revert of " + ($folded_reverts[.sha] | short) + ", folded)" else "" end))) else [] end)
     + ["re-run reds (a failed attempt, green on re-run): \($hidden_main_shas | length)"]
     + ($hidden_main | rerun_lines)
     + (if ($hidden_main_shas | length) > 0
        then [if $rerun_mode == "count" then "  (counted toward the reds of one day: HEALTH_RERUN_REDS=count)"
              else "  (report only: HEALTH_RERUN_REDS=count counts them toward the reds of one day)" end]
        else [] end)
     + ["reverts: \($revert_count)",
        "force-pushes to main: \($force_count)",
        "deploy-run failures: \($deploy_failures | length)",
        "deploy-run re-run reds (a failed attempt, green on re-run): \($hidden_deploy | map(.head_sha) | unique | length)"]
     + ($hidden_deploy | rerun_lines)
     + (if $soft_day then ["merges since the 3rd red (reverts left out): \($soft_pushes)"] else [] end)
     + (if ($waiver_lines | length) > 0 then ["waived:"] + $waiver_lines else [] end)
     + [$verdict.line] | join("\n"))}
JQ

result=$(TZ=Australia/Sydney jq -n \
  --arg repo "$repo" \
  --argjson since "$since_epoch" --argjson now "$now_epoch" \
  --slurpfile activity_file "$tmp/activity.json" --slurpfile force_file "$tmp/force.json" \
  --slurpfile runs_file "$tmp/runs.json" --slurpfile deploy_runs_file "$tmp/deploy-runs.json" \
  --slurpfile detail_file "$tmp/detail.json" --slurpfile waivers_file "$tmp/waivers.jsonl" \
  --slurpfile attempt_fails_file "$tmp/attempt-fails.jsonl" --arg rerun_mode "$rerun_mode" \
  "\$activity_file[0] as \$activity | \$force_file[0] as \$force | \$runs_file[0] as \$runs
   | \$deploy_runs_file[0] as \$deploy_runs | \$detail_file[0] as \$detail | \$waivers_file as \$waivers
   | \$attempt_fails_file as \$attempt_fails
   | ${PROGRAM}") || die "could not compute the report"

jq -r '.text' <<<"$result"
exit "$(jq -r '.exit' <<<"$result")"
