#!/usr/bin/env bats
#
# scripts/promo-flag-check.sh (example_conf#1560): the checks before promotion_flag_raise, as one
# call: the repo is on example_hub's promotion-repos.txt, the SHA is on main and not yet in deploy,
# every push run on it is green, the range has deploy benefit, and the exact flag arguments
# come out with the issue as owner/repo#N. gh is a stub answering from fixture files in $STUB.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/promo-flag-check.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB/bin"
  SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  SHORT="aaaaaaa"

  cat >"$STUB/repos.txt" <<'TXT'
# deploy repos
deanjstone/argus
deanjstone/example_conf   # config
TXT
  export PROMO_FLAG_CHECK_REPOS="$STUB/repos.txt"

  # gh: api paths map to a fixture, so no test reaches GitHub.
  #   commits/<sha> -> commit ; compare/<sha>...main -> compare-main ; compare/deploy...<sha> -> compare-deploy
  #   contents/promotion-repos.txt -> contents (what `--jq .content` prints: base64) ; run list -> runs
  #   contents/.github/workflows/daily-full.yml -> daily-file ; actions/workflows/daily-full.yml/runs -> daily-runs
  #   repos/<owner>/<repo> -> repo (the repo's own record: full_name) ; workflow run -> dispatch. <fixture>.rc is the exit code, <fixture>.err goes to stderr.
  cat >"$STUB/bin/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/gh-calls.txt"
answer() {
  [ -f "$STUB/\$1" ] && cat "$STUB/\$1"
  [ -f "$STUB/\$1.err" ] && cat "$STUB/\$1.err" >&2
  exit "\$(cat "$STUB/\$1.rc" 2>/dev/null || echo 0)"
}
case "\$1 \$2" in
  "run list")
    commit_sha=""
    previous=""
    for argument in "\$@"; do
      [ "\$previous" = --commit ] && commit_sha="\$argument"
      previous="\$argument"
    done
    [ -n "\$commit_sha" ] && [ -f "$STUB/runs-\$commit_sha" ] && answer "runs-\$commit_sha"
    answer runs ;;
  "workflow run") answer dispatch ;;
  "api "*)
    case "\$2" in
      */contents/.github/workflows/daily-full.yml*) answer daily-file ;;
      */commits/*/check-runs*) answer check-runs ;;
      */actions/workflows/daily-full.yml/runs*) answer daily-runs ;;
      */contents/*) answer contents ;;
      */commits/*/pulls) answer pulls ;;
      */commits/*)
        # the per-commit files read (config#2641) asks for .files; the SHA check does not
        commit_sha="\${2##*/commits/}"
        if [[ "\$*" == *files* ]]; then
          [ -f "$STUB/commit-files-\$commit_sha" ] && answer "commit-files-\$commit_sha"
          answer commit-files
        fi
        answer commit ;;
      */issues/*/comments*)
        # A raw comments fixture (comments.json) runs through the script's own --jq, so the author check is tested.
        if [ -f "$STUB/comments.json" ]; then
          jq_filter=""
          previous=""
          for argument in "\$@"; do
            [ "\$previous" = --jq ] && jq_filter="\$argument"
            previous="\$argument"
          done
          jq -r "\$jq_filter" "$STUB/comments.json"
          exit $?
        fi
        answer comments ;;
      */issues/*) answer issue ;;
      */issues\?*) answer hold-issues ;;
      */compare/*...main) answer compare-main ;;
      */compare/deploy...*)
        deploy_head="\${2##*deploy...}"
        [ -f "$STUB/compare-deploy-\$deploy_head" ] && answer "compare-deploy-\$deploy_head"
        answer compare-deploy ;;
      repos/*) if [[ "\$2" =~ ^repos/[^/]+/[^/]+\$ ]]; then answer repo; fi ;;
    esac ;;
esac
echo "gh stub: unexpected call: \$*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"
  export STUB GH_BIN="$STUB/bin/gh"

  write_hub_list "$STUB/repos.txt"
  echo "{\"sha\":\"$SHA\"}" >"$STUB/commit"
  echo '{"status":"identical"}' >"$STUB/compare-main"
  write_deploy_compare ahead "src/app.ts" "feat: add the thing (Refs #12)"
  echo '[{"status":"completed","conclusion":"success","url":"https://github.com/deanjstone/example_conf/actions/runs/1","workflowName":"CI"}]' >"$STUB/runs"
  # The check runs of the SHA (config/2210): every check run completed with success, skipped or neutral.
  echo '{"total_count":1,"check_runs":[{"name":"Explore (apps/example_hub-web, Chromium)","status":"completed","conclusion":"success","html_url":"https://github.com/deanjstone/example_conf/runs/1"}]}' >"$STUB/check-runs"

  # The repo has not adopted the daily full gate unless a test says so: the contents call is a 404.
  # Per-commit files, the issue's state and its Verified comment (config#2641): the stub answers the
  # transformed values, as the script's own --jq would print them. Safe, unverified by default.
  echo '[]' >"$STUB/commit-files"
  echo '{"closed_completed": false, "verified_at": null}' >"$STUB/issue"
  echo '[]' >"$STUB/hold-issues"
  : >"$STUB/comments"
  # The commit's merged pull requests: none unless a test names one (its title and body text).
  : >"$STUB/pulls"
  echo 1 >"$STUB/daily-file.rc"
  echo 'gh: Not Found (HTTP 404)' >"$STUB/daily-file.err"
  # The clock: 2026-11-23T00:00:00Z (11:00 AEDT).
  export PROMO_FLAG_NOW=1795392000
  export PROMO_FLAG_STATE_DIR="$BATS_TEST_TMPDIR/state"
  # The owner waivers are off unless a test writes one: the default file is read from origin/main
  # of the checkout this script sits in, which a test must never depend on (config/1990).
  export TRUNK_WAIVERS_FILE=""
}

# adopt_daily_full: the repo has .github/workflows/daily-full.yml on main
adopt_daily_full() {
  rm -f "$STUB/daily-file.rc" "$STUB/daily-file.err"
  echo '{"name":"daily-full.yml"}' >"$STUB/daily-file"
}

# daily_run <id> <status> <conclusion|null> <created_at> <updated_at> [event] [branch]: one run object
daily_run() {
  jq -nc --argjson id "$1" --arg status "$2" --arg conclusion "$3" --arg created "$4" --arg updated "$5" \
    --arg event "${6:-schedule}" --arg branch "${7:-main}" \
    '{id: $id, status: $status, conclusion: (if $conclusion == "null" then null else $conclusion end),
      created_at: $created, updated_at: $updated, event: $event, head_branch: $branch,
      html_url: ("https://github.com/x/actions/runs/" + ($id | tostring))}'
}

# write_daily_runs <run json>...: what the workflow runs endpoint answers
write_daily_runs() {
  jq -n '{total_count: ($ARGS.positional | length), workflow_runs: ($ARGS.positional | map(fromjson))}' --args "$@" >"$STUB/daily-runs"
}

teardown() {
  teardown_fake_home
}

# write_hub_list <file>: what GitHub serves for example_hub's promotion-repos.txt, base64 as `--jq .content` prints it
write_hub_list() {
  base64 -w0 "$1" >"$STUB/contents"
}

# write_compare <fixture> <comma-separated files> <sha>...: a deploy compare whose commits are these,
# oldest first, each carrying a Refs #12 message (the files are the whole range's files)
write_compare() {
  local name="$1" files="$2"
  shift 2
  jq -nc --arg files "$files" --args \
    '{status: "ahead",
      files: ($files | split(",") | map({filename: .})),
      commits: ($ARGS.positional | map({sha: ., commit: {message: ("fix: " + . + " (Refs #12)"), committer: {date: "2026-12-20T01:00:00Z"}}}))}' "$@" >"$STUB/$name"
}

# write_deploy_compare <status> <comma-separated files> <commit message>...
write_deploy_compare() {
  local state="$1" files="$2" file_json commit_json
  shift 2
  file_json=$(jq -Rn --arg f "$files" '$f | split(",") | map({filename: .})')
  # The last commit of a compare range is its head, the SHA under test; the others get made-up SHAs.
  commit_json=$(jq -n --arg head "$SHA" '$ARGS.positional | length as $n | to_entries | map({sha: (if .key == $n - 1 then $head else ("abcdef0" + (.key | tostring) + "000000000000000000000000000000000000")[0:40] end), commit: {message: .value, committer: {date: "2026-12-20T01:00:00Z"}}})' --args "$@")
  jq -n --arg state "$state" --argjson files "$file_json" --argjson commits "$commit_json" \
    '{status: $state, files: $files, commits: $commits}' >"$STUB/compare-deploy"
}

@test "a green deployable SHA prints the flag arguments with the issue as owner/repo#N" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --thread thread-fixture
  [ "$status" -eq 0 ]
  [ "$(jq -r .repo <<<"$output")" = "deanjstone/example_conf" ]
  [ "$(jq -r .sha <<<"$output")" = "$SHA" ]
  [ "$(jq -r .issue <<<"$output")" = "deanjstone/example_conf#12" ]
  [ "$(jq -r .author_thread <<<"$output")" = "thread-fixture" ]
  [ "$(jq -r '.items[0].issue' <<<"$output")" = "deanjstone/example_conf#12" ]
  [[ "$(jq -r '.items[0].summary' <<<"$output")" == *"add the thing"* ]]
  [[ "$(jq -r .note <<<"$output")" == *"actions/runs/1"* ]]
}

@test "a repo name under another owner matches the list by name and prints the listed name" {
  run --separate-stderr bash "$SCRIPT" "acme-org/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .repo <<<"$output")" = "deanjstone/example_conf" ]
  [ "$(jq -r .issue <<<"$output")" = "deanjstone/example_conf#12" ]
}

@test "the flag repo is GitHub's canonical full_name, not the name the list or the caller spells" {
  # argus moved to acme-org/argus while the hub list still spelled the old name (example_conf#1666)
  printf 'deanjstone/argus\n' >"$STUB/hub.txt"
  write_hub_list "$STUB/hub.txt"
  echo 'acme-org/argus' >"$STUB/repo"
  run --separate-stderr bash "$SCRIPT" "deanjstone/argus@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .repo <<<"$output")" = "acme-org/argus" ]
  grep -q '^api repos/deanjstone/argus --jq .full_name$' "$STUB/gh-calls.txt"
}

@test "the Refs issue of a moved repo is named under the canonical repo too" {
  printf 'deanjstone/argus\n' >"$STUB/hub.txt"
  write_hub_list "$STUB/hub.txt"
  echo 'acme-org/argus' >"$STUB/repo"
  run --separate-stderr bash "$SCRIPT" "deanjstone/argus@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .issue <<<"$output")" = "acme-org/argus#12" ]
}

@test "GitHub gives no full_name: the listed name is the fallback" {
  echo 'gh: Not Found (HTTP 404)' >"$STUB/repo.err"
  echo 1 >"$STUB/repo.rc"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .repo <<<"$output")" = "deanjstone/example_conf" ]
}

@test "a repo missing from the list holds with repo-not-enabled" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/widgets@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD repo-not-enabled"* ]]
}

@test "GitHub lists the repo and the local copy lacks it: passes, and says GitHub was read" {
  printf 'deanjstone/argus\ndeanjstone/atto\n' >"$STUB/hub.txt"
  write_hub_list "$STUB/hub.txt"
  run --separate-stderr bash "$SCRIPT" "deanjstone/atto@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .repo <<<"$output")" = "deanjstone/atto" ]
  [[ "$stderr" == *"promotion-repos.txt from example_hub main"* ]]
}

@test "the local copy lists the repo and GitHub lacks it: holds with repo-not-enabled" {
  printf 'deanjstone/argus\n' >"$STUB/hub.txt"
  write_hub_list "$STUB/hub.txt"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD repo-not-enabled"* ]]
}

@test "GitHub unreachable: the local copy is used, and the output says so" {
  rm "$STUB/contents"
  echo 1 >"$STUB/contents.rc"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"GitHub unreachable"* ]]
  [[ "$stderr" == *"local copy"* ]]
}

@test "GitHub unreachable and no local copy: holds, saying the list could not be read" {
  rm "$STUB/contents"
  echo 1 >"$STUB/contents.rc"
  rm "$STUB/repos.txt"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD repo-not-enabled"* ]]
  [[ "$stderr" == *"could not be read"* ]]
}

@test "a SHA that is not on main holds with not-on-main" {
  echo '{"status":"diverged"}' >"$STUB/compare-main"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD not-on-main"* ]]
}

@test "a SHA main is ahead of still counts as on main" {
  echo '{"status":"ahead"}' >"$STUB/compare-main"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
}

@test "a SHA already in deploy holds with already-in-deploy" {
  write_deploy_compare identical "" ""
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD already-in-deploy"* ]]
}

@test "a red or running push run holds with ci-not-green and names it" {
  echo '[{"status":"completed","conclusion":"failure","url":"https://github.com/x/actions/runs/9","workflowName":"CI"},{"status":"in_progress","conclusion":null,"url":"https://github.com/x/actions/runs/10","workflowName":"Lint"}]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"actions/runs/9"* ]]
  [[ "$stderr" == *"actions/runs/10"* ]]
}

@test "no push runs hold with ci-not-green" {
  echo '[]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
}

# An owner waiver on the SHA (envs/wsl2/afk/trunk-waivers.txt) clears its red push runs the way
# scripts/trunk-health.sh judges it, and both the output and the note the flag is raised with name
# the waiver line (config/1990). A run still queued or running is not waived: wait for it.
waivers() { # LINE...
  printf '%s\n' "$@" >"$STUB/waivers.txt"
  export TRUNK_WAIVERS_FILE="$STUB/waivers.txt"
}

red_runs() {
  echo '[{"status":"completed","conclusion":"success","url":"https://github.com/x/actions/runs/1","workflowName":"CI"},{"status":"completed","conclusion":"failure","url":"https://github.com/x/actions/runs/9","workflowName":"README guard"}]' >"$STUB/runs"
}

@test "a waived SHA's red run clears the hold, and the output and the note name the waiver" {
  red_runs
  waivers "deanjstone/example_conf $SHORT owner waived 5 Dec 2026 11:54 AEDT (homelab/539): README guard read only the commit message"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --thread thread-fixture
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"ci-green"* ]]
  [[ "$stderr" == *"waived by the owner"* ]]
  [[ "$stderr" == *"README guard read only the commit message"* ]]
  [[ "$stderr" != *"HOLD"* ]]
  [ "$(jq -r .sha <<<"$output")" = "$SHA" ]
  [[ "$(jq -r .note <<<"$output")" == *"CI waived on $SHORT"* ]]
  [[ "$(jq -r .note <<<"$output")" == *"README guard read only the commit message"* ]]
  [[ "$(jq -r .note <<<"$output")" == *"actions/runs/9"* ]]
}

@test "the same red run with no waiver still holds" {
  red_runs
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"README guard failure"* ]]
}

@test "a waiver for another SHA or another repo does not clear the red" {
  red_runs
  waivers "deanjstone/example_conf bbbbbbb owner waived a different head" \
    "deanjstone/widgets $SHORT owner waived this head in another repo"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
}

@test "a waiver written under the repo's other owner name applies, and a short SHA is a prefix" {
  red_runs
  waivers "acme-org/example_conf ${SHORT:0:7} owner waived the homelab reds"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"owner waived the homelab reds"* ]]
}

@test "a queued or running run on a waived SHA still holds: wait for it, then the waiver covers it" {
  echo '[{"status":"completed","conclusion":"failure","url":"https://github.com/x/actions/runs/9","workflowName":"README guard"},{"status":"in_progress","conclusion":null,"url":"https://github.com/x/actions/runs/10","workflowName":"Lint"}]' >"$STUB/runs"
  waivers "deanjstone/example_conf $SHORT owner waived the reds"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"actions/runs/10"* ]]
}

@test "a malformed waivers line for this repo is exit 2, naming the line, and holds nothing silently" {
  red_runs
  waivers "deanjstone/example_conf nothex1 owner waived"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"promo-flag-check: waivers file line 1: bad SHA 'nothex1'"* ]]
  [ -z "$output" ]
}

@test "an explicit TRUNK_WAIVERS_FILE that is absent is exit 2" {
  red_runs
  export TRUNK_WAIVERS_FILE="$STUB/missing-waivers.txt"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"waivers file not found:"* ]]
}

@test "all-skipped runs hold and say to cite the Release run on the parent" {
  echo '[{"status":"completed","conclusion":"skipped","url":"https://github.com/x/actions/runs/3","workflowName":"CI"}]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"Release run on its parent"* ]]
}

@test "success, success and a skipped run is green: a PR squash-merge skips the README guard by design" {
  echo '[{"status":"completed","conclusion":"success","url":"https://github.com/x/actions/runs/1","workflowName":"CI"},{"status":"completed","conclusion":"success","url":"https://github.com/x/actions/runs/2","workflowName":"Link check"},{"status":"completed","conclusion":"skipped","url":"https://github.com/x/actions/runs/3","workflowName":"README guard"}]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"ci-green"* ]]
  [[ "$stderr" != *"HOLD ci-not-green"* ]]
}

@test "success, failure and a skipped run still holds and names the red run, not the skipped one" {
  echo '[{"status":"completed","conclusion":"success","url":"https://github.com/x/actions/runs/1","workflowName":"CI"},{"status":"completed","conclusion":"failure","url":"https://github.com/x/actions/runs/2","workflowName":"Link check"},{"status":"completed","conclusion":"skipped","url":"https://github.com/x/actions/runs/3","workflowName":"README guard"}]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"actions/runs/2"* ]]
}

@test "a skipped run beside a queued or cancelled one still holds" {
  echo '[{"status":"completed","conclusion":"success","url":"https://github.com/x/actions/runs/1","workflowName":"CI"},{"status":"queued","conclusion":null,"url":"https://github.com/x/actions/runs/2","workflowName":"Lint"},{"status":"completed","conclusion":"cancelled","url":"https://github.com/x/actions/runs/4","workflowName":"Test"},{"status":"completed","conclusion":"skipped","url":"https://github.com/x/actions/runs/3","workflowName":"README guard"}]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"actions/runs/2"* ]]
  [[ "$stderr" == *"actions/runs/4"* ]]
}

@test "a range of only .github, test and README files holds with no-deploy-benefit" {
  write_deploy_compare ahead ".github/workflows/ci.yml,tests/foo.bats,README.md,docs/x/README.md,src/a.test.ts" "ci: fix the guard (Refs #5)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD no-deploy-benefit"* ]]
}

@test "one deployable file among CI files is enough for deploy benefit" {
  write_deploy_compare ahead ".github/workflows/ci.yml,hooks/tick-prep.py" "fix: tick (Refs #5)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
}

@test "every failing check is named, not just the first" {
  echo '{"status":"diverged"}' >"$STUB/compare-main"
  echo '[]' >"$STUB/runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/widgets@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD repo-not-enabled"* ]]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
}

@test "several Refs issues are all listed and the first is the issue" {
  write_deploy_compare ahead "src/a.ts" "feat: one (Refs #3)" "fix: two (Refs deanjstone/argus#4)" "chore: three (refs #3)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .issue <<<"$output")" = "deanjstone/example_conf#3" ]
  [ "$(jq -r '.items | map(.issue) | join(",")' <<<"$output")" = "deanjstone/example_conf#3,deanjstone/argus#4" ]
}

@test "no Refs issue leaves issue out and says so" {
  write_deploy_compare ahead "src/a.ts" "feat: no reference"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq 'has("issue")' <<<"$output")" = false ]
  [[ "$stderr" == *"no Refs issue"* ]]
}

@test "a missing --thread is reported, with the key left out" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq 'has("author_thread")' <<<"$output")" = false ]
  [[ "$stderr" == *"author_thread"* ]]
}

@test "it writes nothing: only read calls reach gh" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  ! grep -E -- '-X|--method|-f |-F |--input|issue comment' "$STUB/gh-calls.txt"
}

@test "a bad argument is a usage error" {
  run --separate-stderr bash "$SCRIPT" "not-a-target"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@zzz"
  [ "$status" -eq 2 ]
}

@test "deploy_benefit.py classifies paths: exit 1 when nothing deploys" {
  run bash -c "printf '%s\n' .github/x.yml tests/a.bats README.md | python3 -I '$ROOT/scripts/deploy_benefit.py'"
  [ "$status" -eq 1 ]
  run bash -c "printf '%s\n' .github/x.yml scripts/a.sh | python3 -I '$ROOT/scripts/deploy_benefit.py'"
  [ "$status" -eq 0 ]
  run bash -c "printf '' | python3 -I '$ROOT/scripts/deploy_benefit.py'"
  [ "$status" -eq 1 ]
}

# ---- the daily full run (example_conf#1622): the Release gate's half 2, checked before a flag ----

@test "no daily-full.yml on main: the daily check is skipped and adds no hold" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"HOLD daily-full"* ]]
  ! grep -q 'actions/workflows' "$STUB/gh-calls.txt"
}

@test "a contents error other than 404 holds with daily-full-unreadable" {
  echo 'gh: error connecting to api.github.com' >"$STUB/daily-file.err"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-unreadable"* ]]
}

@test "a green daily run finished under 36h ago passes" {
  adopt_daily_full
  write_daily_runs "$(daily_run 50 completed success 2026-11-21T22:00:00Z 2026-11-21T23:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"daily-full"* ]]
  [ "$(jq -r .repo <<<"$output")" = "deanjstone/example_conf" ]
}

@test "a red newest daily run holds with daily-full-red" {
  adopt_daily_full
  write_daily_runs "$(daily_run 51 completed failure 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD daily-full-red"* ]]
  [[ "$stderr" == *"51"* ]]
}

@test "a green daily run that finished 36h or more ago holds with daily-full-stale" {
  adopt_daily_full
  write_daily_runs "$(daily_run 52 completed success 2026-11-21T10:00:00Z 2026-11-21T11:30:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-stale"* ]]
}

@test "age is measured from the finish, not the start" {
  adopt_daily_full
  write_daily_runs "$(daily_run 53 completed success 2026-11-21T10:00:00Z 2026-11-21T13:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
}

@test "no completed daily run holds with daily-full-missing" {
  adopt_daily_full
  write_daily_runs
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-missing"* ]]
}

@test "runs on other branches or from push events do not count" {
  adopt_daily_full
  write_daily_runs "$(daily_run 54 completed success 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z push)" \
    "$(daily_run 55 completed success 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z schedule feat/x)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-missing"* ]]
}

@test "a newer green run clears an older red one" {
  adopt_daily_full
  write_daily_runs "$(daily_run 57 completed success 2026-11-22T18:00:00Z 2026-11-22T19:00:00Z workflow_dispatch)" \
    "$(daily_run 56 completed failure 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
}

@test "an older green run does not rescue a newer red one" {
  adopt_daily_full
  write_daily_runs "$(daily_run 56 completed success 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z)" \
    "$(daily_run 57 completed failure 2026-11-22T18:00:00Z 2026-11-22T19:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-red"* ]]
}

@test "a run in progress with only a stale completed run holds stale and says a run is in progress" {
  adopt_daily_full
  write_daily_runs "$(daily_run 59 in_progress null 2026-11-22T23:50:00Z 2026-11-22T23:55:00Z workflow_dispatch)" \
    "$(daily_run 58 completed success 2026-11-21T10:00:00Z 2026-11-21T11:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-stale"* ]]
  [[ "$stderr" == *"in progress"* ]]
}

@test "a run in progress with no completed run holds missing and says a run is in progress" {
  adopt_daily_full
  write_daily_runs "$(daily_run 60 queued null 2026-11-22T23:50:00Z 2026-11-22T23:50:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-missing"* ]]
  [[ "$stderr" == *"in progress"* ]]
}

@test "without --dispatch a daily hold never dispatches" {
  adopt_daily_full
  write_daily_runs
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  ! grep -q 'workflow run' "$STUB/gh-calls.txt"
}

@test "--dispatch starts daily-full.yml once, and not again the same Sydney day" {
  adopt_daily_full
  write_daily_runs "$(daily_run 61 completed failure 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-red"* ]]
  [[ "$stderr" == *"dispatched daily-full.yml"* ]]
  [ "$(grep -c 'workflow run daily-full.yml -R deanjstone/example_conf --ref main' "$STUB/gh-calls.txt")" -eq 1 ]
  [ "$(jq -r '."deanjstone/example_conf"' "$PROMO_FLAG_STATE_DIR/daily-dispatch.json")" = "2026-11-23" ]

  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"already dispatched"* ]]
  [ "$(grep -c 'workflow run' "$STUB/gh-calls.txt")" -eq 1 ]
}

@test "--dispatch dispatches again on the next Sydney day" {
  adopt_daily_full
  write_daily_runs
  mkdir -p "$PROMO_FLAG_STATE_DIR"
  echo '{"deanjstone/example_conf":"2026-11-22"}' >"$PROMO_FLAG_STATE_DIR/daily-dispatch.json"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 1 ]
  [ "$(grep -c 'workflow run' "$STUB/gh-calls.txt")" -eq 1 ]
}

@test "--dispatch does not dispatch while a daily run is in progress" {
  adopt_daily_full
  write_daily_runs "$(daily_run 63 in_progress null 2026-11-22T23:50:00Z 2026-11-22T23:55:00Z)" \
    "$(daily_run 62 completed success 2026-11-21T10:00:00Z 2026-11-21T11:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD daily-full-stale"* ]]
  ! grep -q 'workflow run' "$STUB/gh-calls.txt"
  [ ! -e "$PROMO_FLAG_STATE_DIR/daily-dispatch.json" ]
}

@test "--dispatch with a green fresh daily run dispatches nothing" {
  adopt_daily_full
  write_daily_runs "$(daily_run 64 completed success 2026-11-22T16:00:00Z 2026-11-22T17:00:00Z)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 0 ]
  ! grep -q 'workflow run' "$STUB/gh-calls.txt"
}

@test "a failed dispatch is reported and records no marker" {
  adopt_daily_full
  write_daily_runs
  echo 1 >"$STUB/dispatch.rc"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT" --dispatch
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"dispatch failed"* ]]
  [ ! -e "$PROMO_FLAG_STATE_DIR/daily-dispatch.json" ]
}

# ---- the range's verification (config#2641): the risky hold and the verified ticket ----

@test "an unverified risky commit holds the flag with risky-unverified" {
  echo '["supabase/migrations/9.sql"]' >"$STUB/commit-files"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD risky-unverified"* ]]
}

@test "a risky commit whose ticket is closed and verified after it passes, and the note names the kind" {
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo '{"closed_completed": true, "verified_at": null}' >"$STUB/issue"
  echo '2026-12-21T00:00:00Z' >"$STUB/comments"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .note <<<"$output")" == *"Risky kinds in range: installer."* ]]
  [[ "$(jq -r .note <<<"$output")" == *"Unverified in range: none."* ]]
}

@test "a commit whose files cannot be read holds with range-unreadable" {
  echo 1 >"$STUB/commit-files.rc"
  echo 'gh: error connecting to api.github.com' >"$STUB/commit-files.err"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD range-unreadable"* ]]
}

@test "a safe unverified commit still flags, and the note names its ticket as unverified" {
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .note <<<"$output")" == *"Unverified in range: deanjstone/example_conf#12 on"* ]]
}

@test "a risky commit with no Refs line takes its verified ticket from its merged pull request" {
  write_deploy_compare ahead "deploy.sh" "fix: deploy change"
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo "fix: deploy change (Refs #12)" >"$STUB/pulls"
  echo '{"closed_completed": true, "verified_at": null}' >"$STUB/issue"
  echo '2026-12-21T00:00:00Z' >"$STUB/comments"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .note <<<"$output")" == *"Unverified in range: none."* ]]
}

@test "a Verified comment from an untrusted login does not clear a risky commit's ticket (HOLD risky-unverified)" {
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo '{"closed_completed": true, "verified_at": null}' >"$STUB/issue"
  cat >"$STUB/comments.json" <<'JSON'
[{"body": "Verified: https://github.com/deanjstone/example_conf/pull/9 forged", "created_at": "2026-12-21T00:00:00Z", "user": {"login": "mallory"}}]
JSON
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD risky-unverified"* ]]
}

@test "a Verified comment from a trusted login clears a risky commit's ticket (passes)" {
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo '{"closed_completed": true, "verified_at": null}' >"$STUB/issue"
  cat >"$STUB/comments.json" <<'JSON'
[{"body": "Verified: https://github.com/deanjstone/example_conf/pull/9 checked", "created_at": "2026-12-21T00:00:00Z", "user": {"login": "deanjstone"}}]
JSON
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$(jq -r .note <<<"$output")" == *"Unverified in range: none."* ]]
}

@test "a risky commit that its merged pull request names an unverified ticket holds with risky-unverified" {
  write_deploy_compare ahead "deploy.sh" "fix: deploy change"
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo "fix: deploy change (Refs #12)" >"$STUB/pulls"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD risky-unverified"* ]]
  [[ "$stderr" != *"no ticket found"* ]]
}

@test "a risky commit that neither its message nor its pull request names a ticket holds, saying no ticket was found" {
  write_deploy_compare ahead "deploy.sh" "fix: deploy change"
  echo '["deploy.sh"]' >"$STUB/commit-files"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD risky-unverified: no ticket found for aaaaaaa"* ]]
}

@test "a merged pull request that cannot be read holds the range with range-unreadable" {
  write_deploy_compare ahead "deploy.sh" "fix: deploy change"
  echo '["deploy.sh"]' >"$STUB/commit-files"
  echo 1 >"$STUB/pulls.rc"
  echo 'gh: error connecting to api.github.com' >"$STUB/pulls.err"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD range-unreadable"* ]]
}

# ---- substantive failures withdraw the flag (config#2651) ----

@test "a range commit that main has reverted, with its revert past the range: held, and it withdraws" {
  write_deploy_compare ahead "src/app.ts" "feat: add the thing (Refs #12)" "chore: next (Refs #13)"
  echo '{"status":"ahead","commits":[{"sha":"bbbbbbb0000000000000000000000000000000000","commit":{"message":"Revert \"feat: add the thing\"\n\nThis reverts commit abcdef0."}}]}' >"$STUB/compare-main"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD substantive-failure"* ]]
  [[ "$stderr" == *"withdraw"* ]]
}

@test "a commit and its revert both in the range can be flagged" {
  write_deploy_compare ahead "src/app.ts" "feat: add the thing (Refs #12)" $'Revert "feat: add the thing"\n\nThis reverts commit abcdef0.' "chore: next (Refs #13)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"substantive-failure"* ]]
}

@test "a revert of a commit already in deploy is a rollback: it can be flagged, and the note says so" {
  write_deploy_compare ahead "src/app.ts" $'Revert "feat: old"\n\nThis reverts commit 9999999.'
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"substantive-failure"* ]]
  [[ "$stderr" == *"Rollback: "*"reverts 9999999"* ]]
}

@test "a commit that only talks about reverting is not a failure: the flag stays" {
  write_deploy_compare ahead "src/app.ts" "docs: explain how to revert a promotion (Refs #12)"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"substantive-failure"* ]]
}

# ---- the flag SHA is the newest commit whose own CI is green (example_conf, issue config#2657) ----
# The range is 1111 (oldest), 2222, then the head $SHA, which is a risky unverified migration. The
# flag is the newest green commit below the head: each test sets those commits' own runs.

risky_head() {
  echo '["supabase/migrations/9.sql"]' >"$STUB/commit-files-$SHA"
  write_compare compare-deploy "src/a.ts,src/b.ts,supabase/migrations/9.sql" 1111111111111111111111111111111111111111 2222222222222222222222222222222222222222 "$SHA"
  write_compare compare-deploy-1111111111111111111111111111111111111111 "src/a.ts" 1111111111111111111111111111111111111111
}

green_run() { # <run id>
  echo "[{\"status\":\"completed\",\"conclusion\":\"success\",\"url\":\"https://github.com/x/actions/runs/$1\",\"workflowName\":\"CI\"}]"
}

red_run() { # <run id>
  echo "[{\"status\":\"completed\",\"conclusion\":\"failure\",\"url\":\"https://github.com/x/actions/runs/$1\",\"workflowName\":\"CI\"}]"
}

@test "a red commit below the risky head is not flagged: the newest green commit under it is" {
  risky_head
  green_run 21 >"$STUB/runs-1111111111111111111111111111111111111111"
  red_run 22 >"$STUB/runs-2222222222222222222222222222222222222222"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = 1111111111111111111111111111111111111111 ]
  [[ "$(jq -r .note <<<"$output")" == *"actions/runs/21"* ]]
  [[ "$(jq -r .note <<<"$output")" != *"actions/runs/22"* ]]
}

@test "a commit with no push run below the risky head is not flagged either" {
  risky_head
  green_run 21 >"$STUB/runs-1111111111111111111111111111111111111111"
  echo '[]' >"$STUB/runs-2222222222222222222222222222222222222222"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = 1111111111111111111111111111111111111111 ]
}

@test "no green commit below the risky head holds with no-green-commit" {
  risky_head
  red_run 21 >"$STUB/runs-1111111111111111111111111111111111111111"
  red_run 22 >"$STUB/runs-2222222222222222222222222222222222222222"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD no-green-commit"* ]]
}

@test "the deploy-benefit check is judged on the shortened range up to the flag" {
  risky_head
  echo '["README.md"]' >"$STUB/commit-files-1111111111111111111111111111111111111111"
  write_compare compare-deploy-1111111111111111111111111111111111111111 "README.md" 1111111111111111111111111111111111111111
  green_run 21 >"$STUB/runs-1111111111111111111111111111111111111111"
  red_run 22 >"$STUB/runs-2222222222222222222222222222222222222222"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD no-deploy-benefit"* ]]
}

# ---- open hold:promotion issue holds the repo's promotion flag (config#2702) ----

@test "an open hold:promotion issue refuses the flag and names the issue" {
  echo '[{"number":766,"state":"open","title":"fix: main carries placeholder hosts"}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD promotion-hold"* ]]
  [[ "$stderr" == *"deanjstone/example_conf#766"* ]]
  [[ "$stderr" == *"fix: main carries placeholder hosts"* ]]
  grep -q '^api repos/deanjstone/example_conf/issues?state=open&labels=hold%3Apromotion&per_page=100$' "$STUB/gh-calls.txt"
}

@test "a closed hold:promotion issue allows the flag" {
  # GitHub's state=open query returns no issues once the hold issue closes; even a closed record is ignored.
  echo '[]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = "$SHA" ]
  [[ "$stderr" == *"promotion-hold"* ]]
  [[ "$stderr" != *"HOLD promotion-hold"* ]]
  grep -q '^api repos/deanjstone/example_conf/issues?state=open&labels=hold%3Apromotion&per_page=100$' "$STUB/gh-calls.txt"

  echo '[{"number":766,"state":"closed","title":"fix: main carries placeholder hosts"}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = "$SHA" ]
  [[ "$stderr" != *"HOLD promotion-hold"* ]]
}

@test "multiple open hold:promotion issues are all named in number order under the canonical repo" {
  printf 'deanjstone/example_app_6\n' >"$STUB/hub.txt"
  write_hub_list "$STUB/hub.txt"
  echo 'acme-org/example_app_6' >"$STUB/repo"
  echo '[{"number":770,"state":"open","title":"second hold"},{"number":766,"state":"open","title":"first hold"}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_app_6@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD promotion-hold"* ]]
  [[ "$stderr" == *"acme-org/example_app_6#766 (first hold), acme-org/example_app_6#770 (second hold)"* ]]
}

# ---- open hold:merge issue held by a commit in the range (config#2798) ----

@test "a range whose commit refs an open hold:merge issue refuses the flag" {
  echo '[{"number":12,"state":"open","title":"held change"}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD promotion-merge-hold:"* ]]
  [[ "$stderr" == *"deanjstone/example_conf#12"* ]]
  grep -q '^api repos/deanjstone/example_conf/issues?state=open&labels=hold%3Amerge&per_page=100$' "$STUB/gh-calls.txt"
}

@test "a range whose referenced hold:merge issue is closed does not hold" {
  echo '[{"number":12,"state":"closed","title":"released"}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"promotion-merge-hold"* ]]
}

@test "an unreadable hold:merge lookup fails closed with promotion-merge-hold-unreadable" {
  echo 1 >"$STUB/hold-issues.rc"
  echo 'gh: error connecting to api.github.com' >"$STUB/hold-issues.err"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"HOLD promotion-merge-hold-unreadable"* ]]
  rm -f "$STUB/hold-issues.rc" "$STUB/hold-issues.err"
}

@test "a pull request carrying hold:promotion does not hold the flag" {
  echo '[{"number":767,"state":"open","title":"chore: pr","pull_request":{"url":"https://api.github.com/repos/deanjstone/example_conf/pulls/767"}}]' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"HOLD promotion-hold"* ]]
}

@test "an unreadable hold:promotion lookup fails closed with promotion-hold-unreadable" {
  echo 1 >"$STUB/hold-issues.rc"
  echo 'gh: error connecting to api.github.com' >"$STUB/hold-issues.err"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD promotion-hold-unreadable"* ]]

  rm -f "$STUB/hold-issues.rc" "$STUB/hold-issues.err"
  echo '{"message":"Bad credentials"}' >"$STUB/hold-issues"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD promotion-hold-unreadable"* ]]
}

@test "a failed check run holds the flag even when the workflow run is green (config/2210)" {
  echo '{"total_count":2,"check_runs":[{"name":"Explore (apps/example_hub-web, Chromium)","status":"completed","conclusion":"failure","html_url":"https://github.com/deanjstone/example_conf/runs/2"},{"name":"lint","status":"completed","conclusion":"success","html_url":"https://github.com/deanjstone/example_conf/runs/3"}]}' >"$STUB/check-runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"Explore (apps/example_hub-web, Chromium) failure"* ]]
}

@test "a check run still running holds the flag (config/2210)" {
  echo '{"total_count":1,"check_runs":[{"name":"Explore (apps/example_hub-web, Chromium)","status":"in_progress","conclusion":null,"html_url":"https://github.com/deanjstone/example_conf/runs/4"}]}' >"$STUB/check-runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
  [[ "$stderr" == *"Explore (apps/example_hub-web, Chromium) in_progress"* ]]
}

@test "skipped and neutral check runs do not hold the flag (config/2210)" {
  echo '{"total_count":2,"check_runs":[{"name":"guard","status":"completed","conclusion":"skipped","html_url":"https://github.com/x/runs/5"},{"name":"notes","status":"completed","conclusion":"neutral","html_url":"https://github.com/x/runs/6"}]}' >"$STUB/check-runs"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 0 ]
  [ "$(jq -r .sha <<<"$output")" = "$SHA" ]
}

@test "an unreadable check-run list holds the flag, fail closed (config/2210)" {
  echo 'gh: HTTP 500' >"$STUB/check-runs.err"
  echo 1 >"$STUB/check-runs.rc"
  run --separate-stderr bash "$SCRIPT" "deanjstone/example_conf@$SHORT"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"HOLD ci-not-green"* ]]
}
