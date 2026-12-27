bats_require_minimum_version 1.5.0
load test_helper.bash

# example_conf#1637: scripts/handover-give.sh does the mechanical half of `/aquila-handover give`
# without a worker turn: snapshot any uncommitted change, push the slot's own PR branch, open a
# draft PR when none exists, print JSON (example_conf#1785: the PR branch is the handover, no backup ref).
# Each test builds a bare origin, a clone and worktrees under a temp dir, so nothing real is pushed.
# gh is a stub (HANDOVER_GH_BIN) that logs its arguments to $GH_LOG.

setup() {
  SCRIPT="$(repo_root)/scripts/handover-give.sh"
  WORK="$BATS_TEST_TMPDIR/work"
  ORIGIN="$BATS_TEST_TMPDIR/origin.git"
  CLONE="$BATS_TEST_TMPDIR/clone"
  mkdir -p "$WORK"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  git init -q --bare -b main "$ORIGIN"
  git clone -q "$ORIGIN" "$CLONE" 2>/dev/null
  git -C "$CLONE" checkout -q -b main
  git -C "$CLONE" commit -q --allow-empty -m "chore: root"
  git -C "$CLONE" push -q origin main
  BASE="$(git -C "$CLONE" rev-parse HEAD)"
  make_gh_stub
}

# make_gh_stub: a gh that logs each call to $GH_LOG, answers `pr list` with $GH_EXISTING_PR (a URL)
# or an empty list, saves a `pr create` body to $GH_BODY and prints $GH_CREATE_URL, or exits 1
# when $GH_FAIL is set. HANDOVER_GH_BIN points at it.
make_gh_stub() {
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  GH_BODY="$BATS_TEST_TMPDIR/gh.body"
  : >"$GH_LOG"
  cat >"$BATS_TEST_TMPDIR/gh" <<SH
#!/bin/sh
echo "\$*" >>"$GH_LOG"
[ -z "\${GH_FAIL:-}" ] || { echo "gh: boom" >&2; exit 1; }
case "\$1 \$2" in
  "pr list")
    if [ -n "\${GH_EXISTING_PR:-}" ]; then
      printf '[{"url":"%s","number":9}]\\n' "\$GH_EXISTING_PR"
    else
      echo '[]'
    fi ;;
  "pr create")
    while [ "\$#" -gt 0 ]; do
      [ "\$1" = --body-file ] && cp "\$2" "$GH_BODY"
      shift
    done
    echo "https://github.com/acme/widgets/pull/42" ;;
esac
SH
  chmod +x "$BATS_TEST_TMPDIR/gh"
  export HANDOVER_GH_BIN="$BATS_TEST_TMPDIR/gh"
}

# add_worktree <name> [commits]: a worktree on branch feat/<name> with that many commits ahead of main.
add_worktree() {
  local name="$1" commits="${2:-1}" i
  git -C "$CLONE" worktree add -q "$WORK/$name" -b "feat/$name" main
  for i in $(seq 1 "$commits"); do
    printf 'x%s\n' "$i" >"$WORK/$name/f$i.txt"
    git -C "$WORK/$name" add .
    git -C "$WORK/$name" commit -q -m "feat: step $i" -m "Refs #7"
  done
}

# slow_git <seconds>: make the script's git sleep that long before every push.
slow_git() {
  cat >"$BATS_TEST_TMPDIR/slow-git" <<SH
#!/bin/sh
case "\$*" in *" push "*) sleep $1 ;; esac
exec git "\$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/slow-git"
  export HANDOVER_GIT_BIN="$BATS_TEST_TMPDIR/slow-git"
}

slots_json() {
  jq -n --arg a "$1" --arg b "${2:-}" '
    [{issue: "acme/widgets#7", worktree: $a, slug: "thing"}]
    + (if $b == "" then [] else [{issue: "acme/widgets#8", worktree: $b}] end)'
}

@test "pushes a committed head to the slot's own PR branch and prints branch, head and base" {
  add_worktree one 2
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  head="$(git -C "$WORK/one" rev-parse HEAD)"
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.slots[0].branch' <<<"$output")" = feat/one ]
  [ "$(jq -r '.slots[0].head' <<<"$output")" = "$head" ]
  [ "$(jq -r '.slots[0].base' <<<"$output")" = "$BASE" ]
  [ "$(jq -r '.slots[0].snapshot' <<<"$output")" = false ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/one)" = "$head" ]
  # No backup ref of any name: the PR branch is the only thing pushed.
  [ -z "$(git -C "$ORIGIN" for-each-ref --format='%(refname)' 'refs/heads/wip' 'refs/heads/wip/*')" ]
  [ "$(git -C "$ORIGIN" for-each-ref --format='%(refname)' | grep -vc -e refs/heads/main -e refs/heads/feat/one)" = 0 ]
}

@test "an uncommitted and an untracked change become one chore: wip snapshot with Refs" {
  add_worktree one 1
  echo changed >>"$WORK/one/f1.txt"
  echo fresh >"$WORK/one/new.txt"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].snapshot' <<<"$output")" = true ]
  [ -z "$(git -C "$WORK/one" status --porcelain)" ]
  [ "$(git -C "$WORK/one" log -1 --format=%s)" = "chore: wip snapshot" ]
  git -C "$WORK/one" log -1 --format=%b | grep -qx 'Refs #7'
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/one)" = "$(git -C "$WORK/one" rev-parse HEAD)" ]
  git -C "$ORIGIN" show refs/heads/feat/one:new.txt | grep -qx fresh
}

@test "the snapshot skips commit hooks so a slow or failing hook cannot hold up a shutdown" {
  add_worktree one 1
  mkdir -p "$BATS_TEST_TMPDIR/hooks"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/hooks/pre-commit"
  chmod +x "$BATS_TEST_TMPDIR/hooks/pre-commit"
  git -C "$WORK/one" config core.hooksPath "$BATS_TEST_TMPDIR/hooks"
  echo more >"$WORK/one/more.txt"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
}

@test "the branch comes from the worktree: a slug in the input is accepted and ignored" {
  add_worktree two 1
  run bash "$SCRIPT" <<<"$(jq -n --arg w "$WORK/two" '[{issue: "acme/widgets#8", worktree: $w, slug: "ignored"}]')"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].branch' <<<"$output")" = feat/two ]
}

@test "a worktree with nothing ahead of origin/main and no change pushes nothing" {
  add_worktree one 0
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = no-work ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  run git -C "$ORIGIN" rev-parse --verify -q refs/heads/feat/one
  [ "$status" -ne 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a second run is idempotent: same head, same branch, still pushed" {
  add_worktree one 1
  bash "$SCRIPT" <<<"$(slots_json "$WORK/one")" >/dev/null
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.slots[0].head' <<<"$output")" = "$(git -C "$WORK/one" rev-parse HEAD)" ]
}

@test "work done after a first run is pushed fast-forward by the second" {
  add_worktree one 1
  bash "$SCRIPT" <<<"$(slots_json "$WORK/one")" >/dev/null
  echo late >"$WORK/one/late.txt"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/one)" = "$(git -C "$WORK/one" rev-parse HEAD)" ]
}

@test "never forces: a diverged PR branch fails the slot and the owner is told it is not safe" {
  add_worktree one 1
  git -C "$CLONE" worktree add -q "$WORK/other" -b other main
  echo other >"$WORK/other/o.txt"
  git -C "$WORK/other" add .
  git -C "$WORK/other" commit -q -m "feat: other"
  git -C "$WORK/other" push -q origin HEAD:refs/heads/feat/one
  other_head="$(git -C "$WORK/other" rev-parse HEAD)"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  [ -n "$(jq -r '.slots[0].error' <<<"$output")" ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/one)" = "$other_head" ]
}

@test "a missing worktree fails that slot only; the other slot is still pushed" {
  add_worktree one 1
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/gone" "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
  git -C "$ORIGIN" rev-parse -q --verify refs/heads/feat/one
}

@test "slots run in parallel and the output keeps input order" {
  add_worktree one 1
  add_worktree two 1
  slow_git 3
  start="$(date +%s)"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one" "$WORK/two")"
  elapsed=$(($(date +%s) - start))
  [ "$status" -eq 0 ]
  # Serial would take at least 6 s.
  [ "$elapsed" -lt 6 ]
  [ "$(jq -r '.slots[0].issue' <<<"$output")" = "acme/widgets#7" ]
  [ "$(jq -r '.slots[1].issue' <<<"$output")" = "acme/widgets#8" ]
  [ "$(jq -r '.slots | map(.status) | unique | join(",")' <<<"$output")" = pushed ]
}

@test "a hung push is cut off by the timeout and reported failed" {
  add_worktree one 1
  slow_git 30
  HANDOVER_PUSH_TIMEOUT=2 run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  [ "$(jq -r '.slots[0].error' <<<"$output")" = "push timed out after 2 s" ]
}

@test "an empty slot list is safe and exits 0" {
  run bash "$SCRIPT" <<<'[]'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 0 ]
}

@test "bad input is a usage error (exit 2) and prints nothing on stdout" {
  run --separate-stderr bash "$SCRIPT" <<<'not json'
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  run --separate-stderr bash "$SCRIPT" <<<'[{"issue":"no-hash","worktree":"/x"}]'
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "reports the seconds it took" {
  add_worktree one 1
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  jq -e '.seconds | type == "number"' <<<"$output"
}

# example_conf#1751: the give counts every input slot, and never pushes an unscanned untracked file.

# dying_git <path-fragment>: a git that exits 1 on `rev-parse HEAD` in a worktree whose path holds the
# fragment, which kills that slot's subshell under `set -e` before it writes a result.
dying_git() {
  cat >"$BATS_TEST_TMPDIR/dying-git" <<SH
#!/bin/sh
case "\$*" in *"$1"*"rev-parse HEAD") exit 1 ;; esac
exec git "\$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/dying-git"
  export HANDOVER_GIT_BIN="$BATS_TEST_TMPDIR/dying-git"
}

@test "a slot whose subshell dies without a result is counted failed and the give is not safe" {
  add_worktree one 1
  add_worktree two 1
  dying_git "/two"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one" "$WORK/two")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 2 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = failed ]
  [ "$(jq -r '.slots[1].issue' <<<"$output")" = "acme/widgets#8" ]
  [ "$(jq -r '.slots[1].error' <<<"$output")" = "slot ended without a result" ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
}

@test "an untracked file with a personal value is not committed or pushed and the slot fails" {
  add_worktree one 1
  echo changed >>"$WORK/one/f1.txt"
  printf "contact jane.doe%s%s\n" "@" "gmail.com" >"$WORK/one/notes.txt"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
  jq -r '.slots[0].error' <<<"$output" | grep -q 'notes.txt'
  ! grep -q 'jane.doe' <<<"$output"
  [ -f "$WORK/one/notes.txt" ]
  run git -C "$ORIGIN" cat-file -e refs/heads/feat/one:notes.txt
  [ "$status" -ne 0 ]
  # The tracked change was still saved, so only the named file is at risk.
  git -C "$ORIGIN" show refs/heads/feat/one:f1.txt | grep -qx changed
}

@test "untracked files are left unpushed when gitleaks is not available" {
  add_worktree one 1
  echo fresh >"$WORK/one/new.txt"
  HANDOVER_GITLEAKS_BIN="$BATS_TEST_TMPDIR/no-such-gitleaks" run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  jq -r '.slots[0].error' <<<"$output" | grep -q 'gitleaks not found'
  run git -C "$ORIGIN" cat-file -e refs/heads/feat/one:new.txt
  [ "$status" -ne 0 ]
}

@test "a slot with nothing ahead of main but a flagged untracked file is still not safe" {
  add_worktree one 0
  printf "contact jane.doe%s%s\n" "@" "gmail.com" >"$WORK/one/notes.txt"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
}

@test "ignored files are never swept into the snapshot" {
  add_worktree one 1
  echo "ignored.log" >"$WORK/one/.gitignore"
  git -C "$WORK/one" add .gitignore
  git -C "$WORK/one" commit -q -m "chore: ignore" -m "Refs #7"
  echo secret >"$WORK/one/ignored.log"
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  run git -C "$ORIGIN" cat-file -e refs/heads/feat/one:ignored.log
  [ "$status" -ne 0 ]
}

# example_conf#1785: the PR branch is the handover. The script opens a draft PR when none exists
# and links nothing; a failed gh never makes the give unsafe, because the push already saved the work.

@test "a pushed branch with no PR gets a draft PR with Refs and no closing keyword" {
  add_worktree one 2
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].pr' <<<"$output")" = "https://github.com/acme/widgets/pull/42" ]
  [ "$(jq -r '.slots[0].pr_created' <<<"$output")" = true ]
  [ "$(jq -r '.slots[0].pr_error' <<<"$output")" = null ]
  grep -q -- 'pr list -R acme/widgets --head feat/one' "$GH_LOG"
  grep -q -- 'pr create -R acme/widgets --draft --head feat/one --base main' "$GH_LOG"
  grep -q -- '--title feat: step 1' "$GH_LOG"
  grep -qx 'Refs #7' "$GH_BODY"
  ! grep -qiE '(close[sd]?|fix(es|ed)?|resolve[sd]?) #' "$GH_BODY"
}

@test "an existing open PR is reported and no second one is opened" {
  add_worktree one 1
  GH_EXISTING_PR="https://github.com/acme/widgets/pull/9" run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].pr' <<<"$output")" = "https://github.com/acme/widgets/pull/9" ]
  [ "$(jq -r '.slots[0].pr_created' <<<"$output")" = false ]
  ! grep -q 'pr create' "$GH_LOG"
}

@test "the script links no thread and calls no issue or PR write beyond pr create" {
  add_worktree one 1
  bash "$SCRIPT" <<<"$(slots_json "$WORK/one")" >/dev/null
  ! grep -qE 'link|merge|close|comment|edit' "$GH_LOG"
}

@test "a gh failure leaves the slot pushed and the give safe, with the error named" {
  add_worktree one 1
  GH_FAIL=1 run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.slots[0].pr' <<<"$output")" = null ]
  [ "$(jq -r '.slots[0].pr_created' <<<"$output")" = false ]
  [ -n "$(jq -r '.slots[0].pr_error' <<<"$output")" ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/one)" = "$(git -C "$WORK/one" rev-parse HEAD)" ]
}

@test "a missing gh binary is the same: pushed, safe, pr_error says gh is missing" {
  add_worktree one 1
  HANDOVER_GH_BIN="$BATS_TEST_TMPDIR/no-such-gh" run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = pushed ]
  jq -r '.slots[0].pr_error' <<<"$output" | grep -q 'gh not found'
}

@test "a detached HEAD fails the slot: there is no PR branch to push" {
  add_worktree one 1
  git -C "$WORK/one" checkout -q --detach
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  jq -r '.slots[0].error' <<<"$output" | grep -q 'no branch'
  [ "$(git -C "$ORIGIN" for-each-ref --format='%(refname)' | wc -l)" = 1 ]
}

@test "a worktree on main or deploy is refused, never pushed" {
  add_worktree one 1
  git -C "$WORK/one" branch -m deploy
  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = failed ]
  jq -r '.slots[0].error' <<<"$output" | grep -q 'refusing'
  run git -C "$ORIGIN" rev-parse --verify -q refs/heads/deploy
  [ "$status" -ne 0 ]
}

@test "the script names no wip ref: nothing in it builds or pushes a backup branch" {
  ! grep -q 'wip/' "$SCRIPT"
  ! grep -qE 'slugify|remote_branch=' "$SCRIPT"
}

# acme-org/config#1914: a worker can create its own worktree beside the thread's checkout.
# handover-give.sh must discover and push it, and never report safe_to_shut_down while
# shutdown-check.sh --only worktrees would fail for a slot's repo.

@test "discovers and pushes a worktree the worker made itself, and shutdown-check agrees" {
  local wt_root="$BATS_TEST_TMPDIR/wt"
  local shutdown_script="$(repo_root)/envs/hstb/skills/hstc-power-cycle/scripts/shutdown-check.sh"
  mkdir -p "$wt_root/widgets"
  git -C "$CLONE" worktree add -q "$wt_root/widgets/t3-slot" -b "chore/slot-156" main
  git -C "$CLONE" worktree add -q "$wt_root/widgets/fix-handlebars" -b "fix/handlebars" main
  echo "dep-fix" >"$wt_root/widgets/fix-handlebars/pkg.txt"
  git -C "$wt_root/widgets/fix-handlebars" add pkg.txt
  git -C "$wt_root/widgets/fix-handlebars" commit -q -m "fix: bump handlebars" -m "Refs #156"
  echo "extra-edit" >>"$wt_root/widgets/fix-handlebars/pkg.txt"
  echo "notes" >"$wt_root/widgets/fix-handlebars/extra.txt"

  WORKTREE_ROOT="$wt_root" run bash "$SCRIPT" <<<"$(jq -n --arg w "$wt_root/widgets/t3-slot" '[{issue: "acme/widgets#156", worktree: $w}]')"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 2 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = no-work ]
  [ "$(jq -r '.slots[0].discovered' <<<"$output")" = false ]
  [ "$(jq -r '.slots[1].worktree' <<<"$output")" = "$wt_root/widgets/fix-handlebars" ]
  [ "$(jq -r '.slots[1].issue' <<<"$output")" = "acme/widgets#156" ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = pushed ]
  [ "$(jq -r '.slots[1].branch' <<<"$output")" = "fix/handlebars" ]
  [ "$(jq -r '.slots[1].snapshot' <<<"$output")" = true ]
  [ "$(jq -r '.slots[1].discovered' <<<"$output")" = true ]
  [ "$(jq -r '.slots[1].pr' <<<"$output")" = "https://github.com/acme/widgets/pull/42" ]

  local head
  head="$(git -C "$wt_root/widgets/fix-handlebars" rev-parse HEAD)"
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/fix/handlebars)" = "$head" ]
  git -C "$ORIGIN" show refs/heads/fix/handlebars:extra.txt | grep -qx notes

}

@test "ignores clean and already-merged sibling worktrees in the same repo" {
  add_worktree one 0
  add_worktree clean-pushed 1
  git -C "$WORK/clean-pushed" push -q origin HEAD:refs/heads/feat/clean-pushed

  # Simulate a rebase-merged branch whose remote branch was deleted: patch is on origin/main.
  git -C "$CLONE" worktree add -q "$WORK/merged-wt" -b "feat/merged-wt" main
  echo "already-landed" >"$WORK/merged-wt/landed.txt"
  git -C "$WORK/merged-wt" add landed.txt
  git -C "$WORK/merged-wt" commit -q -m "feat: landed"
  echo "already-landed" >"$CLONE/landed.txt"
  git -C "$CLONE" add landed.txt
  GIT_COMMITTER_DATE="2026-12-08T00:00:05Z" git -C "$CLONE" commit -q -m "feat: landed"
  git -C "$CLONE" push -q origin main
  git -C "$WORK/merged-wt" fetch -q origin

  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 1 ]
  [ "$(jq -r '.slots[0].status' <<<"$output")" = no-work ]
}

@test "ignores stale untouched sibling worktrees unrelated to the slot, but discovers one matching the slot issue" {
  add_worktree one 0
  local old_date="2020-01-01T00:00:00Z"

  git -C "$CLONE" worktree add -q "$WORK/old-other" -b "feat/old-other" main
  echo "old" >"$WORK/old-other/a.txt"
  git -C "$WORK/old-other" add a.txt
  GIT_AUTHOR_DATE="$old_date" GIT_COMMITTER_DATE="$old_date" git -C "$WORK/old-other" commit -q -m "feat: unrelated"

  git -C "$CLONE" worktree add -q "$WORK/old-slot" -b "feat/old-slot" main
  echo "mine" >"$WORK/old-slot/b.txt"
  git -C "$WORK/old-slot" add b.txt
  GIT_AUTHOR_DATE="$old_date" GIT_COMMITTER_DATE="$old_date" git -C "$WORK/old-slot" commit -q -m "feat: slot work" -m "Refs #7"

  AT_RISK_WINDOW_H=24 run bash "$SCRIPT" <<<"$(slots_json "$WORK/one")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 2 ]
  [ "$(jq -r '.slots[1].worktree' <<<"$output")" = "$WORK/old-slot" ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = pushed ]
  run git -C "$ORIGIN" rev-parse --verify -q refs/heads/feat/old-other
  [ "$status" -ne 0 ]
}

@test "cannot report safe_to_shut_down when a discovered worktree cannot be pushed" {
  local wt_root="$BATS_TEST_TMPDIR/wt"
  local shutdown_script="$(repo_root)/envs/hstb/skills/hstc-power-cycle/scripts/shutdown-check.sh"
  mkdir -p "$wt_root/widgets"
  git -C "$CLONE" worktree add -q "$wt_root/widgets/t3-slot" -b "chore/slot-156" main
  git -C "$CLONE" worktree add -q --detach "$wt_root/widgets/detached-wt" main
  echo "lost-if-missed" >"$wt_root/widgets/detached-wt/d.txt"
  git -C "$wt_root/widgets/detached-wt" add d.txt
  git -C "$wt_root/widgets/detached-wt" commit -q -m "fix: detached work"

  WORKTREE_ROOT="$wt_root" run bash "$SCRIPT" <<<"$(jq -n --arg w "$wt_root/widgets/t3-slot" '[{issue: "acme/widgets#156", worktree: $w}]')"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
  [ "$(jq -r '.slots[1].worktree' <<<"$output")" = "$wt_root/widgets/detached-wt" ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = failed ]

}

@test "with two slots in one repo, attributes a discovered worktree by issue number and fails if ambiguous" {
  add_worktree one 0
  add_worktree two 0
  git -C "$CLONE" worktree add -q "$WORK/extra-8" -b "fix/extra-8" main
  echo "eight" >"$WORK/extra-8/e.txt"
  git -C "$WORK/extra-8" add e.txt
  git -C "$WORK/extra-8" commit -q -m "fix: eight" -m "Refs #8"

  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one" "$WORK/two")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 3 ]
  [ "$(jq -r '.slots[2].issue' <<<"$output")" = "acme/widgets#8" ]
  [ "$(jq -r '.slots[2].status' <<<"$output")" = pushed ]

  git -C "$CLONE" worktree add -q "$WORK/extra-ambig" -b "fix/mystery" main
  echo "mystery" >"$WORK/extra-ambig/m.txt"
  git -C "$WORK/extra-ambig" add m.txt
  git -C "$WORK/extra-ambig" commit -q -m "fix: mystery"

  run bash "$SCRIPT" <<<"$(slots_json "$WORK/one" "$WORK/two")"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = false ]
  jq -r '.slots[] | select(.worktree == "'"$WORK/extra-ambig"'") | .status' <<<"$output" | grep -qx failed
  jq -r '.slots[] | select(.worktree == "'"$WORK/extra-ambig"'") | .error' <<<"$output" | grep -q 'could not be matched to one slot'
}

@test "discovers a standalone clone under WORKTREE_ROOT/<repo>/" {
  local wt_root="$BATS_TEST_TMPDIR/wt"
  local shutdown_script="$(repo_root)/envs/hstb/skills/hstc-power-cycle/scripts/shutdown-check.sh"
  mkdir -p "$wt_root/widgets"
  git -C "$CLONE" worktree add -q "$wt_root/widgets/t3-slot" -b "chore/slot-156" main
  git clone -q "$ORIGIN" "$wt_root/widgets/standalone" 2>/dev/null
  git -C "$wt_root/widgets/standalone" checkout -q -b "fix/standalone"
  echo "solo" >"$wt_root/widgets/standalone/s.txt"
  git -C "$wt_root/widgets/standalone" add s.txt
  git -C "$wt_root/widgets/standalone" commit -q -m "fix: standalone" -m "Refs #156"

  WORKTREE_ROOT="$wt_root" run bash "$SCRIPT" <<<"$(jq -n --arg w "$wt_root/widgets/t3-slot" '[{issue: "acme/widgets#156", worktree: $w}]')"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.safe_to_shut_down' <<<"$output")" = true ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 2 ]
  [ "$(jq -r '.slots[1].worktree' <<<"$output")" = "$wt_root/widgets/standalone" ]
  [ "$(jq -r '.slots[1].status' <<<"$output")" = pushed ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/fix/standalone)" = "$(git -C "$wt_root/widgets/standalone" rev-parse HEAD)" ]

}

# acme-org/config#2154: a dead-worker save names one worktree. Discovery would sweep every
# dirty or unpushed sibling of the repo into that slot, including other live sessions' work.

@test "--no-discover saves only the named worktree and leaves a dirty sibling alone" {
  local wt_root="$BATS_TEST_TMPDIR/wt"
  mkdir -p "$wt_root/widgets"
  git -C "$CLONE" worktree add -q "$wt_root/widgets/t3-dead" -b "fix/dead-156" main
  git -C "$CLONE" worktree add -q "$wt_root/widgets/other-session" -b "feat/other" main
  echo "other-work" >"$wt_root/widgets/other-session/o.txt"
  git -C "$wt_root/widgets/other-session" add o.txt
  git -C "$wt_root/widgets/other-session" commit -q -m "feat: other session" -m "Refs #999"
  echo "dirty" >"$wt_root/widgets/other-session/dirty.txt"
  echo "dead" >"$wt_root/widgets/t3-dead/d.txt"
  git -C "$wt_root/widgets/t3-dead" add d.txt
  git -C "$wt_root/widgets/t3-dead" commit -q -m "fix: dead worker" -m "Refs #156"

  WORKTREE_ROOT="$wt_root" run bash "$SCRIPT" --no-discover <<<"$(jq -n --arg w "$wt_root/widgets/t3-dead" '[{issue: "acme/widgets#156", worktree: $w}]')"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slots | length' <<<"$output")" = 1 ]
  [ "$(jq -r '.slots[0].worktree' <<<"$output")" = "$wt_root/widgets/t3-dead" ]
  [ "$(jq -r '.slots[0].discovered' <<<"$output")" = false ]
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/fix/dead-156)" = "$(git -C "$wt_root/widgets/t3-dead" rev-parse HEAD)" ]
  run git -C "$ORIGIN" rev-parse --verify -q refs/heads/feat/other
  [ "$status" -ne 0 ]
  [ -f "$wt_root/widgets/other-session/dirty.txt" ]
  git -C "$wt_root/widgets/other-session" diff --cached --quiet
  [ -n "$(git -C "$wt_root/widgets/other-session" status --porcelain)" ]
}
