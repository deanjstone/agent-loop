#!/usr/bin/env bats
#
# scripts/worker/local-check.sh (config#1880, 1821 step 2): worker local-check wrapper that
# runs checks through the host-local heavy-lock.sh, applies ci-bats-scope.sh on exhosta,
# refuses bare installs and whole-suite runs on exhosta, prints a Verified: line with the
# HEAD SHA, and appends a receipt to $(git rev-parse --git-path t3-worker)/steps.jsonl.

load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/worker/local-check.sh"
  WORK="$BATS_TEST_TMPDIR/work"
  STUB_LOG="$BATS_TEST_TMPDIR/heavy-lock.log"
  STUB_LOCK="$BATS_TEST_TMPDIR/heavy-lock-stub.sh"
  mkdir -p "$WORK"

  # Stub heavy-lock.sh: logs NODE_OPTIONS and the command it receives, then runs it.
  cat >"$STUB_LOCK" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'HEAVY_LOCK_CALLED=1\nNODE_OPTIONS=%s\nCMD=%s\n' "${NODE_OPTIONS:-}" "$*" >>"$STUB_LOG"
export HEAVY_LOCK_HELD=1
exec "$@"
STUB
  chmod +x "$STUB_LOCK"

  export STUB_LOG
  export GIT_CONFIG_GLOBAL=/dev/null
  export LOCAL_CHECK_HEAVY_LOCK="$STUB_LOCK"
  export LOCAL_CHECK_HOST="hstb"
  unset HEAVY_LOCK_HELD HEAVY_LOCK_MEMORY_MAX NODE_OPTIONS LOCAL_CHECK_EXHOSTA_MAX_FILES LOCAL_CHECK_SKIP_INSTALL_CHECK
}

# make_repo <dir>: create a minimal git repo with an origin/main ref and one commit.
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

@test "local-check.sh --help prints usage and exits 0" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"usage:"* ]]
}

@test "local-check.sh rejects unknown flags with exit 2" {
  run bash "$SCRIPT" --no-such-flag
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage:"* ]]
}

@test "local-check.sh rejects invalid --host values with exit 2" {
  run bash "$SCRIPT" --host mars
  [ "$status" -eq 2 ]
}

@test "local-check.sh runs scripts/check.sh through heavy-lock.sh, sets NODE_OPTIONS, prints Verified: with HEAD SHA, and writes steps.jsonl" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  cat >"$WORK/repo/scripts/check.sh" <<'CHK'
#!/usr/bin/env bash
echo "check ran args=[$*]"
CHK
  chmod +x "$WORK/repo/scripts/check.sh"
  sha="$(git -C "$WORK/repo" rev-parse HEAD)"
  short_sha="${sha:0:7}"

  run bash "$SCRIPT" --repo "$WORK/repo"
  [ "$status" -eq 0 ]
  [[ "$output" == *"check ran args=[]"* ]]
  [[ "$output" == *"Verified: local-check passed on repo@${short_sha}"* ]]
  [[ "$output" == *"$sha"* ]]

  # Wrapped in heavy-lock.sh with NODE_OPTIONS memory cap
  grep -q '^HEAVY_LOCK_CALLED=1$' "$STUB_LOG"
  grep -q 'NODE_OPTIONS=.*--max-old-space-size=1536' "$STUB_LOG"

  # Receipt written under $(git rev-parse --git-path t3-worker)/steps.jsonl
  receipt="$(git -C "$WORK/repo" rev-parse --path-format=absolute --git-path t3-worker)/steps.jsonl"
  [ -f "$receipt" ]
  python3 - "$receipt" "$sha" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    lines = [json.loads(line) for line in f if line.strip()]
assert len(lines) == 1, lines
rec = lines[0]
assert rec["step"] == "local-check", rec
assert rec["sha"] == sys.argv[2], rec
assert rec["exit"] == 0, rec
assert rec["host"] == "hstb", rec
assert rec["at"], rec
PY
}

@test "local-check.sh propagates non-zero exit status, prints no Verified: line, and records exit code in receipt" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  cat >"$WORK/repo/scripts/check.sh" <<'CHK'
#!/usr/bin/env bash
echo "boom" >&2
exit 137
CHK
  chmod +x "$WORK/repo/scripts/check.sh"

  run bash "$SCRIPT" --repo "$WORK/repo"
  [ "$status" -eq 137 ]
  [[ "$output" != *"Verified:"* ]]

  receipt="$(git -C "$WORK/repo" rev-parse --path-format=absolute --git-path t3-worker)/steps.jsonl"
  [ -f "$receipt" ]
  grep -q '"exit": 137\|"exit":137' "$receipt"
}

@test "local-check.sh passes explicit file arguments to scripts/check.sh" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  cat >"$WORK/repo/scripts/check.sh" <<'CHK'
#!/usr/bin/env bash
echo "files=[$*]"
CHK
  chmod +x "$WORK/repo/scripts/check.sh"

  run bash "$SCRIPT" --repo "$WORK/repo" tests/a.bats tests/b.bats
  [ "$status" -eq 0 ]
  [[ "$output" == *"files=[tests/a.bats tests/b.bats]"* ]]
  [[ "$output" == *"Verified: local-check passed"* ]]
}

@test "local-check.sh supports -- <command> for custom commands wrapped in heavy-lock.sh" {
  make_repo "$WORK/repo"

  run bash "$SCRIPT" --repo "$WORK/repo" -- bash -c 'echo "custom ok"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"custom ok"* ]]
  [[ "$output" == *"Verified: local-check passed"* ]]
  grep -q '^HEAVY_LOCK_CALLED=1$' "$STUB_LOG"
}

@test "local-check.sh preserves an existing --max-old-space-size in NODE_OPTIONS" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho ok\n' >"$WORK/repo/scripts/check.sh"
  chmod +x "$WORK/repo/scripts/check.sh"

  NODE_OPTIONS="--max-old-space-size=1024" run bash "$SCRIPT" --repo "$WORK/repo"
  [ "$status" -eq 0 ]
  grep -q '^NODE_OPTIONS=--max-old-space-size=1024$' "$STUB_LOG"
}

@test "local-check.sh falls back to scripts/ci.sh when scripts/check.sh is absent" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "ci.sh ran"\n' >"$WORK/repo/scripts/ci.sh"
  chmod +x "$WORK/repo/scripts/ci.sh"

  run bash "$SCRIPT" --repo "$WORK/repo"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ci.sh ran"* ]]
  [[ "$output" == *"Verified: local-check passed"* ]]
}

@test "local-check.sh fails with exit 1 when no gate script exists and no -- command is given" {
  make_repo "$WORK/repo"

  run bash "$SCRIPT" --repo "$WORK/repo"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no gate script"* ]]
}

@test "on exhosta, local-check.sh applies scripts/ci-bats-scope.sh when no files are passed" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts" "$WORK/repo/tests"
  cat >"$WORK/repo/scripts/check.sh" <<'CHK'
#!/usr/bin/env bash
echo "check_args=[$*]"
CHK
  cat >"$WORK/repo/scripts/ci-bats-scope.sh" <<'SCOPE'
#!/usr/bin/env bash
cat >/dev/null
printf 'tests/one.bats\ntests/two.bats\n'
SCOPE
  chmod +x "$WORK/repo/scripts/check.sh" "$WORK/repo/scripts/ci-bats-scope.sh"
  echo "change" >>"$WORK/repo/README.md"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo"
  [ "$status" -eq 0 ]
  [[ "$output" == *"check_args=[tests/one.bats tests/two.bats]"* ]]
  [[ "$output" == *"Verified: local-check passed"* ]]
}

@test "on exhosta, local-check.sh refuses when ci-bats-scope.sh returns all" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "SHOULD_NOT_RUN"\n' >"$WORK/repo/scripts/check.sh"
  printf '#!/usr/bin/env bash\ncat >/dev/null\necho all\n' >"$WORK/repo/scripts/ci-bats-scope.sh"
  chmod +x "$WORK/repo/scripts/check.sh" "$WORK/repo/scripts/ci-bats-scope.sh"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SHOULD_NOT_RUN"* ]]
  [[ "$output" == *"whole suite"* ]]
}

@test "on exhosta, local-check.sh refuses when ci-bats-scope.sh returns more files than LOCAL_CHECK_EXHOSTA_MAX_FILES" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "SHOULD_NOT_RUN"\n' >"$WORK/repo/scripts/check.sh"
  cat >"$WORK/repo/scripts/ci-bats-scope.sh" <<'SCOPE'
#!/usr/bin/env bash
cat >/dev/null
printf 'tests/1.bats\ntests/2.bats\ntests/3.bats\n'
SCOPE
  chmod +x "$WORK/repo/scripts/check.sh" "$WORK/repo/scripts/ci-bats-scope.sh"

  LOCAL_CHECK_EXHOSTA_MAX_FILES=2 run bash "$SCRIPT" --host exhosta --repo "$WORK/repo"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SHOULD_NOT_RUN"* ]]
  [[ "$output" == *"exceeds"* ]]
}

@test "on exhosta, local-check.sh does not run whole check.sh when ci-bats-scope.sh returns empty" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "WHOLE_SUITE_RAN"\n' >"$WORK/repo/scripts/check.sh"
  printf '#!/usr/bin/env bash\ncat >/dev/null\n' >"$WORK/repo/scripts/ci-bats-scope.sh"
  chmod +x "$WORK/repo/scripts/check.sh" "$WORK/repo/scripts/ci-bats-scope.sh"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo"
  [ "$status" -eq 0 ]
  [[ "$output" != *"WHOLE_SUITE_RAN"* ]]
  [[ "$output" == *"Verified: local-check passed"* ]]
}

@test "on exhosta, local-check.sh refuses whole-suite check.sh when repo has no ci-bats-scope.sh and no files given" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "WHOLE_SUITE_RAN"\n' >"$WORK/repo/scripts/check.sh"
  chmod +x "$WORK/repo/scripts/check.sh"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo"
  [ "$status" -eq 1 ]
  [[ "$output" != *"WHOLE_SUITE_RAN"* ]]
  [[ "$output" == *"whole suite"* ]]
}

@test "on exhosta, local-check.sh refuses a Node repo with missing node_modules and prints heavy-lock install command" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho "SHOULD_NOT_RUN"\n' >"$WORK/repo/scripts/check.sh"
  chmod +x "$WORK/repo/scripts/check.sh"
  printf '{"name":"x","scripts":{"check":"echo ok"}}\n' >"$WORK/repo/package.json"
  touch "$WORK/repo/pnpm-lock.yaml"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo" tests/a.test.ts
  [ "$status" -eq 1 ]
  [[ "$output" != *"SHOULD_NOT_RUN"* ]]
  [[ "$output" == *"node_modules"* ]]
  [[ "$output" == *"heavy-lock.sh"* ]]
}

@test "on exhosta, local-check.sh refuses a bare install command passed directly or via --" {
  make_repo "$WORK/repo"

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo" -- pnpm install
  [ "$status" -eq 1 ]
  [[ "$output" == *"heavy-lock.sh"* ]]

  run bash "$SCRIPT" --host exhosta --repo "$WORK/repo" pnpm install
  [ "$status" -eq 1 ]
  [[ "$output" == *"heavy-lock.sh"* ]]
}

@test "on exhosta, local-check.sh refuses HEAVY_LOCK_MEMORY_MAX=0 or off" {
  make_repo "$WORK/repo"
  mkdir -p "$WORK/repo/scripts"
  printf '#!/usr/bin/env bash\necho ok\n' >"$WORK/repo/scripts/check.sh"
  chmod +x "$WORK/repo/scripts/check.sh"

  HEAVY_LOCK_MEMORY_MAX=0 run bash "$SCRIPT" --host exhosta --repo "$WORK/repo" tests/a.bats
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEAVY_LOCK_MEMORY_MAX"* ]]

  HEAVY_LOCK_MEMORY_MAX=off run bash "$SCRIPT" --host exhosta --repo "$WORK/repo" tests/a.bats
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEAVY_LOCK_MEMORY_MAX"* ]]
}

@test "the worker addendum calls scripts/worker/local-check.sh and heavy-lock.sh by absolute path from the deploy copy (config#1880)" {
  local addendum="$ROOT/scripts/launch-slot-addendum.md"
  grep -qF '~/repos/agent-loop/scripts/worker/local-check.sh' "$addendum"
  grep -qF '~/repos/agent-loop/scripts/heavy-lock.sh' "$addendum"
  ! grep -qF "(the repo's own copy, else example_conf's)" "$addendum"
}
