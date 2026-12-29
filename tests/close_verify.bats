load test_helper.bash
bats_require_minimum_version 1.5.0

# scripts/close-verify.sh runs the checks of the charter's "Verifying a close" and prints the
# Verified: line (example_conf#1557). verify-claim.sh and gh are stubs: each answers from a
# fixture file in $STUB, so no test reaches GitHub. The stub verify-claim answers per claim
# (vc-<claim> holds its output line, vc-<claim>.rc its exit status, default 0).

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/close-verify.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB/bin"
  export PATH="$STUB/bin:$PATH"
  export GH_BIN="$STUB/bin/gh"
  export VERIFY_CLAIM_BIN="$STUB/bin/verify-claim"
  export T3_SETTLE_BIN="$STUB/bin/t3-settle"

  ISSUE="acme/widgets#7"
  HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  BASE_SHA="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  MID_SHA="cccccccccccccccccccccccccccccccccccccccc"

  cat >"$STUB/bin/verify-claim" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/vc-calls.txt"
echo "vc \$*" >>"$STUB/order.txt"
claim="\$1"
[ -f "$STUB/vc-\$claim" ] && cat "$STUB/vc-\$claim"
exit "\$(cat "$STUB/vc-\$claim.rc" 2>/dev/null || echo 0)"
SH
  chmod +x "$STUB/bin/verify-claim"

  # t3-settle-thread.sh: logs its arguments, answers settled<TAB><id>; settle.rc is its exit status.
  cat >"$STUB/bin/t3-settle" <<SH
#!/usr/bin/env bash
echo "settle \$*" >>"$STUB/order.txt"
echo "\$*" >>"$STUB/settle-calls.txt"
rc=\$(cat "$STUB/settle.rc" 2>/dev/null || echo 0)
[ "\$rc" -eq 0 ] && printf 'settled\t%s\n' "\$1" || echo "t3-settle: boom" >&2
exit "\$rc"
SH
  chmod +x "$STUB/bin/t3-settle"

  # gh: reads answer from fixtures. api paths map to a fixture name:
  #   compare/<a>...main -> compare-main, compare/<a>...<b> -> compare-range,
  #   actions/runs -> runs, commits/<sha> -> commit-<sha>. The commit fixture is JSON
  #   {sha, commit:{tree:{sha}}, parents:[{sha}]}.
  cat >"$STUB/bin/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$STUB/gh-calls.txt"
echo "gh \$*" >>"$STUB/order.txt"
answer() { [ -f "$STUB/\$1" ] && cat "$STUB/\$1"; exit "\$(cat "$STUB/\$1.rc" 2>/dev/null || echo 0)"; }
case "\$1 \$2" in
  "pr view") case "\$*" in *"--json body"*) answer pr-body ;; *) answer pr-view ;; esac ;;
  "issue comment")
    # keep the body file the call reads, so a test can read it back
    while [ \$# -gt 0 ]; do
      if [ "\$1" = --body-file ]; then cp "\$2" "$STUB/comment-body.txt"; fi
      shift
    done
    exit "\$(cat "$STUB/issue-comment.rc" 2>/dev/null || echo 0)" ;;
  "issue view") answer issue-labels ;;
  "issue close") exit "\$(cat "$STUB/issue-close.rc" 2>/dev/null || echo 0)" ;;
  "api "*)
    case "\$2" in
      */issues/*/comments*)
        # A raw comments fixture runs through the script's own --jq, so the author check is tested.
        if [ -f "$STUB/comments.json" ]; then
          jq_filter=""
          previous=""
          for argument in "\$@"; do
            [ "\$previous" = --jq ] && jq_filter="\$argument"
            previous="\$argument"
          done
          jq -r "\$jq_filter" "$STUB/comments.json"
          exit \$?
        fi
        answer issue-comments ;;
      */actions/runs*) answer runs ;;
      */compare/*...main) answer compare-main ;;
      */compare/*) answer compare-range ;;
      */commits/*) answer "commit-\${2##*/}" ;;
    esac ;;
esac
echo "unexpected gh call: \$*" >&2
exit 99
SH
  chmod +x "$STUB/bin/gh"

  # The worker scripts' receipts (example_conf#2215): open-pr.sh in the PR body, resolution.sh
  # in the Resolution comment. Present by default; a test removes one to see the close refused.
  printf '%s\n' "Refs #7" "<!-- t3-worker-receipt: open-pr.sh -->" >"$STUB/pr-body"
  printf '%s\n' "Nothing for you to do." "<!-- t3-worker-receipt: resolution.sh -->" >"$STUB/issue-comments"
  # Healthy trunk landing by default.
  echo "✅ pushed acme/widgets@${HEAD_SHA:0:12}: on main, 2 push run(s) succeeded, no revert" >"$STUB/vc-pushed"
  echo "✅ resolution #7: open, with a Resolution comment" >"$STUB/vc-resolution"
  echo "✅ merged #12: merged at 2026-11-20T22:00:00Z" >"$STUB/vc-merged"
  echo "✅ closed #7: closed, with a Resolution comment" >"$STUB/vc-closed"
  cat >"$STUB/runs" <<JSON
{"workflow_runs":[
  {"name":"Lint","status":"completed","conclusion":"success","html_url":"https://github.com/acme/widgets/actions/runs/101"},
  {"name":"Deploy gate","status":"completed","conclusion":"success","html_url":"https://github.com/acme/widgets/actions/runs/102"}
]}
JSON
  # Range BASE..HEAD holds two commits; main holds them plus a later, unrelated one.
  cat >"$STUB/compare-range" <<JSON
{"status":"ahead","total_commits":2,"commits":[{"sha":"$MID_SHA"},{"sha":"$HEAD_SHA"}]}
JSON
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":3,"commits":[
  {"sha":"$MID_SHA","commit":{"message":"feat: first step\n\nRefs #7"}},
  {"sha":"$HEAD_SHA","commit":{"message":"feat: second step\n\nRefs #7"}},
  {"sha":"dddddddddddddddddddddddddddddddddddddddd","commit":{"message":"fix: unrelated\n\nThis reverts commit 1234567890123456789012345678901234567890."}}
]}
JSON
}

teardown() {
  teardown_fake_home
}

calls() { cat "$STUB/vc-calls.txt" 2>/dev/null; }
gh_calls() { cat "$STUB/gh-calls.txt" 2>/dev/null; }

@test "no arguments is a usage error" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "a target that is not owner/repo#N is a usage error" {
  run bash "$SCRIPT" 7 --sha "$HEAD_SHA"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" acme/widgets --sha "$HEAD_SHA"
  [ "$status" -eq 2 ]
}

@test "neither --pr nor --sha, or both, is a usage error" {
  run bash "$SCRIPT" "$ISSUE"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --pr 12 --sha "$HEAD_SHA"
  [ "$status" -eq 2 ]
}

@test "--base only goes with --sha, and --sha must be hex" {
  run bash "$SCRIPT" "$ISSUE" --pr 12 --base "$BASE_SHA"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --sha not-a-sha
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --nope
  [ "$status" -eq 2 ]
}

@test "usage errors run no check" {
  run bash "$SCRIPT" "$ISSUE"
  [ ! -f "$STUB/vc-calls.txt" ]
}

@test "trunk: runs pushed and resolution, prints one Verified line with markdown links" {
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output")" -eq 1 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$output" == *"[acme/widgets#7](https://github.com/acme/widgets/issues/7)"* ]]
  [[ "$output" == *"[aaaaaaaaaaaa](https://github.com/acme/widgets/commit/$HEAD_SHA)"* ]]
  [[ "$output" == *"[Lint](https://github.com/acme/widgets/actions/runs/101)"* ]]
  [[ "$output" == *"[Deploy gate](https://github.com/acme/widgets/actions/runs/102)"* ]]
  [[ "$output" == *"on main, 2 push run(s) succeeded, no revert"* ]]
  [[ "$output" == *"open, with a Resolution comment"* ]]
  [ "$(calls)" = "$(printf 'pushed acme/widgets@%s\nresolution acme/widgets#7' "$HEAD_SHA")" ]
}

@test "trunk: without --post it posts and closes nothing" {
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 0 ]
  [ -z "$(gh_calls | grep -E '^issue (comment|close)')" ]
  [ -z "$(calls | grep '^closed')" ]
}

@test "trunk: no bare issue or PR URLs, no bare #N in the line" {
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 0 ]
  # every https URL sits inside a markdown link
  stripped=$(sed -E 's/\]\(https:[^)]*\)//g' <<<"$output")
  [ -z "$(grep 'https://' <<<"$stripped")" ]
}

@test "trunk: a short SHA is resolved to the full one for the compare and the link" {
  echo "{\"sha\":\"$HEAD_SHA\"}" >"$STUB/commit-aaaaaaa"
  run bash "$SCRIPT" "$ISSUE" --sha aaaaaaa
  [ "$status" -eq 0 ]
  [[ "$output" == *"/commit/$HEAD_SHA"* ]]
  [[ "$(calls)" == *"pushed acme/widgets@$HEAD_SHA"* ]]
}

@test "trunk: a SHA that cannot be resolved fails" {
  run bash "$SCRIPT" "$ISSUE" --sha aaaaaaa
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌"* ]]
}

@test "trunk: a failed pushed check exits 1, names pushed and prints no Verified line" {
  echo "❌ pushed acme/widgets@aaaaaaaaaaaa: run(s) not green: Lint (in_progress)" >"$STUB/vc-pushed"
  echo 1 >"$STUB/vc-pushed.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED pushed"* ]]
  [[ "$output" == *"Lint (in_progress)"* ]]
  [[ "$output" != *"Verified:"* ]]
}

@test "trunk: a failed resolution check exits 1 and names resolution" {
  echo "❌ resolution #7: no Resolution comment on the issue" >"$STUB/vc-resolution"
  echo 1 >"$STUB/vc-resolution.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED resolution"* ]]
  [[ "$output" != *"Verified:"* ]]
}

@test "trunk: every failing check is named, not only the first" {
  echo 1 >"$STUB/vc-pushed.rc"
  echo 1 >"$STUB/vc-resolution.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED pushed"* ]]
  [[ "$output" == *"FAILED resolution"* ]]
}

@test "trunk with --base: the range check passes and the line says so" {
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"range bbbbbbbbbbbb..aaaaaaaaaaaa"* ]]
  [[ "$output" == *"2 commit(s)"* ]]
  [[ "$output" == *"no revert"* ]]
}

@test "trunk with --base: a revert of a mid-range commit fails the range check" {
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":3,"commits":[
  {"sha":"$MID_SHA","commit":{"message":"feat: first step"}},
  {"sha":"$HEAD_SHA","commit":{"message":"feat: second step"}},
  {"sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","commit":{"message":"revert: first step\n\nThis reverts commit ${MID_SHA}."}}
]}
JSON
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED range"* ]]
  [[ "$output" == *"eeeeeeeeeeee"* ]]
  [[ "$output" == *"cccccccccccc"* ]]
  [[ "$output" != *"Verified:"* ]]
}

@test "trunk with --base: a revert quoting a short SHA of a range commit is caught" {
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":3,"commits":[
  {"sha":"$MID_SHA","commit":{"message":"feat: first step"}},
  {"sha":"$HEAD_SHA","commit":{"message":"feat: second step"}},
  {"sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","commit":{"message":"Revert \"x\"\n\nThis reverts commit ccccccc."}}
]}
JSON
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED range"* ]]
}

@test "trunk with --base: a revert of a commit outside the range is not a failure" {
  # the default compare-main fixture reverts 1234567..., which is not in the range
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 0 ]
}

@test "trunk with --base: a truncated commit list fails rather than guessing" {
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":400,"commits":[{"sha":"$HEAD_SHA","commit":{"message":"feat: x"}}]}
JSON
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED range"* ]]
  [[ "$output" == *"could not read"* ]]
}

@test "trunk with --base: an unreadable compare fails the range check" {
  echo 1 >"$STUB/compare-main.rc"
  rm -f "$STUB/compare-main"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --base "$BASE_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED range"* ]]
}

@test "trunk without --base: the line says the range was not checked" {
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no --base, range not checked"* ]]
  [ -z "$(gh_calls | grep 'compare/')" ]
}

@test "PR: runs merged, pushed on the merge SHA and resolution" {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$output" == *"[acme/widgets#12](https://github.com/acme/widgets/pull/12)"* ]]
  [[ "$output" == *"[aaaaaaaaaaaa](https://github.com/acme/widgets/commit/$HEAD_SHA)"* ]]
  [[ "$output" == *"merged at 2026-11-20T22:00:00Z"* ]]
  [[ "$output" == *"[Lint](https://github.com/acme/widgets/actions/runs/101)"* ]]
  [ "$(calls)" = "$(printf 'merged acme/widgets#12\nresolution acme/widgets#7\npushed acme/widgets@%s' "$HEAD_SHA")" ]
}

@test "PR: a PR that is not merged fails merged and skips pushed" {
  echo "❌ merged #12: state is OPEN, not MERGED" >"$STUB/vc-merged"
  echo 1 >"$STUB/vc-merged.rc"
  run bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED merged"* ]]
  [ -z "$(calls | grep '^pushed')" ]
}

@test "PR: a PR number written #12 is accepted" {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
  run bash "$SCRIPT" "$ISSUE" --pr '#12'
  [ "$status" -eq 0 ]
}

@test "PR: main CI still running fails pushed, with no tree-check fallback" {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
  echo "❌ pushed acme/widgets@aaaaaaaaaaaa: run(s) not green: Lint (in_progress), Gate (skipped)" >"$STUB/vc-pushed"
  echo 1 >"$STUB/vc-pushed.rc"
  run bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED pushed"* ]]
  [[ "$output" == *"in_progress"* ]]
}

@test "PR: every main run skipped by design passes when the merge tree equals the PR head tree" {
  PR_HEAD="ffffffffffffffffffffffffffffffffffffffff"
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"$PR_HEAD"}
JSON
  echo "❌ pushed acme/widgets@aaaaaaaaaaaa: run(s) not green: Lint (skipped), Gate (skipped)" >"$STUB/vc-pushed"
  echo 1 >"$STUB/vc-pushed.rc"
  echo "{\"sha\":\"$HEAD_SHA\",\"commit\":{\"tree\":{\"sha\":\"tree1\"}},\"parents\":[{\"sha\":\"$BASE_SHA\"}]}" >"$STUB/commit-$HEAD_SHA"
  echo "{\"sha\":\"$PR_HEAD\",\"commit\":{\"tree\":{\"sha\":\"tree1\"}},\"parents\":[]}" >"$STUB/commit-$PR_HEAD"
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":1,"commits":[{"sha":"$HEAD_SHA","commit":{"message":"feat: x (#12)"}}]}
JSON
  cat >"$STUB/compare-range" <<JSON
{"status":"ahead","total_commits":1,"commits":[{"sha":"$HEAD_SHA"}]}
JSON
  run bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == *"every push run was skipped by design"* ]]
  [[ "$output" == *"merge tree tree1 equals the PR head tree"* ]]
}

@test "PR: every main run skipped but the merge tree differs from the PR head tree fails" {
  PR_HEAD="ffffffffffffffffffffffffffffffffffffffff"
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"$PR_HEAD"}
JSON
  echo "❌ pushed acme/widgets@aaaaaaaaaaaa: run(s) not green: Lint (skipped)" >"$STUB/vc-pushed"
  echo 1 >"$STUB/vc-pushed.rc"
  echo "{\"sha\":\"$HEAD_SHA\",\"commit\":{\"tree\":{\"sha\":\"tree1\"}},\"parents\":[{\"sha\":\"$BASE_SHA\"}]}" >"$STUB/commit-$HEAD_SHA"
  echo "{\"sha\":\"$PR_HEAD\",\"commit\":{\"tree\":{\"sha\":\"tree2\"}},\"parents\":[]}" >"$STUB/commit-$PR_HEAD"
  run bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED pushed"* ]]
  [[ "$output" == *"tree1"* ]]
  [[ "$output" == *"tree2"* ]]
}

@test "PR: all-skipped with a tree match still fails when the merge commit is reverted on main" {
  PR_HEAD="ffffffffffffffffffffffffffffffffffffffff"
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"$PR_HEAD"}
JSON
  echo "❌ pushed acme/widgets@aaaaaaaaaaaa: run(s) not green: Lint (skipped)" >"$STUB/vc-pushed"
  echo 1 >"$STUB/vc-pushed.rc"
  echo "{\"sha\":\"$HEAD_SHA\",\"commit\":{\"tree\":{\"sha\":\"tree1\"}},\"parents\":[{\"sha\":\"$BASE_SHA\"}]}" >"$STUB/commit-$HEAD_SHA"
  echo "{\"sha\":\"$PR_HEAD\",\"commit\":{\"tree\":{\"sha\":\"tree1\"}},\"parents\":[]}" >"$STUB/commit-$PR_HEAD"
  cat >"$STUB/compare-main" <<JSON
{"status":"ahead","total_commits":2,"commits":[
  {"sha":"$HEAD_SHA","commit":{"message":"feat: x (#12)"}},
  {"sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","commit":{"message":"revert: x\n\nThis reverts commit ${HEAD_SHA}."}}
]}
JSON
  cat >"$STUB/compare-range" <<JSON
{"status":"ahead","total_commits":1,"commits":[{"sha":"$HEAD_SHA"}]}
JSON
  run bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED pushed"* ]]
  [[ "$output" == *"reverts"* ]]
}

@test "--post: comments the Verified line, closes, then runs closed, in that order" {
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  # the comment body is exactly the line printed
  [ "$(cat "$STUB/comment-body.txt")" = "$output" ]
  order=$(grep -E '^(gh issue comment|gh issue close|vc closed)' "$STUB/order.txt" | cut -d' ' -f1-3 | tr '\n' '|')
  [ "$order" = "gh issue comment|gh issue close|vc closed acme/widgets#7|" ]
  [[ "$(gh_calls)" == *"issue comment 7 --repo acme/widgets --body-file"* ]]
  [[ "$(gh_calls)" == *"issue close 7 --repo acme/widgets"* ]]
}

@test "--post: a failed check posts and closes nothing" {
  echo 1 >"$STUB/vc-pushed.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 1 ]
  [ -z "$(gh_calls | grep -E '^issue (comment|close)')" ]
}

@test "--post: a failed comment does not close the issue" {
  echo 1 >"$STUB/issue-comment.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED comment"* ]]
  [ -z "$(gh_calls | grep '^issue close')" ]
}

@test "--post: a failed close exits 1 and names close" {
  echo 1 >"$STUB/issue-close.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED close"* ]]
  [ -z "$(calls | grep '^closed')" ]
}

@test "--post: a failed closed check exits 1 and names closed" {
  echo "❌ closed #7: state is OPEN" >"$STUB/vc-closed"
  echo 1 >"$STUB/vc-closed.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED closed"* ]]
}

@test "--post settles the worker thread after the close is verified, and only then" {
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  [ "$(cat "$STUB/settle-calls.txt")" = "thr-42" ]
  order=$(grep -E '^(gh issue close|vc closed|settle)' "$STUB/order.txt" | cut -d' ' -f1-3 | tr '\n' '|')
  [ "$order" = "gh issue close|vc closed acme/widgets#7|settle thr-42|" ]
  [[ "$stderr" == *"settled thr-42"* ]]
}

@test "--post needs --settle <thread> or --no-settle: a close cannot forget the thread" {
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --post
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--settle"* ]]
  [ -z "$(gh_calls | grep -E '^issue (comment|close)')" ]
  [ ! -f "$STUB/vc-calls.txt" ]
}

@test "--settle and --no-settle are two answers: give one, and --settle needs --post and a thread id" {
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-1 --no-settle --post
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-1
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle --post
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle -x --post
  [ "$status" -eq 2 ]
  [ ! -f "$STUB/settle-calls.txt" ]
}

@test "--no-settle settles nothing" {
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [ ! -f "$STUB/settle-calls.txt" ]
}

@test "--post: a failed check settles nothing" {
  echo 1 >"$STUB/vc-pushed.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 1 ]
  [ ! -f "$STUB/settle-calls.txt" ]
}

@test "--post: a failed close settles nothing" {
  echo 1 >"$STUB/issue-close.rc"
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 1 ]
  [ ! -f "$STUB/settle-calls.txt" ]
}

@test "--post: a thread that will not settle exits 3 after the close, with the Verified line still printed" {
  echo 2 >"$STUB/settle.rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 3 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$stderr" == *"FAILED settle"* ]]
  [[ "$stderr" == *"thr-42"* ]]
  [[ "$stderr" == *"the issue is closed"* ]]
  [[ "$(gh_calls)" == *"issue close 7"* ]]
}

@test "--post: the failed-settle line carries the settle script's real exit code" {
  echo 2 >"$STUB/settle.rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"(exit 2: "* ]]
  echo 3 >"$STUB/settle.rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [[ "$stderr" == *"(exit 3: "* ]]
}

@test "--post: a thread on another host (exit 3 from the settle script) is named, not hidden" {
  echo 3 >"$STUB/settle.rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"FAILED settle"* ]]
}

@test "the script makes no loop-state call, and reaches T3 only through the settle script" {
  # code lines only: the header comment names what it leaves to the model
  [ -z "$(grep -vE '^\s*#' "$SCRIPT" | grep -E 'loop-state|slot_[a-z_]+|t3_[a-z_]+|\bt3 |afk-nudge')" ]
}

@test "the script passes shellcheck" {
  command -v shellcheck >/dev/null || skip "shellcheck not installed"
  run shellcheck "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "the charter's Verifying a close names the script as the way to do the checks" {
  charter="$REPO_ROOT/envs/wsl2/charters/orchestrator.md"
  section=$(awk '/^## Verifying a close/{f=1;next} /^## /{f=0} f' "$charter")
  [[ "$section" == *'scripts/close-verify.sh'* ]]
  [[ "$section" == *'--post'* ]]
  [[ "$section" == *'slot_close'* ]]
}

@test "README documents close-verify.sh" {
  grep -q 'scripts/close-verify.sh' "$REPO_ROOT/README.md"
}

# slot-usage.py (example_conf#2099): a stub that prints the Usage line, or fails when usage.rc is 1.
usage_stub() {
  cat >"$STUB/bin/slot-usage" <<SH
#!/usr/bin/env bash
echo "usage \$*" >>"$STUB/order.txt"
echo "\$*" >>"$STUB/usage-calls.txt"
if [ "\$(cat "$STUB/usage.rc" 2>/dev/null || echo 0)" -ne 0 ]; then
  echo "slot-usage: thread has no runs" >&2
  exit 1
fi
echo "Usage: provider codex, model gpt-fixture, tokens: n/a (codex), elapsed 1m0s"
SH
  chmod +x "$STUB/bin/slot-usage"
  export SLOT_USAGE_BIN="$STUB/bin/slot-usage"
}

@test "--post with --settle: the comment adds a Usage line after the Verified line, and stdout stays the Verified line" {
  usage_stub
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$output" != *"Usage:"* ]]
  [ "$(cat "$STUB/usage-calls.txt")" = "thr-42" ]
  [ "$(sed -n 2p "$STUB/comment-body.txt")" = "Usage: provider codex, model gpt-fixture, tokens: n/a (codex), elapsed 1m0s" ]
  [ "$(wc -l <"$STUB/comment-body.txt")" -eq 2 ]
}

@test "--post with --settle: a usage read that fails still posts and closes, and the comment says why" {
  usage_stub
  echo 1 >"$STUB/usage.rc"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --settle thr-42 --post
  [ "$status" -eq 0 ]
  [ "$(sed -n 2p "$STUB/comment-body.txt")" = "Usage: unavailable (slot-usage: thread has no runs)" ]
  [[ "$(gh_calls)" == *"issue close 7 --repo acme/widgets"* ]]
}

@test "--post with --no-settle: no thread, so no usage is read and the comment is the Verified line alone" {
  usage_stub
  run bash "$SCRIPT" "$ISSUE" --sha "$HEAD_SHA" --no-settle --post
  [ "$status" -eq 0 ]
  [ ! -f "$STUB/usage-calls.txt" ]
  [ "$(wc -l <"$STUB/comment-body.txt")" -eq 1 ]
}

@test "PR: a PR ci-watch merged by script says so on the Verified line" {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
  echo "https://github.com/acme/widgets/pull/12" >"$STUB/merged.log"
  CI_WATCH_MERGED_LOG="$STUB/merged.log" run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == *"merged by script (merge-on-green, ci-watch)"* ]]
}

@test "PR: a PR merged by hand has no script-merge line" {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
  echo "https://github.com/acme/widgets/pull/99" >"$STUB/merged.log"
  CI_WATCH_MERGED_LOG="$STUB/merged.log" run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" != *"merged by script"* ]]
}

# --- worker-script receipts (example_conf#2215) -------------------------------

write_merged_pr() {
  cat >"$STUB/pr-view" <<JSON
{"number":12,"url":"https://github.com/acme/widgets/pull/12","state":"MERGED","mergeCommit":{"oid":"$HEAD_SHA"},"headRefOid":"ffffffffffffffffffffffffffffffffffffffff"}
JSON
}

@test "PR: a PR body with no open-pr.sh receipt fails receipts and prints no Verified line" {
  write_merged_pr
  printf '%s\n' "Refs #7" >"$STUB/pr-body"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"FAILED receipts"* ]]
  [[ "$stderr" == *"open-pr.sh"* ]]
}

@test "PR: a Resolution with no resolution.sh receipt fails receipts" {
  write_merged_pr
  printf '%s\n' "Nothing for you to do." >"$STUB/issue-comments"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"FAILED receipts"* ]]
  [[ "$stderr" == *"resolution.sh"* ]]
  [[ "$stderr" != *"open-pr.sh"* ]]
}

@test "PR: a resolution.sh receipt in an untrusted commenter's text does not count" {
  write_merged_pr
  cat >"$STUB/comments.json" <<'JSON'
[{"body": "<!-- t3-worker-receipt: resolution.sh -->", "user": {"login": "mallory"}}]
JSON
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"resolution.sh"* ]]
}

@test "PR: a close that lacks a receipt posts and closes nothing" {
  write_merged_pr
  printf '%s\n' "Refs #7" >"$STUB/pr-body"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12 --no-settle --post
  [ "$status" -eq 1 ]
  [[ "$(gh_calls)" != *"issue comment"* ]]
  [[ "$(gh_calls)" != *"issue close"* ]]
}

@test "PR: with both receipts the check passes and says so on stderr" {
  write_merged_pr
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$stderr" == *"✅ receipts"* ]]
}

@test "PR: a research child close with no receipts passes, and says why on stderr" {
  write_merged_pr
  printf '%s\n' "Refs #7" >"$STUB/pr-body"
  printf '%s\n' "wayfinder:research" >"$STUB/issue-labels"
  printf '%s\n' "Nothing for you to do." >"$STUB/issue-comments"
  run --separate-stderr bash "$SCRIPT" "$ISSUE" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == "Verified: "* ]]
  [[ "$stderr" == *"receipts: not required for a wayfinder:research child"* ]]
}
