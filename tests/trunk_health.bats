load test_helper.bash

# scripts/trunk-health.sh is the standing health check on a trunk repo: the three auto-pause guards
# (example_conf#1013, #1017). gh is a stub: each GitHub endpoint answers from a
# fixture file in $STUB, so no test reaches GitHub. HEALTH_NOW pins the clock.
#
# Fixture clock: the window starts 2026-11-02T00:00:00Z (11:00 AEDT) and "now" is
# three days later unless a test moves it.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/trunk-health.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB/bin"
  export PATH="$STUB/bin:$PATH"
  export HEALTH_NOW="2026-11-05T00:00:00Z"
  export HEALTH_WAIVERS_FILE=
  SINCE="2026-11-02T00:00:00Z"

  cat >"$STUB/bin/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/gh-calls.txt"
answer() {
  if [ -f "$STUB/\$1" ]; then cat "$STUB/\$1"; else printf '%s' "\$2"; fi
  exit "\$(cat "$STUB/\$1.rc" 2>/dev/null || echo 0)"
}
[ "\$1" = api ] || { echo "unexpected gh call: \$*" >&2; exit 99; }
case "\$*" in
  *activity*activity_type=force_push*) answer force '[]' ;;
  *activity*) answer activity '[]' ;;
  *repos/*/commits*) answer commits '[]' ;;
  *compare/*) path="\${*##*compare/}"; answer "compare-\${path##*...}" '{"commits":[]}' ;;
  *actions/runs/*/attempts/*) all="\$*"; path="\${all##*actions/runs/}"; answer "attempt-\${path%%/*}-\${path##*attempts/}" '{}' ;;
  *actions/runs*branch=deploy*) answer deploy-runs '{"workflow_runs":[]}' ;;
  *actions/runs*) answer runs '{"workflow_runs":[]}' ;;
esac
echo "unexpected gh call: \$*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"
  export GH_BIN="$STUB/bin/gh"
}

teardown() {
  teardown_fake_home
}

# --- fixture builders -------------------------------------------------------

sha() { printf '%s' "$1" | sha1sum | cut -c1-40; }

append() { # file jq-expression-adding-an-element, default empty array
  local file="$STUB/$1" expr="$2"
  [ -f "$file" ] || echo '[]' >"$file"
  jq "$expr" "$file" >"$file.new" && mv "$file.new" "$file"
}

# push NAME TIMESTAMP [ACTOR] [TYPE]: an activity entry on main. TYPE defaults to
# push, ACTOR to a human; a name ending [bot] is a Bot.
push() {
  local name="$1" ts="$2" actor="${3:-alice}" type="${4:-push}" kind=User
  [[ "$actor" == *"[bot]" ]] && kind=Bot
  append activity ". + [{id: 1, before: \"$(sha "before-$name")\", after: \"$(sha "$name")\", ref: \"refs/heads/main\", timestamp: \"$ts\", activity_type: \"$type\", actor: {login: \"$actor\", type: \"$kind\"}}]"
}

force_push() { # TIMESTAMP [REF] [NAME]: NAME seeds the pushed head, default a
  append force ". + [{before: \"$(sha b)\", after: \"$(sha "${3:-a}")\", ref: \"${2:-refs/heads/main}\", timestamp: \"$1\", activity_type: \"force_push\", actor: {login: \"alice\", type: \"User\"}}]"
}

# commits NAME MESSAGE...: what `compare before...after` returns for the push.
commits() {
  local name="$1"
  shift
  local msgs
  msgs=$(printf '%s\n' "$@" | jq -R . | jq -s .)
  jq -n --argjson msgs "$msgs" --arg sha "$(sha "$name")" \
    '{commits: [$msgs[] | {sha: $sha, commit: {message: .}}]}' >"$STUB/compare-$(sha "$name")"
}

# ci NAME CONCLUSION CREATED UPDATED [WORKFLOW]: a push-triggered run on the
# push's head. CONCLUSION "pending" means still running.
ci() {
  local name="$1" conclusion="$2" created="$3" updated="$4" workflow="${5:-CI}" status=completed concl="\"$2\""
  if [ "$conclusion" = pending ]; then status=in_progress concl=null; fi
  append runs ". + [{name: \"$workflow\", head_sha: \"$(sha "$name")\", event: \"push\", status: \"$status\", conclusion: $concl, created_at: \"$created\", run_started_at: \"$created\", updated_at: \"$updated\"}]"
}

# deploy_run NAME CONCLUSION CREATED UPDATED [WORKFLOW]: a push-triggered run on
# the deploy branch, at the head SHA the promotion moved it to (a main SHA).
deploy_run() {
  local name="$1" conclusion="$2" created="$3" updated="$4" workflow="${5:-Deploy}" status=completed concl="\"$2\""
  if [ "$conclusion" = pending ]; then status=in_progress concl=null; fi
  append deploy-runs ". + [{name: \"$workflow\", head_sha: \"$(sha "$name")\", head_branch: \"deploy\", event: \"push\", status: \"$status\", conclusion: $concl, created_at: \"$created\", run_started_at: \"$created\", updated_at: \"$updated\"}]"
}

# Runs are stored as the endpoint shapes them.
finish_fixtures() {
  local f
  for f in runs deploy-runs; do
    [ -f "$STUB/$f" ] && jq 'if type == "array" then {workflow_runs: .} else . end' "$STUB/$f" >"$STUB/$f.new" && mv "$STUB/$f.new" "$STUB/$f"
  done
  return 0
}

report() {
  finish_fixtures
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
}

# green_push NAME TIMESTAMP [CLOSES]: a human push, a successful run 20s later
# that finishes after 3 minutes, and Closes #N when given.
green_push() {
  local name="$1" ts="$2" closes="${3:-}"
  push "$name" "$ts"
  if [ -n "$closes" ]; then commits "$name" "feat: $name" "Closes #$closes"; else commits "$name" "feat: $name"; fi
  local start end
  start=$(date -u -d "$ts + 20 seconds" +%FT%TZ)
  end=$(date -u -d "$ts + 3 minutes" +%FT%TZ)
  ci "$name" success "$start" "$end"
}

red_push() { # NAME TIMESTAMP
  push "$1" "$2"
  commits "$1" "fix: $1"
  ci "$1" failure "$(date -u -d "$2 + 20 seconds" +%FT%TZ)" "$(date -u -d "$2 + 2 minutes" +%FT%TZ)"
}

last_line() { tail -n 1 <<<"$output"; }

# --- verdicts ---------------------------------------------------------------

@test "ok: green direct pushes counted with the issues they close" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 6
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"merges to main (non-bot): 2"* ]]
  [[ "$output" == *"issues closed: 2 (#5, #6)"* ]]
  [[ "$output" == *"red-on-push: 0/2 = 0%"* ]]
  [[ "$output" == *"force-pushes to main: 0"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "closes are unique, numerically ordered, and a cross-repo Closes keeps its repo" {
  push c1 2026-11-02T01:00:00Z
  commits c1 "feat: a

Refs #3
Closes #10" "feat: b

Closes #9
Closes deanjstone/example_conf#1017"
  ci c1 success 2026-11-02T01:00:20Z 2026-11-02T01:03:00Z
  push c2 2026-11-02T02:00:00Z
  commits c2 "feat: c

Closes #9"
  ci c2 success 2026-11-02T02:00:20Z 2026-11-02T02:03:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"issues closed: 3 (#9, #10, deanjstone/example_conf#1017)"* ]]
}

@test "bot pushes are not merges, and a green PR merge is (example_conf#1778)" {
  push m1 2026-11-02T01:00:00Z alice pr_merge
  push r1 2026-11-02T01:01:00Z "github-actions[bot]"
  push r2 2026-11-02T01:01:10Z "semantic-release-bot"
  ci m1 success 2026-11-02T01:00:05Z 2026-11-02T01:03:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"merges to main (non-bot): 1"* ]]
  [[ "$output" == *"red-on-push: 0/1 = 0%"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "a red main after a PR merge is a red, open until a green run (example_conf#1778)" {
  push m1 2026-11-02T01:00:00Z alice pr_merge
  commits m1 "fix: m1"
  ci m1 failure 2026-11-02T01:00:20Z 2026-11-02T01:03:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 1/1 = 100%"* ]]
  [[ "$output" == *"STILL RED"* ]]
}

@test "a red PR merge is fixed by the revert PR's merge (example_conf#1778)" {
  push m1 2026-11-02T01:00:00Z alice pr_merge
  commits m1 "fix: m1"
  ci m1 failure 2026-11-02T01:00:20Z 2026-11-02T01:03:00Z
  push rv 2026-11-02T01:10:00Z alice pr_merge
  commits rv "revert: m1

This reverts commit $(sha m1)."
  report
  [[ "$output" == *"reverted by $(sha rv | cut -c1-7)"* ]]
  [[ "$output" == *"reverts: 1"* ]]
}

@test "3 red PR merges in one Sydney day are the soft pause, and merges since the 3rd are counted" {
  for n in 1 2 3; do
    push "m$n" "2026-11-02T0${n}:00:00Z" alice pr_merge
    commits "m$n" "fix: m$n"
    ci "m$n" failure "2026-11-02T0${n}:00:20Z" "2026-11-02T0${n}:03:00Z"
  done
  push m4 2026-11-02T04:00:00Z alice pr_merge
  commits m4 "fix: m4"
  ci m4 success 2026-11-02T04:00:20Z 2026-11-02T04:03:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" == *"merges since the 3rd red (reverts left out): 1"* ]]
}

@test "times are in AEDT, labelled" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  [[ "$output" == *"2026-11-02 12:00 AEDT"* ]]
  [[ "$output" == *"since 2026-11-02 11:00 AEDT"* ]]
}

@test "a standard-time instant is labelled AEST" {
  export HEALTH_NOW="2026-06-12T00:00:00Z"
  SINCE="2026-06-08T00:00:00Z"
  green_push w1 2026-06-09T10:13:00Z 5
  report
  [[ "$output" == *"2026-06-09 20:13 AEST"* ]]
}

@test "no end state: 20 closes or 14 days never turn the verdict into a success or a closes fail" {
  export HEALTH_NOW="2026-11-16T00:00:00Z"
  local i
  for i in $(seq 1 20); do
    green_push "c$i" "2026-11-02T$(printf '%02d' $((i + 1))):00:00Z" "$i"
  done
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"issues closed: 20"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "no end state: few closes after 14 days is not a fail" {
  export HEALTH_NOW="2026-11-16T00:00:00Z"
  green_push c1 2026-11-02T01:00:00Z 1
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "no end state: a high red rate on its own is not a fail, only the three guards pause" {
  export HEALTH_NOW="2026-11-16T00:00:00Z"
  local i
  for i in 1 2 3 4; do
    red_push "bad$i" "2026-11-0$((i + 2))T05:00:00Z"
    green_push "fix$i" "2026-11-0$((i + 2))T05:10:00Z"
  done
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 4/8 = 50%"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "the report is a health check, not a trial: no trial wording, no day-14 window" {
  green_push c1 2026-11-02T01:00:00Z 1
  report
  [[ "$output" == "Trunk health: "* ]]
  [[ "$output" != *"of 14 days"* && "$output" != *[Tt]rial* ]]
}

# --- fail conditions --------------------------------------------------------

@test "fail: a force-push to main" {
  green_push c1 2026-11-02T01:00:00Z 5
  force_push 2026-11-03T02:00:00Z
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"force-pushes to main: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail force-push" ]
}

@test "a force-push outside the window or to another branch is ignored" {
  green_push c1 2026-11-02T01:00:00Z 5
  force_push 2026-10-01T02:00:00Z
  force_push 2026-11-03T02:00:00Z refs/heads/feat/x
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"force-pushes to main: 0"* ]]
}

@test "fail: a deploy-push run that failed is a broken deploy" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy-run failures: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "a timed-out or startup-failed deploy-push run is a broken deploy too" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 timed_out 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "the deploy runs are read from the deploy branch's push runs" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  [ "$status" -eq 0 ]
  grep -q "actions/runs?branch=deploy&event=push" "$STUB/gh-calls.txt"
}

@test "nothing reads releases: a repo's tags no longer decide health" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  ! grep -q "releases" "$STUB/gh-calls.txt"
}

@test "a failed deploy-push run does not make its main push red" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [[ "$output" == *"red-on-push: 0/1 = 0%"* ]]
}

@test "a green deploy-push run is not a failure" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 success 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "a cancelled deploy-push run is not a failure (a newer promotion replaced it)" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 cancelled 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "a failed deploy-push run from before the window is ignored" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 failure 2026-10-20T02:00:25Z 2026-10-20T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
}

@test "a red main head that deployed green is a red push, not a broken deploy" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_run bad success 2026-11-02T01:00:25Z 2026-11-02T01:05:00Z
  green_push fix 2026-11-02T01:10:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

# Only the newest completed deploy-push run per workflow is judged, so a later
# green run supersedes an earlier failure (example_conf#1705: five repos paused
# on failures a green deploy had already replaced).

@test "a failed deploy-push run superseded by a later green run of the same workflow is not a broken deploy" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  deploy_run c2 success 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "the supersede holds whatever order the runs come back in" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  deploy_run c2 success 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
}

@test "fail: a green deploy-push run followed by a failed one is a broken deploy" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  deploy_run c1 success 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  deploy_run c2 failure 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy-run failures: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "fail: a green run of another workflow does not supersede a failed deploy run" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z Deploy
  deploy_run c2 success 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z "Deploy docs"
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy-run failures: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "fail: a cancelled or still-running later run does not supersede a failed deploy run" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  green_push c3 2026-11-04T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  deploy_run c2 cancelled 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z
  deploy_run c3 pending 2026-11-04T02:00:25Z 2026-11-04T02:02:00Z
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy-run failures: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "each workflow is judged on its own newest run: one superseded, one still failing" {
  green_push c1 2026-11-02T01:00:00Z 5
  green_push c2 2026-11-03T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z Deploy
  deploy_run c2 success 2026-11-03T02:00:25Z 2026-11-03T02:02:00Z Deploy
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z "Deploy docs"
  report
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy-run failures: 1"* ]]
}

@test "soft: 3 reds in one Sydney day is a soft pause, exit 3, not a fail" {
  red_push b1 2026-11-02T01:00:00Z
  green_push g1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T02:00:00Z
  green_push g2 2026-11-02T02:10:00Z
  red_push b3 2026-11-02T03:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" == *"merges since the 3rd red (reverts left out): 0"* ]]
}

@test "soft: the report counts the pushes made since the 3rd red, a revert left out" {
  red_push b1 2026-11-02T01:00:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  push rv 2026-11-02T03:30:00Z
  commits rv "revert: b3

This reverts commit $(sha b3)."
  ci rv success 2026-11-02T03:30:20Z 2026-11-02T03:33:00Z
  green_push g3 2026-11-02T04:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" == *"merges since the 3rd red (reverts left out): 1"* ]]
}

@test "fail: a 4th red in the same Sydney day is the hard pause" {
  red_push b1 2026-11-02T01:00:00Z
  green_push g1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T02:00:00Z
  green_push g2 2026-11-02T02:10:00Z
  red_push b3 2026-11-02T03:00:00Z
  green_push g3 2026-11-02T03:10:00Z
  red_push b4 2026-11-02T04:00:00Z
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail 4-reds-in-one-day 2026-11-02" ]
}

@test "soft: a force-push or a broken deploy still fails hard beside 3 reds" {
  red_push b1 2026-11-02T01:00:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  force_push 2026-11-02T04:00:00Z
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail force-push" ]
}

@test "3 reds across two Sydney days are not 3 reds in one day" {
  # 12:30Z on the 2nd is 23:30 AEDT the 2nd; 13:30Z is 00:30 AEDT the 3rd.
  red_push b1 2026-11-02T01:00:00Z
  green_push g1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T12:30:00Z
  green_push g2 2026-11-02T12:40:00Z
  red_push b3 2026-11-02T13:30:00Z
  green_push g3 2026-11-02T13:40:00Z
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

# --- reds -------------------------------------------------------------------

@test "a red fixed by the next green run reports the minutes to green" {
  red_push bad 2026-11-02T01:00:00Z
  green_push fix 2026-11-02T01:20:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 1/2 = 50%"* ]]
  [[ "$output" == *"red $(sha bad | cut -c1-7) pushed 2026-11-02 12:00 AEDT -> green $(sha fix | cut -c1-7) after 23m"* ]]
  [[ "$output" != *"OVER 30m"* ]]
}

@test "a red fixed after 30 minutes is flagged, and that is a warning, not a fail" {
  red_push bad 2026-11-02T01:00:00Z
  green_push fix 2026-11-02T01:40:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"after 43m OVER 30m"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "a red fixed by a revert is resolved at the revert push" {
  red_push bad 2026-11-02T01:00:00Z
  push rev 2026-11-02T01:08:00Z
  commits rev "Revert \"fix: bad\"

This reverts commit $(sha bad)."
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"-> reverted by $(sha rev | cut -c1-7) after 8m"* ]]
  [[ "$output" == *"reverts: 1"* ]]
}

@test "a red with no green or revert yet is open and flagged once past 30 minutes" {
  export HEALTH_NOW="2026-11-02T01:50:00Z"
  red_push bad 2026-11-02T01:00:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"-> STILL RED after 50m OVER 30m"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "a pending run is neither red nor green" {
  push p1 2026-11-02T01:00:00Z
  commits p1 "feat: p1"
  ci p1 pending 2026-11-02T01:00:20Z 2026-11-02T01:00:30Z
  report
  [[ "$output" == *"red-on-push: 0/1 = 0%"* ]]
  [[ "$output" == *"pending"* ]]
}

# --- errors -----------------------------------------------------------------

@test "usage errors exit 2 with no HEALTH line" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" deanjstone/frontend
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" frontend "$SINCE"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" deanjstone/frontend "not a date"
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "a GitHub read that fails exits 2, never a HEALTH verdict" {
  green_push c1 2026-11-02T01:00:00Z 5
  echo 1 >"$STUB/force.rc"
  report
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

# --- waivers (example_conf#1099) --------------------------------------------
# An owner ruling can waive a SHA: it leaves the reds, the red-fix-within-30m,
# the 3-reds-in-a-day and the broken-deploy checks, and the report lists it
# under `waived:` so nothing is hidden. The window counts (pushes, rate
# denominator) are unchanged.

waived_report() { # args for the script after the two positionals
  finish_fixtures
  run bash "$SCRIPT" deanjstone/frontend "$SINCE" "$@"
}

# A red head whose promotion then failed to deploy, and a late green.
red_deploy_fixture() {
  red_push bad 2026-11-02T01:00:00Z
  deploy_run bad failure 2026-11-02T01:00:25Z 2026-11-02T01:05:00Z
  green_push fix 2026-11-02T02:50:00Z
}

@test "waive: a waived red is out of the reds, the rate and the broken-deploy check, and listed" {
  red_deploy_fixture
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
  waived_report --waive "$(sha bad | cut -c1-7):owner ruled it out on #1020"
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 0/2 = 0%"* ]]
  [[ "$output" != *"OVER 30m"* ]]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [[ "$output" == *"waived:"* ]]
  [[ "$output" == *"$(sha bad | cut -c1-7)"*"owner ruled it out on #1020"* ]]
  [[ "$output" == *"1 red push"* ]]
  [[ "$output" == *"1 failed deploy run"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "waive: the flag may come before the positionals and repeats" {
  red_push b1 2026-11-02T01:00:00Z
  red_push b2 2026-11-02T01:30:00Z
  finish_fixtures
  run bash "$SCRIPT" --waive "$(sha b1)" deanjstone/frontend --waive "$(sha b2):second" "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 0/2 = 0%"* ]]
  [[ "$output" == *"second"* ]]
  [[ "$output" == *"no reason given"* ]]
}

@test "waive: an unwaived red still counts and still trips the 3-reds-in-a-day rule" {
  red_push b1 2026-11-02T01:00:00Z
  green_push g1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T02:00:00Z
  green_push g2 2026-11-02T02:10:00Z
  red_push b3 2026-11-02T03:00:00Z
  green_push g3 2026-11-02T03:10:00Z
  waived_report --waive "$(sha b1 | cut -c1-7):ruled out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 2/6 = 33%"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
  waived_report --waive "$(sha g1 | cut -c1-7):not a red"
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
}

@test "waive: a waiver does not hide a different head's failed deploy" {
  red_deploy_fixture
  green_push other 2026-11-02T03:00:00Z
  waived_report --waive "$(sha other | cut -c1-7):unrelated"
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail broken-deploy" ]
}

@test "waive: a failed deploy run on a waived head is excluded and listed" {
  green_push c1 2026-11-02T01:00:00Z 5
  deploy_run c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:02:00Z
  waived_report --waive "$(sha c1 | cut -c1-7):deploy flake, rerun ok"
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [[ "$output" == *"1 failed deploy run"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "waive: a waiver that matches nothing in the window is listed as such, not an error" {
  green_push c1 2026-11-02T01:00:00Z 5
  waived_report --waive "abcdef1:old ruling"
  [ "$status" -eq 0 ]
  [[ "$output" == *"abcdef1"*"old ruling"*"matched nothing"* ]]
}

# An owner resume of a force-push (example_conf#1575): the owner's "resume <repo>" is kept as a waiver
# of the force-push's head, so a fresh tick session reads it from the file instead of re-pausing.

@test "waive: a waived force-push is out of the fail verdict and listed" {
  green_push c1 2026-11-02T01:00:00Z 5
  force_push 2026-11-03T02:00:00Z refs/heads/main scrub
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail force-push" ]
  waived_report --waive "$(sha scrub | cut -c1-7):owner resume 21 Nov"
  [ "$status" -eq 0 ]
  [[ "$output" == *"force-pushes to main: 0"* ]]
  [[ "$output" == *"waived:"* ]]
  [[ "$output" == *"$(sha scrub | cut -c1-7)"*"owner resume 21 Nov"*"1 force-push"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "waive: a different, later force-push still fails after a waived one" {
  green_push c1 2026-11-02T01:00:00Z 5
  force_push 2026-11-03T02:00:00Z refs/heads/main scrub
  force_push 2026-11-03T05:00:00Z refs/heads/main second
  waived_report --waive "$(sha scrub | cut -c1-7):owner resume"
  [ "$status" -eq 1 ]
  [[ "$output" == *"force-pushes to main: 1"* ]]
  [ "$(last_line)" = "HEALTH: fail force-push" ]
}

@test "waive: a force-push waiver in the waivers file applies with no flag, to either owner name" {
  green_push c1 2026-11-02T01:00:00Z 5
  force_push 2026-11-03T02:00:00Z refs/heads/main scrub
  finish_fixtures
  printf 'deanjstone/frontend %s owner resume\n' "$(sha scrub)" >"$HOME/waivers.txt"
  HEALTH_WAIVERS_FILE="$HOME/waivers.txt" run bash "$SCRIPT" acme-org/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 force-push"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "waive: a malformed SHA exits 2 with no HEALTH line" {
  green_push c1 2026-11-02T01:00:00Z 5
  waived_report --waive "nothex1:why"
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
  waived_report --waive "abc12:too short"
  [ "$status" -eq 2 ]
  waived_report --waive ""
  [ "$status" -eq 2 ]
  waived_report --waive
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "waive: an unknown option exits 2" {
  waived_report --bogus
  [ "$status" -eq 2 ]
}

@test "waive: no waiver means no waived heading" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  [[ "$output" != *"waived"* ]]
}

# The waivers file: `owner/repo sha reason`, one per line, read by default from
# envs/hstb/afk/trunk-waivers.txt next to the script (HEALTH_WAIVERS_FILE moves it).

@test "waivers file: applies this repo's lines, skips other repos, comments and blanks" {
  red_push bad 2026-11-02T01:00:00Z
  red_push other 2026-11-02T01:30:00Z
  green_push fix 2026-11-02T01:40:00Z
  cat >"$HOME/waivers.txt" <<EOF
# owner rulings
deanjstone/frontend $(sha bad | cut -c1-7) owner ruled it out on #1020

deanjstone/other-repo $(sha other | cut -c1-7) not this repo
EOF
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 1/3 = 33%"* ]]
  [[ "$output" == *"owner ruled it out on #1020"* ]]
  [[ "$output" != *"not this repo"* ]]
}

@test "waivers file: a repo that moved to acme-org keeps its waivers, under either owner (example_conf#1479)" {
  red_push bad 2026-11-02T01:00:00Z
  red_push other 2026-11-02T01:30:00Z
  green_push fix 2026-11-02T01:40:00Z
  cat >"$HOME/waivers.txt" <<EOF
acme-org/frontend $(sha bad | cut -c1-7) ruled out under the new owner
acme-org/other-repo $(sha other | cut -c1-7) a different repo
EOF
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 1/3 = 33%"* ]]
  [[ "$output" == *"ruled out under the new owner"* ]]
  [[ "$output" != *"a different repo"* ]]
  run bash "$SCRIPT" acme-org/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ruled out under the new owner"* ]]
}

@test "waivers file: example_conf renamed to config keeps its waivers, under either name (example_conf#1405)" {
  # shellcheck disable=SC1090 # the function alone, read out of the lib the loader lives in
  source <(sed -n '/^waivers_repo_key() {/,/^}/p' "$REPO_ROOT/hooks/waivers-lib.sh")
  want="$(waivers_repo_key acme-org/config)"
  for name in acme-org/example_conf deanjstone/example_conf deanjstone/config; do
    [ "$(waivers_repo_key "$name")" = "$want" ]
  done
  [ "$(waivers_repo_key acme-org/example_conf-web)" != "$want" ]
}

@test "waivers file: file and flag waivers combine" {
  red_push b1 2026-11-02T01:00:00Z
  red_push b2 2026-11-02T01:30:00Z
  echo "deanjstone/frontend $(sha b1 | cut -c1-7) from file" >"$HOME/waivers.txt"
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  waived_report --waive "$(sha b2 | cut -c1-7):from flag"
  [ "$status" -eq 0 ]
  [[ "$output" == *"red-on-push: 0/2 = 0%"* ]]
  [[ "$output" == *"from file"* ]]
  [[ "$output" == *"from flag"* ]]
}

@test "waivers file: a malformed line exits 2 naming the line" {
  green_push c1 2026-11-02T01:00:00Z 5
  printf 'deanjstone/frontend nothex1 why\n' >"$HOME/waivers.txt"
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 2 ]
  [[ "$output" == *"line 1"* ]]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "waivers file: a malformed line for another repo does not stop this repo's check (example_conf#1752)" {
  red_push bad 2026-11-02T01:00:00Z
  green_push fix 2026-11-02T01:40:00Z
  cat >"$HOME/waivers.txt" <<EOF
deanjstone/other-repo nothex1 a typo in another repo's line
deanjstone/other-repo
deanjstone/frontend $(sha bad | cut -c1-7) owner ruled it out
EOF
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"HEALTH: ok"* ]]
  [[ "$output" == *"owner ruled it out"* ]]
}

@test "waivers file: a line with no readable repo is skipped with a warning, not a pause for every repo (example_conf#1752)" {
  green_push c1 2026-11-02T01:00:00Z 5
  printf 'not-a-repo %s why\n' "$(sha c1 | cut -c1-7)" >"$HOME/waivers.txt"
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"HEALTH: ok"* ]]
  [[ "$output" == *"line 1"* ]]
  [[ "$output" == *"skipped"* ]]
}

@test "waivers file: a malformed line for this repo, under either owner, still exits 2" {
  green_push c1 2026-11-02T01:00:00Z 5
  printf 'acme-org/frontend\n' >"$HOME/waivers.txt"
  export HEALTH_WAIVERS_FILE="$HOME/waivers.txt"
  report
  [ "$status" -eq 2 ]
  [[ "$output" == *"line 1"* ]]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "waivers file: an absent default file is no waivers; an absent explicit file exits 2" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  [ "$status" -eq 0 ]
  export HEALTH_WAIVERS_FILE="$HOME/missing.txt"
  report
  [ "$status" -eq 2 ]
}

# The deploy copy rests at origin/deploy, so a waiver landed on main is not in its checkout until
# the owner promotes example_conf. By default the script reads the file from origin/main of the
# repo it sits in (the tick's sync fetches it each poll), so an owner ruling takes effect at once
# (example_conf#1710).

# deploy_copy_fixture [WAIVER_LINE]: a git repo holding the script, checked out at a commit with no
# waivers file (the deploy copy), whose origin/main ref holds WAIVER_LINE as the waivers file.
deploy_copy_fixture() {
  local copy="$HOME/deploycopy" line="${1:-}"
  mkdir -p "$copy/scripts" "$copy/hooks" "$copy/envs/hstb/afk"
  cp "$REPO_ROOT/scripts/trunk-health.sh" "$copy/scripts/"
  cp "$REPO_ROOT/hooks/gh-loop-env.sh" "$copy/hooks/"
  cp "$REPO_ROOT/hooks/waivers-lib.sh" "$copy/hooks/"
  git -C "$copy" init -q -b main
  git -C "$copy" config user.email t@example.invalid
  git -C "$copy" config user.name t
  git -C "$copy" add -A
  git -C "$copy" commit -q -m "deploy head"
  if [ -n "$line" ]; then
    printf '%s\n' "$line" >"$copy/envs/hstb/afk/trunk-waivers.txt"
    git -C "$copy" add -A
    git -C "$copy" commit -q -m "waiver on main"
    git -C "$copy" update-ref refs/remotes/origin/main HEAD
    git -C "$copy" checkout -q --detach HEAD~1
  fi
  DEPLOY_SCRIPT="$copy/scripts/trunk-health.sh"
}

@test "waivers file: the default is read from origin/main, not the deploy copy's checkout (example_conf#1710)" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_copy_fixture "deanjstone/frontend $(sha bad | cut -c1-7) owner resumed it"
  [ ! -f "$HOME/deploycopy/envs/hstb/afk/trunk-waivers.txt" ]
  finish_fixtures
  unset HEALTH_WAIVERS_FILE
  run bash "$DEPLOY_SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"owner resumed it"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "waivers file: origin/main's file wins over a stale one in the checkout" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_copy_fixture "deanjstone/frontend $(sha bad | cut -c1-7) from origin main"
  mkdir -p "$HOME/deploycopy/envs/hstb/afk"
  printf 'deanjstone/frontend %s stale checkout copy\n' "$(sha bad | cut -c1-7)" >"$HOME/deploycopy/envs/hstb/afk/trunk-waivers.txt"
  finish_fixtures
  unset HEALTH_WAIVERS_FILE
  run bash "$DEPLOY_SCRIPT" deanjstone/frontend "$SINCE"
  [[ "$output" == *"from origin main"* ]]
  [[ "$output" != *"stale checkout copy"* ]]
}

@test "waivers file: with no origin/main ref the checkout's file is read" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_copy_fixture
  printf 'deanjstone/frontend %s from the checkout\n' "$(sha bad | cut -c1-7)" >"$HOME/deploycopy/envs/hstb/afk/trunk-waivers.txt"
  finish_fixtures
  unset HEALTH_WAIVERS_FILE
  run bash "$DEPLOY_SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"from the checkout"* ]]
}

@test "waivers file: an origin/main with no waivers file means no waivers" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_copy_fixture "deanjstone/frontend $(sha bad | cut -c1-7) will be removed"
  git -C "$HOME/deploycopy" checkout -q --detach origin/main
  git -C "$HOME/deploycopy" rm -q envs/hstb/afk/trunk-waivers.txt
  git -C "$HOME/deploycopy" commit -q -m "drop waivers"
  git -C "$HOME/deploycopy" update-ref refs/remotes/origin/main HEAD
  mkdir -p "$HOME/deploycopy/envs/hstb/afk"
  printf 'deanjstone/frontend %s checkout only\n' "$(sha bad | cut -c1-7)" >"$HOME/deploycopy/envs/hstb/afk/trunk-waivers.txt"
  finish_fixtures
  unset HEALTH_WAIVERS_FILE
  run bash "$DEPLOY_SCRIPT" deanjstone/frontend "$SINCE"
  [[ "$output" != *"will be removed"* ]]
  [[ "$output" != *"checkout only"* ]]
}

@test "waivers file: an explicit HEALTH_WAIVERS_FILE still overrides origin/main" {
  red_push bad 2026-11-02T01:00:00Z
  deploy_copy_fixture "deanjstone/frontend $(sha bad | cut -c1-7) from origin main"
  printf 'deanjstone/frontend %s from the override\n' "$(sha bad | cut -c1-7)" >"$HOME/override.txt"
  finish_fixtures
  HEALTH_WAIVERS_FILE="$HOME/override.txt" run bash "$DEPLOY_SCRIPT" deanjstone/frontend "$SINCE"
  [[ "$output" == *"from the override"* ]]
  [[ "$output" != *"from origin main"* ]]
}

@test "the committed waivers file, when present, parses" {
  local file="$REPO_ROOT/envs/hstb/afk/trunk-waivers.txt"
  [ -f "$file" ] || skip "no waivers file committed"
  green_push c1 2026-11-02T01:00:00Z 5
  export HEALTH_WAIVERS_FILE="$file"
  report
  [ "$status" -eq 0 ] || [ "$status" -eq 1 ]
}

# --- speed: commits read in bulk (example_conf#1307) --------------------------
# One paged read of the main commits in the window gives every push's commit
# messages; `compare` is only the fallback for a push the list cannot resolve.
# deanjstone/context has 300+ direct pushes in a window, and a compare call each
# took 200 s, over tick-prep's 180 s limit.

# chain_fixture COUNT: COUNT direct pushes, each adding one commit on the last
# (before = the previous push's after), a green run each, push 100 red and fixed
# by push 101, push 50 closing #7. The commits list is newest first, as GitHub
# returns it; a compare fixture backs each push for the fallback path.
chain_fixture() {
  local count="$1" i prev cur ts
  : >"$HOME/chain.tsv"
  for i in $(seq 0 "$count"); do printf '%s\t%s\n' "$i" "$(sha "chain-$i")" >>"$HOME/chain.tsv"; done
  jq -nR --arg base "2026-11-02T01:00:00Z" '
    [inputs | split("\t") | {i: (.[0] | tonumber), sha: .[1]}] as $c
    | ($base | fromdateiso8601) as $t0
    | def at($i): ($t0 + $i * 300);
      def msg($i): if $i == 50 then "feat: c50\n\nCloses #7" else "feat: c\($i)" end;
      {activity: [range(1; $c | length) as $i
          | {id: $i, before: $c[$i - 1].sha, after: $c[$i].sha, ref: "refs/heads/main",
             timestamp: (at($i) | todate), activity_type: "push", actor: {login: "alice", type: "User"}}],
       commits: ([range(1; $c | length) as $i
          | {sha: $c[$i].sha, parents: [{sha: $c[$i - 1].sha}], commit: {message: msg($i)}}] | reverse),
       runs: {workflow_runs: [range(1; $c | length) as $i
          | {name: "CI", head_sha: $c[$i].sha, event: "push", status: "completed",
             conclusion: (if $i == 100 then "failure" else "success" end),
             created_at: (at($i) + 20 | todate), run_started_at: (at($i) + 20 | todate),
             updated_at: (at($i) + 180 | todate)}]},
       compares: [range(1; $c | length) as $i | {sha: $c[$i].sha, body: {commits: [{sha: $c[$i].sha, commit: {message: msg($i)}}]}}]}
  ' <"$HOME/chain.tsv" >"$HOME/chain.json"
  jq '.activity' "$HOME/chain.json" >"$STUB/activity"
  jq '.commits' "$HOME/chain.json" >"$STUB/commits"
  jq '.runs' "$HOME/chain.json" >"$STUB/runs"
  jq -c '.compares[]' "$HOME/chain.json" | while IFS= read -r line; do
    jq '.body' <<<"$line" >"$STUB/compare-$(jq -r '.sha' <<<"$line")"
  done
}

gh_calls() { wc -l <"$STUB/gh-calls.txt" | tr -d ' '; }
compare_calls() { grep -c 'compare/' "$STUB/gh-calls.txt" || true; }

@test "speed: 400 direct pushes read the commits once, with no compare call per push" {
  chain_fixture 400
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"merges to main (non-bot): 400"* ]]
  [[ "$output" == *"issues closed: 1 (#7)"* ]]
  [[ "$output" == *"red-on-push: 1/400 = 0%"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
  [ "$(compare_calls)" -eq 0 ]
  [ "$(gh_calls)" -le 6 ]
}

@test "speed: the bulk read and the per-push compare give the same report" {
  chain_fixture 120
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  local fast_output="$output" fast_calls
  fast_calls=$(gh_calls)
  : >"$STUB/gh-calls.txt"
  echo '[]' >"$STUB/commits"
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [ "$output" = "$fast_output" ]
  [ "$(compare_calls)" -eq 120 ]
  [ "$fast_calls" -lt "$(gh_calls)" ]
}

@test "speed: a push whose range holds a merge commit falls back to compare for that push only" {
  chain_fixture 5
  jq --arg after "$(sha chain-3)" --arg x "$(sha not-in-the-list)" \
    'map(if .sha == $after then .parents += [{sha: $x}] | .commit.message = "Merge branch" else . end)' \
    "$STUB/commits" >"$STUB/commits.new" && mv "$STUB/commits.new" "$STUB/commits"
  jq -n --arg sha "$(sha chain-3)" '{commits: [{sha: $sha, commit: {message: "feat: c3\n\nCloses #42"}}]}' >"$STUB/compare-$(sha chain-3)"
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"issues closed: 1 (#42)"* ]]
  [ "$(compare_calls)" -eq 1 ]
}

@test "speed: a push whose before is not in the commits list falls back to compare" {
  chain_fixture 5
  jq --arg b "$(sha chain-1)" 'map(select(.sha != $b))' "$STUB/commits" >"$STUB/commits.new" && mv "$STUB/commits.new" "$STUB/commits"
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"merges to main (non-bot): 5"* ]]
  [ "$(compare_calls)" -ge 1 ]
  [ "$(compare_calls)" -le 2 ]
}

@test "speed: a commits read that fails exits 2, never a HEALTH verdict" {
  green_push c1 2026-11-02T01:00:00Z 5
  echo 1 >"$STUB/commits.rc"
  report
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "speed: no merges means no commits read" {
  push m1 2026-11-02T01:00:00Z "github-actions[bot]"
  report
  [ "$status" -eq 0 ]
  ! grep -q 'commits' "$STUB/gh-calls.txt"
}

# --- re-run-hidden reds (example_conf#1724) -----------------------------------
# The run list shows only a run's latest attempt, so a red whose re-run went green
# vanished from the counts. A run with run_attempt > 1 has its earlier attempts read
# (actions/runs/<id>/attempts/<n>); one that failed is reported as a re-run red. By
# default it is report-only (the HEALTH verdict is unchanged); HEALTH_RERUN_REDS=count
# also lets it count toward the 3-reds-in-one-day guard. The broken-deploy check keeps
# its newest-run-only rule.

run_id() { printf '%d' "0x$(sha "run-$1" | cut -c1-6)"; }

# rerun_ci NAME FIRST_CONCLUSION CREATED UPDATED [WORKFLOW [KIND]]: a push run whose
# attempt 1 ended FIRST_CONCLUSION and whose attempt 2 (the one the list shows) succeeded.
# KIND runs (default) or deploy-runs.
rerun_ci() {
  local name="$1" first="$2" created="$3" updated="$4" workflow="${5:-CI}" file="${6:-runs}" id
  id=$(run_id "$name-$workflow")
  append "$file" ". + [{id: $id, run_attempt: 2, name: \"$workflow\", head_sha: \"$(sha "$name")\", event: \"push\", status: \"completed\", conclusion: \"success\", created_at: \"$created\", run_started_at: \"$created\", updated_at: \"$updated\"}]"
  jq -n --arg first "$first" --arg url "https://github.com/x/y/actions/runs/$id/attempts/1" \
    '{run_attempt: 1, status: "completed", conclusion: $first, html_url: $url}' >"$STUB/attempt-$id-1"
}

rerun_green_push() { # NAME TIMESTAMP [FIRST_CONCLUSION]
  push "$1" "$2"
  commits "$1" "fix: $1"
  rerun_ci "$1" "${3:-failure}" "$(date -u -d "$2 + 20 seconds" +%FT%TZ)" "$(date -u -d "$2 + 9 minutes" +%FT%TZ)"
}

@test "re-run: a red that went green on re-run is reported, and the verdict stays ok by default" {
  green_push c1 2026-11-02T01:00:00Z 5
  rerun_green_push hidden 2026-11-02T02:00:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 1"* ]]
  [[ "$output" == *"$(sha hidden | cut -c1-7)"* ]]
  [[ "$output" == *"CI attempt 1 failure"* ]]
  [[ "$output" == *"red-on-push: 0/2 = 0%"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "re-run: no re-run reds prints a zero count and reads no attempt" {
  green_push c1 2026-11-02T01:00:00Z 5
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 0"* ]]
  ! grep -q 'attempts' "$STUB/gh-calls.txt"
}

@test "re-run: a re-run whose first attempt passed is not a red" {
  push p 2026-11-02T01:00:00Z
  commits p "feat: p"
  rerun_ci p success 2026-11-02T01:00:20Z 2026-11-02T01:09:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 0"* ]]
  grep -q 'attempts/1' "$STUB/gh-calls.txt"
}

@test "re-run: a run whose latest attempt failed is one red, not also a re-run red" {
  push p 2026-11-02T01:00:00Z
  commits p "fix: p"
  append runs ". + [{id: 77, run_attempt: 2, name: \"CI\", head_sha: \"$(sha p)\", event: \"push\", status: \"completed\", conclusion: \"failure\", created_at: \"2026-11-02T01:00:20Z\", updated_at: \"2026-11-02T01:09:00Z\"}]"
  report
  [[ "$output" == *"red-on-push: 1/1 = 100%"* ]]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 0"* ]]
  ! grep -q 'attempts' "$STUB/gh-calls.txt"
}

@test "re-run: timed_out and startup_failure attempts count, a cancelled one does not" {
  rerun_green_push t1 2026-11-02T01:00:00Z timed_out
  rerun_green_push t2 2026-11-02T02:00:00Z startup_failure
  rerun_green_push t3 2026-11-02T03:00:00Z cancelled
  report
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 2"* ]]
}

@test "re-run: three re-run-hidden reds in one day do not pause by default" {
  rerun_green_push h1 2026-11-02T01:00:00Z
  rerun_green_push h2 2026-11-02T02:00:00Z
  rerun_green_push h3 2026-11-02T03:00:00Z
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 3"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "re-run: HEALTH_RERUN_REDS=count lets them count toward 3 reds in one day" {
  rerun_green_push h1 2026-11-02T01:00:00Z
  rerun_green_push h2 2026-11-02T02:00:00Z
  rerun_green_push h3 2026-11-02T03:00:00Z
  finish_fixtures
  HEALTH_RERUN_REDS=count run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 3 ]
  [[ "$output" == *"HEALTH: soft 3-reds-in-one-day"* ]]
}

@test "re-run: count mode adds hidden reds to plain reds for the one-day guard" {
  red_push r1 2026-11-02T01:00:00Z
  rerun_green_push h1 2026-11-02T02:00:00Z
  rerun_green_push h2 2026-11-02T03:00:00Z
  finish_fixtures
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  HEALTH_RERUN_REDS=count run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
}

@test "re-run: an unknown HEALTH_RERUN_REDS exits 2" {
  green_push c1 2026-11-02T01:00:00Z 5
  finish_fixtures
  HEALTH_RERUN_REDS=banana run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "re-run: a failed deploy attempt hidden by a green re-run is listed and does not break the deploy verdict" {
  green_push c1 2026-11-02T01:00:00Z 5
  rerun_ci c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:09:00Z Deploy deploy-runs
  report
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy-run failures: 0"* ]]
  [[ "$output" == *"deploy-run re-run reds (a failed attempt, green on re-run): 1"* ]]
  [[ "$output" == *"Deploy attempt 1 failure"* ]]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "re-run: a hidden deploy red never counts in count mode, the newest run still decides" {
  green_push c1 2026-11-02T01:00:00Z 5
  rerun_ci c1 failure 2026-11-02T02:00:25Z 2026-11-02T02:09:00Z Deploy deploy-runs
  finish_fixtures
  HEALTH_RERUN_REDS=count run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "re-run: a waived hidden red is out of the list and named under waived" {
  rerun_green_push h1 2026-11-02T01:00:00Z
  waived_report --waive "$(sha h1 | cut -c1-7):owner saw the flake"
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-run reds (a failed attempt, green on re-run): 0"* ]]
  [[ "$output" == *"1 re-run red"* ]]
}

@test "re-run: an attempt read that fails exits 2, never a HEALTH verdict" {
  rerun_green_push h1 2026-11-02T01:00:00Z
  echo 1 >"$STUB/attempt-$(run_id "h1-CI")-1.rc"
  report
  [ "$status" -eq 2 ]
  [[ "$output" != *"HEALTH:"* ]]
}

@test "re-run: a re-run outside the window is not read" {
  push old 2026-10-01T01:00:00Z
  append runs ". + [{id: 5, run_attempt: 2, name: \"CI\", head_sha: \"$(sha old)\", event: \"push\", status: \"completed\", conclusion: \"success\", created_at: \"2026-10-01T01:00:20Z\", updated_at: \"2026-10-01T01:09:00Z\"}]"
  report
  ! grep -q 'attempts' "$STUB/gh-calls.txt"
}

# --- conditional requests (example_conf#1726) -----------------------------------
# The request URLs name the start of the UTC day the window opens on, so the same poll asks the same
# question all day and a 304 can answer it; the report still judges the window's own start.

@test "the run and commit reads name the start of the UTC day, and the report keeps the window's own start" {
  green_push q1 2026-11-02T13:00:00Z 5
  finish_fixtures
  SINCE="2026-11-02T10:30:00Z"
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"window: since 2026-11-02 21:30 AEDT"* ]]
  grep -q 'actions/runs?branch=main&event=push&created=%3E%3D2026-11-02T00:00:00Z&per_page=100' "$STUB/gh-calls.txt"
  grep -q 'actions/runs?branch=deploy&event=push&created=%3E%3D2026-11-02T00:00:00Z&per_page=100' "$STUB/gh-calls.txt"
  grep -q 'commits?sha=main&since=2026-11-01T00:00:00Z&per_page=100' "$STUB/gh-calls.txt"
}

@test "a window that starts later in the same UTC day asks the same URLs" {
  green_push q2 2026-11-02T23:30:00Z
  finish_fixtures
  bash "$SCRIPT" deanjstone/frontend 2026-11-02T01:00:00Z >/dev/null
  sort "$STUB/gh-calls.txt" >"$STUB/calls-early"
  : >"$STUB/gh-calls.txt"
  bash "$SCRIPT" deanjstone/frontend 2026-11-02T23:00:00Z >/dev/null
  sort "$STUB/gh-calls.txt" >"$STUB/calls-late"
  diff "$STUB/calls-early" "$STUB/calls-late"
}

# A gh that speaks `-i` and If-None-Match over the plain stub, so the default GH_BIN (gh) can be tested end to end.
etag_gh() {
  mv "$STUB/bin/gh" "$STUB/bin/gh-plain"
  cat >"$STUB/bin/gh" <<SH
#!/usr/bin/env bash
sent=""
args=()
headers=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -i) headers=1; shift ;;
    -H) case "\$2" in If-None-Match:*) sent="\${2#If-None-Match: }" ;; esac; shift 2 ;;
    *) args+=("\$1"); shift ;;
  esac
done
body=\$("$STUB/bin/gh-plain" "\${args[@]}") || exit \$?
[ -n "\$headers" ] || { printf '%s' "\$body"; exit 0; }
etag="W/\"\$(printf '%s' "\$body" | sha1sum | cut -c1-12)\""
echo "\${args[*]} sent=\$sent" >>"$STUB/gh-wire.txt"
if [ "\$sent" = "\$etag" ]; then printf 'HTTP/2.0 304 Not Modified\r\nEtag: %s\r\n\r\n' "\$etag"; echo "gh: HTTP 304" >&2; exit 1; fi
printf 'HTTP/2.0 200 OK\r\nEtag: %s\r\n\r\n%s' "\$etag" "\$body"
SH
  chmod +x "$STUB/bin/gh"
  unset GH_BIN
}

@test "a second poll of an unchanged repo is answered by 304s and prints the same report" {
  green_push c1 2026-11-02T01:00:00Z 5
  red_push c2 2026-11-03T01:00:00Z
  finish_fixtures
  etag_gh
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  first="$output"; first_status="$status"
  [ -n "$first" ]
  ! grep -q 'sent=W/' "$STUB/gh-wire.txt"
  : >"$STUB/gh-wire.txt"
  run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq "$first_status" ]
  [ "$output" = "$first" ]
  grep -q 'sent=W/' "$STUB/gh-wire.txt"
  ! grep -q 'sent=$' "$STUB/gh-wire.txt"
}

@test "HEALTH_NO_ETAG sends every read plain" {
  green_push c1 2026-11-02T01:00:00Z
  finish_fixtures
  etag_gh
  HEALTH_NO_ETAG=1 run bash "$SCRIPT" deanjstone/frontend "$SINCE"
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/gh-wire.txt" ]
}

# --- red revert folding (example_conf#1799, #1712 build 1) --------------------
# A red head and its red revert fold into one incident for the 3-reds / 4-reds
# pause guards, so revert-first does not double-count one incident.

# red_revert NAME TARGET TIMESTAMP [PREFIX_LEN [TYPE]]: a push/pr_merge reverting TARGET whose CI fails.
red_revert() {
  local name="$1" target="$2" ts="$3" prefix="${4:-40}" type="${5:-pr_merge}" ref
  ref="$(sha "$target" | cut -c1-"$prefix")"
  push "$name" "$ts" alice "$type"
  commits "$name" "Revert \"$target\"

This reverts commit ${ref}."
  ci "$name" failure "$(date -u -d "$ts + 20 seconds" +%FT%TZ)" "$(date -u -d "$ts + 2 minutes" +%FT%TZ)"
}

@test "revert-fold: a red head and its red revert count as one toward the 3-reds guard" {
  push b1 2026-11-02T01:00:00Z alice pr_merge
  commits b1 "feat: b1"
  ci b1 failure 2026-11-02T01:00:20Z 2026-11-02T01:02:00Z
  red_revert rv1 b1 2026-11-02T01:10:00Z
  push b2 2026-11-02T02:00:00Z alice pr_merge
  commits b2 "feat: b2"
  ci b2 failure 2026-11-02T02:00:20Z 2026-11-02T02:02:00Z
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
  [[ "$output" == *"$(sha rv1 | cut -c1-7)"*"(revert of $(sha b1 | cut -c1-7), folded)"* ]]
}

@test "revert-fold: three separate incidents still pause even when one has a red revert (soft, not hard)" {
  red_push b1 2026-11-02T01:00:00Z
  red_revert rv1 b1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  green_push g4 2026-11-02T04:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" == *"merges since the 3rd red (reverts left out): 1"* ]]
}

@test "revert-fold: four separate incidents still hard-pause even when one has a red revert" {
  red_push b1 2026-11-02T01:00:00Z
  red_revert rv1 b1 2026-11-02T01:10:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  red_push b4 2026-11-02T04:00:00Z
  report
  [ "$status" -eq 1 ]
  [ "$(last_line)" = "HEALTH: fail 4-reds-in-one-day 2026-11-02" ]
}

@test "revert-fold: a revert that is green changes nothing" {
  red_push b1 2026-11-02T01:00:00Z
  push rv1 2026-11-02T01:10:00Z alice pr_merge
  commits rv1 "Revert \"b1\"

This reverts commit $(sha b1)."
  ci rv1 success 2026-11-02T01:10:20Z 2026-11-02T01:12:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" != *"folded"* ]]
}

@test "revert-fold: a red revert of a green head still counts as a separate red" {
  green_push g1 2026-11-02T00:30:00Z
  red_revert rv1 g1 2026-11-02T01:00:00Z
  red_push b2 2026-11-02T02:00:00Z
  red_push b3 2026-11-02T03:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
  [[ "$output" != *"folded"* ]]
}

@test "revert-fold: a red revert across Sydney midnight folds into the prior day's red" {
  # 12:50Z is 23:50 AEDT Nov 2; 13:10Z is 00:10 AEDT Nov 3.
  red_push b1 2026-11-02T12:50:00Z
  red_revert rv1 b1 2026-11-02T13:10:00Z
  red_push b2 2026-11-02T14:00:00Z
  red_push b3 2026-11-02T15:00:00Z
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "revert-fold: short SHA prefix in This reverts commit still folds" {
  red_push b1 2026-11-02T01:00:00Z
  red_revert rv1 b1 2026-11-02T01:10:00Z 7
  red_push b2 2026-11-02T02:00:00Z
  report
  [ "$status" -eq 0 ]
  [ "$(last_line)" = "HEALTH: ok" ]
}

@test "revert-fold: a red re-revert of a folded revert counts as a new red" {
  red_push b1 2026-11-02T01:00:00Z
  red_revert rv1 b1 2026-11-02T01:10:00Z
  red_revert rv2 rv1 2026-11-02T01:20:00Z
  red_push b2 2026-11-02T02:00:00Z
  report
  [ "$status" -eq 3 ]
  [ "$(last_line)" = "HEALTH: soft 3-reds-in-one-day 2026-11-02" ]
}
