#!/usr/bin/env bats
#
# scripts/promo_risky.py (config#2641): a commit touching a migration, an install or deploy script,
# a secrets manifest or secret-loading code, or a systemd unit or timer is risky and waits for
# verification before its flag goes up. Paths come on stdin, one per line; the kinds and globs
# come from scripts/promo-risky-paths.txt, the one list the classifier reads.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  ROOT="$(repo_root)"
  CLASSIFIER="$ROOT/scripts/promo_risky.py"
}

classify() {
  printf '%s\n' "$@" | python3 -I "$CLASSIFIER"
}

@test "a database migration is risky and names its kind" {
  run classify "supabase/migrations/20261222_add_column.sql"
  [ "$status" -eq 0 ]
  [[ "$output" == *"migration"* ]]
  [[ "$output" == *"supabase/migrations/20261222_add_column.sql"* ]]
}

@test "an install script is risky" {
  run classify "scripts/install-hstb.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"installer"* ]]
}

@test "a deploy script at the repo root is risky" {
  run classify "deploy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"installer"* ]]
}

@test "a systemd unit or timer is risky, whatever its directory" {
  run classify "envs/hstb/systemd/loop-wake.service"
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemd"* ]]
  run classify "envs/exhosta/systemd/nightly.timer"
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemd"* ]]
}

@test "a secrets manifest and secret-loading code are risky" {
  run classify "scripts/secrets-manifest.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"secrets"* ]]
  run classify "hooks/load-secrets.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"secrets"* ]]
}

@test "ordinary source, docs and tests are not risky" {
  run classify "src/app.ts" "docs/instructions/deploys.md" "tests/promo_flag_check.bats" "README.md"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "one risky path among safe ones is named alone" {
  run classify "src/app.ts" "supabase/migrations/1.sql"
  [ "$status" -eq 0 ]
  [[ "$output" == *"supabase/migrations/1.sql"* ]]
  [[ "$output" != *"src/app.ts"* ]]
}

@test "the list file has a kind and a glob on every non-comment line" {
  run python3 -I -c '
import sys
lines = [l.strip() for l in open(sys.argv[1]) if l.strip() and not l.lstrip().startswith("#")]
bad = [l for l in lines if len(l.split()) != 2]
print(len(lines)); sys.exit(1 if bad or not lines else 0)
' "$ROOT/scripts/promo-risky-paths.txt"
  [ "$status" -eq 0 ]
}

@test "an empty range prints nothing and exits 1" {
  run bash -c "printf '' | python3 -I '$CLASSIFIER'"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}
