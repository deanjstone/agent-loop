load test_helper.bash

# scripts/worker/start.sh, open-pr.sh and resolution.sh (config#1883, config#1821 step 5):
# the three worker scripts that replace the brief's hand-run git, gh and Resolution steps.
# Each refusal below is a rule the brief used to carry in prose.

setup() {
  ROOT="$(repo_root)"
  START="$ROOT/scripts/worker/start.sh"
  OPEN_PR="$ROOT/scripts/worker/open-pr.sh"
  RESOLUTION="$ROOT/scripts/worker/resolution.sh"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  mkdir -p "$HOME/bin"
  GH_CALLS="$HOME/gh-calls"
  export GH_CALLS
  cat >"$HOME/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_CALLS:-/dev/null}"
prev=""
for arg in "$@"; do
  [ "$prev" = --body-file ] && cp "$arg" "$HOME/posted-body.txt"
  prev="$arg"
done
case "$1 $2" in
  "pr create") echo "https://github.com/acme/widgets/pull/7" ;;
  "pr view") [ -n "${PR_STATE:-}" ] || exit 1; echo "$PR_STATE" ;;
  "issue comment") echo "https://github.com/acme/widgets/issues/1#issuecomment-9" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$HOME/bin/gh"
  export GH_BIN="$HOME/bin/gh"

  cat >"$HOME/verify-claim.sh" <<'SH'
#!/usr/bin/env bash
echo "verify-claim $*"
exit "${VERIFY_EXIT:-0}"
SH
  chmod +x "$HOME/verify-claim.sh"
  export VERIFY_CLAIM_BIN="$HOME/verify-claim.sh"

  ORIGIN="$HOME/origin.git"
  git init -q --bare -b main "$ORIGIN"
  REPO="$HOME/repos/widgets"
  git init -q -b main "$REPO"
  echo hi >"$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -q -m "chore: init"
  git -C "$REPO" remote add origin "$ORIGIN"
  git -C "$REPO" push -q origin main
  git -C "$REPO" switch -q -c feat/widget
  echo change >>"$REPO/README.md"
  git -C "$REPO" commit -qam "feat: widget"

  BODY="$HOME/body.md"
}

teardown() {
  teardown_fake_home
}

write_body() {
  printf '%s\n' "$@" >"$BODY"
}

@test "start.sh refuses a branch without a commit-type prefix" {
  run bash "$START" widget-branch "$REPO"
  [ "$status" -eq 2 ]
  [[ "$output" == *"commit-type prefix"* ]]
}

@test "start.sh creates the worktree off origin/main under ~/.t3/worktrees" {
  run bash "$START" feat/worker-scripts "$REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "$HOME/.t3/worktrees/widgets/feat-worker-scripts" ]
  [ -f "$HOME/.t3/worktrees/widgets/feat-worker-scripts/README.md" ]
  run git -C "$HOME/.t3/worktrees/widgets/feat-worker-scripts" rev-parse HEAD
  [ "$output" = "$(git -C "$REPO" rev-parse origin/main)" ]
}

@test "start.sh refuses an existing branch" {
  run bash "$START" feat/widget "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already exists"* ]]
}

@test "open-pr.sh refuses a closing keyword for the issue" {
  write_body "Fixes #5" "" "Refs #5"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"closing keyword"* ]]
}

@test "open-pr.sh refuses a closing keyword in the title" {
  write_body "Refs #5"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "Closes #5: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"closing keyword"* ]]
}

@test "open-pr.sh refuses a closing keyword before a markdown issue link (config#2379)" {
  write_body "Fixes [acme#5](https://github.com/acme/widgets/issues/5)." "" "Refs #5"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"closing keyword"* ]]
}

@test "open-pr.sh refuses a closing keyword before a bare issue URL (config#2379)" {
  write_body "Closes https://github.com/acme/widgets/issues/5" "" "Refs #5"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"closing keyword"* ]]
}

@test "open-pr.sh refuses a body without Refs for the issue" {
  write_body "Summary only."
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Refs #5"* ]]
}

@test "open-pr.sh pushes and opens a draft PR with Refs" {
  write_body "Refs #5" "" "## Test plan" "- [x] local check"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "PR: https://github.com/acme/widgets/pull/7" ]
  grep -q -- "pr create --draft" "$GH_CALLS"
}

@test "resolution.sh refuses a Resolution with the evidence section not last" {
  write_body "Nothing for you to do." "" "## Resolution evidence" "- PR" "## What now works" "- it works"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must be the last section"* ]]
}

@test "resolution.sh refuses a closing keyword in the body" {
  write_body "Nothing for you to do." "" "## What now works" "- works" "## Resolution evidence" "Fixes #1"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"closing keyword"* ]]
}

@test "resolution.sh refuses an owner step that re-runs an installer the deploy workflow already runs (config#2353)" {
  write_body "Run the next step." "" "## Owner steps" "1. \`bash ~/repos/config/scripts/install-hstb.sh\`" "" "## What now works" "- works" "" "## Resolution evidence" "- PR"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"installer"* ]]
  [[ "$output" == *"deploy workflow"* ]]
}

@test "resolution.sh accepts an installer owner step that carries a break-glass reason (config#2353)" {
  write_body "Run the next step." "" "## Owner steps" "1. \`bash ~/repos/config/scripts/install-exhosta.sh\` break-glass: deploy runner is down, reason: hub path unavailable" "" "## What now works" "- works" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [[ "$output" != *"deploy workflow"* ]]
}

@test "resolution.sh posts a well-shaped Resolution and runs verify-claim" {
  write_body "Nothing for you to do." "" "## What now works" "- works" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 0 ]
  grep -q -- "issue comment 1" "$GH_CALLS"
  [[ "$output" == *"verify-claim resolution acme/widgets#1"* ]]
}

@test "resolution.sh fails when verify-claim does not pass" {
  write_body "Nothing for you to do." "" "## What now works" "- works" "" "## Resolution evidence" "- PR"
  export VERIFY_EXIT=1
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"verify-claim resolution failed"* ]]
}

@test "open-pr.sh adds the open-pr.sh receipt to the PR body it creates" {
  write_body "Refs #5" "" "## Test plan" "- [x] local check"
  run bash "$OPEN_PR" --issue acme/widgets#5 --title "feat: widget" --body-file "$BODY" --cwd "$REPO"
  [ "$status" -eq 0 ]
  grep -qF -- "<!-- t3-worker-receipt: open-pr.sh -->" "$HOME/posted-body.txt"
  grep -q -- "Refs #5" "$HOME/posted-body.txt"
  # the caller's file is left as written
  ! grep -qF -- "t3-worker-receipt" "$BODY"
}

@test "resolution.sh adds the resolution.sh receipt to the Resolution it posts" {
  write_body "Nothing for you to do." "" "## What now works" "- works" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 0 ]
  grep -qF -- "<!-- t3-worker-receipt: resolution.sh -->" "$HOME/posted-body.txt"
  ! grep -qF -- "t3-worker-receipt" "$BODY"
}

@test "resolution.sh refuses a claim that a change is on main while its PR is not MERGED (config#2562)" {
  write_body "Nothing for you to do." "" "## What now works" "- the runner pin is on main" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  export PR_STATE=OPEN
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not MERGED"* ]]
  ! grep -q -- "issue comment" "$GH_CALLS"
}

@test "resolution.sh refuses a claim that a change is on main with no PR linked (config#2562)" {
  write_body "Nothing for you to do." "" "## What now works" "- merged to main" "" "## Resolution evidence" "- commit abc123"
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no PR linked"* ]]
}

@test "resolution.sh accepts a claim that a change is on main once its PR is MERGED (config#2562)" {
  write_body "Nothing for you to do." "" "## What now works" "- the runner pin is on main" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  export PR_STATE=MERGED
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 0 ]
  grep -q -- "issue comment 1" "$GH_CALLS"
}

@test "resolution.sh accepts an open PR when the Resolution does not claim main (config#2562)" {
  write_body "Nothing for you to do." "" "## What now works" "- PR is open for review" "" "## Resolution evidence" "- PR [#7](https://github.com/acme/widgets/pull/7)"
  export PR_STATE=OPEN
  run bash "$RESOLUTION" --issue acme/widgets#1 --body-file "$BODY"
  [ "$status" -eq 0 ]
}
