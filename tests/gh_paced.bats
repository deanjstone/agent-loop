#!/usr/bin/env bats
#
# scripts/gh-paced.sh (example_conf#1560): GitHub writes for label edits and sub-issue and
# blocked_by links, paced so a burst stays under the secondary rate limit, with the issue
# `.id` that `sub_issues` and `blocked_by` need resolved by the script. gh is a stub.

bats_require_minimum_version 1.5.0
load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  SCRIPT="$ROOT/scripts/gh-paced.sh"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB/bin"
  export GH_PACED_STATE="$BATS_TEST_TMPDIR/paced.last"
  export GH_PACED_INTERVAL=0
  : >"$STUB/missing-labels"
  # gh: records each call with a millisecond stamp and, for --input -, its stdin.
  cat >"$STUB/bin/gh" <<'SH'
#!/usr/bin/env bash
stamp=$(date +%s%N)
body=""
for arg in "$@"; do
  if [ "$arg" = "--input" ]; then body=$(cat); fi
done
echo "$stamp $* ${body:+BODY=$body}" >>"$STUB/gh-calls.txt"
case "$1 $2" in
  "api repos/acme/widgets/issues/5" | "api repos/acme/widgets/issues/6")
    # a read of an issue's id
    n="${2##*/}"
    echo "9000$n"
    exit 0 ;;
  "api repos/acme/other/issues/8") echo 90008; exit 0 ;;
esac
case "$2" in
  repos/*/labels/*)
    label="${2##*/labels/}"
    label=$(printf '%b' "${label//%/\\x}")
    if grep -qxF "$label" "$STUB/missing-labels"; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
    echo '{"name":"ok"}'
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$STUB/bin/gh"
  export STUB GH_BIN="$STUB/bin/gh"
}

teardown() {
  teardown_fake_home
}

@test "label adds and removes in one issue edit" {
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5 --add wave:w1 --add mode:afk --remove wave:later
  [ "$status" -eq 0 ]
  grep -F 'issue edit 5 -R acme/widgets --add-label wave:w1 --add-label mode:afk --remove-label wave:later' "$STUB/gh-calls.txt"
}

@test "label checks the label exists first and names a missing one, writing nothing" {
  echo "missing-label" >"$STUB/missing-labels"
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5 --add wave:w1 --add missing-label
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"label not found: missing-label in acme/widgets"* ]]
  ! grep -F 'issue edit' "$STUB/gh-calls.txt"
}

@test "label needs at least one --add or --remove" {
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5
  [ "$status" -eq 2 ]
}

@test "sub-issue resolves the child's id and posts it as sub_issue_id" {
  run --separate-stderr bash "$SCRIPT" sub-issue acme/widgets#5 acme/other#8
  [ "$status" -eq 0 ]
  grep -F 'api repos/acme/other/issues/8' "$STUB/gh-calls.txt"
  grep -F 'api -X POST repos/acme/widgets/issues/5/sub_issues --input - BODY={"sub_issue_id":90008}' "$STUB/gh-calls.txt"
}

@test "sub-issue accepts a child in the same repo as repo#N shorthand" {
  run --separate-stderr bash "$SCRIPT" sub-issue acme/widgets#5 6
  [ "$status" -eq 0 ]
  grep -F 'BODY={"sub_issue_id":90006}' "$STUB/gh-calls.txt"
}

@test "blocked-by resolves the blocker's id and posts it as issue_id" {
  run --separate-stderr bash "$SCRIPT" blocked-by acme/widgets#5 acme/other#8
  [ "$status" -eq 0 ]
  grep -F 'api -X POST repos/acme/widgets/issues/5/dependencies/blocked_by --input - BODY={"issue_id":90008}' "$STUB/gh-calls.txt"
}

@test "an id that cannot be resolved stops before any write" {
  run --separate-stderr bash "$SCRIPT" sub-issue acme/widgets#5 acme/other#404
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"cannot read the id of acme/other#404"* ]]
  ! grep -F 'POST' "$STUB/gh-calls.txt"
}

@test "two writes are spaced by the interval" {
  export GH_PACED_INTERVAL=0.5
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5 --add wave:w1
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$SCRIPT" label acme/widgets#6 --add wave:w1
  [ "$status" -eq 0 ]
  first=$(grep -F 'issue edit 5' "$STUB/gh-calls.txt" | cut -d' ' -f1)
  second=$(grep -F 'issue edit 6' "$STUB/gh-calls.txt" | cut -d' ' -f1)
  [ $(((second - first) / 1000000)) -ge 480 ]
}

@test "reads are not paced: a call that stops before its write returns at once" {
  export GH_PACED_INTERVAL=5
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5 --add wave:w1
  [ "$status" -eq 0 ]
  echo "missing-label" >"$STUB/missing-labels"
  start=$(date +%s)
  run --separate-stderr bash "$SCRIPT" label acme/widgets#5 --add missing-label
  [ "$status" -eq 1 ]
  [ "$(($(date +%s) - start))" -lt 3 ]
}

@test "usage errors exit 2" {
  run --separate-stderr bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" nope acme/widgets#5
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" label not-an-issue --add x
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" sub-issue acme/widgets#5
  [ "$status" -eq 2 ]
}
