#!/usr/bin/env bats
#
# scripts/worker-setup.sh (config#1882, config#1821 step 4): the T3 worktree setup script. It
# pins the host's deploy-copy SHA, writes a status line, probes the GitHub quota and runs the
# repo's install through heavy-lock.sh. It fails open: every failure is a `degraded` status, and
# the script always exits 0 so a launch never waits on it.

load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/worker-setup.sh"
  WORK="$BATS_TEST_TMPDIR/worktree"
  DEPLOY="$BATS_TEST_TMPDIR/deploy"
  BIN="$BATS_TEST_TMPDIR/bin"
  LOG="$BATS_TEST_TMPDIR/calls.log"
  mkdir -p "$BIN"
  : >"$LOG"
  export GIT_CONFIG_GLOBAL=/dev/null

  make_repo "$WORK"
  make_repo "$DEPLOY"
  git -C "$DEPLOY" update-ref refs/remotes/origin/deploy HEAD
  mkdir -p "$DEPLOY/scripts"

  cat >"$DEPLOY/scripts/gh-quota.sh" <<'STUB'
#!/usr/bin/env bash
exit "${STUB_QUOTA_RC:-0}"
STUB
  cat >"$DEPLOY/scripts/heavy-lock.sh" <<STUB
#!/usr/bin/env bash
printf 'HEAVY_LOCK=%s NODE_OPTIONS=%s\n' "\$*" "\${NODE_OPTIONS:-}" >>"$LOG"
exec "\$@"
STUB
  cat >"$BIN/pnpm" <<STUB
#!/usr/bin/env bash
printf 'PNPM=%s\n' "\$*" >>"$LOG"
exit "\${STUB_PNPM_RC:-0}"
STUB
  chmod +x "$DEPLOY/scripts/gh-quota.sh" "$DEPLOY/scripts/heavy-lock.sh" "$BIN/pnpm"

  export WORKER_SETUP_DEPLOY_COPY="$DEPLOY"
  export PATH="$BIN:$PATH"
  unset STUB_QUOTA_RC STUB_PNPM_RC NODE_OPTIONS
}

# make_repo <dir>: a minimal git repo with an origin/main ref and one commit.
make_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  echo "init" >"$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "chore: init"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
}

state_dir() {
  echo "$WORK/.git/t3-worker"
}

@test "pins the deploy-copy SHA and writes status ok" {
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$(state_dir)/status")" = "ok" ]
  [ "$(cat "$(state_dir)/pin")" = "$(git -C "$DEPLOY" rev-parse origin/deploy)" ]
  [[ "$output" == *"worker-setup: ok"* ]]
}

@test "re-running is idempotent: same pin, same status, exit 0" {
  cd "$WORK"
  bash "$SCRIPT"
  first="$(cat "$(state_dir)/pin")"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$(state_dir)/pin")" = "$first" ]
  [ "$(cat "$(state_dir)/status")" = "ok" ]
}

@test "a missing deploy copy is degraded and fails open" {
  export WORKER_SETUP_DEPLOY_COPY="$BATS_TEST_TMPDIR/no-such-copy"
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$(state_dir)/status")" == degraded:*"no deploy copy"* ]]
  [ ! -e "$(state_dir)/pin" ]
  [[ "$output" == *"degraded"* ]]
}

@test "a deploy copy with no origin/deploy ref is degraded" {
  git -C "$DEPLOY" update-ref -d refs/remotes/origin/deploy
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$(state_dir)/status")" == degraded:*"origin/deploy"* ]]
  [ ! -e "$(state_dir)/pin" ]
}

@test "quota below the reserve is degraded, not a failed launch" {
  export STUB_QUOTA_RC=75
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$(state_dir)/status")" == degraded:*"below reserve"* ]]
  [ "$(cat "$(state_dir)/pin")" = "$(git -C "$DEPLOY" rev-parse origin/deploy)" ]
}

@test "a quota probe that cannot run is degraded and fails open" {
  rm "$DEPLOY/scripts/gh-quota.sh"
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$(state_dir)/status")" == degraded:*"quota probe"* ]]
}

@test "install runs through the host-local heavy-lock with the heap cap" {
  echo '{}' >"$WORK/package.json"
  echo 'lockfileVersion: 9' >"$WORK/pnpm-lock.yaml"
  git -C "$WORK" add package.json pnpm-lock.yaml
  git -C "$WORK" commit -q -m "chore: add manifest"
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'HEAVY_LOCK=pnpm install --frozen-lockfile --prefer-offline NODE_OPTIONS=--max-old-space-size=1536' "$LOG"
  grep -q 'PNPM=install --frozen-lockfile --prefer-offline' "$LOG"
  [ "$(cat "$(state_dir)/status")" = "ok" ]
}

@test "a failed install is degraded and fails open" {
  echo '{}' >"$WORK/package.json"
  echo 'lockfileVersion: 9' >"$WORK/pnpm-lock.yaml"
  git -C "$WORK" add package.json pnpm-lock.yaml
  git -C "$WORK" commit -q -m "chore: add manifest"
  export STUB_PNPM_RC=1
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$(state_dir)/status")" == degraded:*"install failed"* ]]
}

@test "no package manifest means no install is attempted" {
  cd "$WORK"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -q 'PNPM=' "$LOG"
  [ "$(cat "$(state_dir)/status")" = "ok" ]
}

@test "outside a git checkout it warns and exits 0 without writing state" {
  plain="$BATS_TEST_TMPDIR/plain"
  mkdir -p "$plain"
  cd "$plain"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a git checkout"* ]]
}
