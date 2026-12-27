load test_helper.bash
bats_require_minimum_version 1.5.0

# scripts/settle-held.sh (example_conf#1699): a close the tick held, with no slot left, leaves the worker's
# thread settled and a resume note on the issue. gh and t3-settle-thread.sh are stubs.

setup() {
  REPO_ROOT="$(repo_root)"
  SCRIPT="$REPO_ROOT/scripts/settle-held.sh"
  setup_fake_home
  STUB="$HOME/stub"
  mkdir -p "$STUB/bin"
  export GH_BIN="$STUB/bin/gh"
  export T3_SETTLE_BIN="$STUB/bin/t3-settle"
  cat >"$GH_BIN" <<SH
#!/usr/bin/env bash
echo "gh \$*" >>"$STUB/order.txt"
echo "\$*" >>"$STUB/gh-calls.txt"
while [ \$# -gt 0 ]; do [ "\$1" = --body-file ] && cp "\$2" "$STUB/body.md"; shift; done
exit "\$(cat "$STUB/gh.rc" 2>/dev/null || echo 0)"
SH
  cat >"$STUB/bin/t3-settle" <<SH
#!/usr/bin/env bash
echo "settle \$*" >>"$STUB/order.txt"
rc=\$(cat "$STUB/settle.rc" 2>/dev/null || echo 0)
[ "\$rc" -eq 0 ] && printf 'settled\t%s\n' "\$1" || echo "t3-settle: boom" >&2
exit "\$rc"
SH
  chmod +x "$GH_BIN" "$STUB/bin/t3-settle"
}

teardown() {
  teardown_fake_home
}

@test "settle-held: comments the resume note on the issue first, then settles the thread, and never closes the issue" {
  run --separate-stderr bash "$SCRIPT" acme-org/example_app_4-discovery#13 thr-13 "the red Test is pre-existing (example_app_4-discovery#15); the tick re-verifies the close once it is green"
  [ "$status" -eq 0 ]
  [[ "$(sed -n 1p "$STUB/order.txt")" == "gh issue comment 13 -R acme-org/example_app_4-discovery --body-file "* ]]
  [ "$(sed -n 2p "$STUB/order.txt")" = "settle thr-13" ]
  grep -qF 'Close held' "$STUB/body.md"
  grep -qF 'the red Test is pre-existing' "$STUB/body.md"
  grep -qF 'thr-13' "$STUB/body.md"
  ! grep -q 'issue close' "$STUB/gh-calls.txt"
  [[ "$output" == *"settled"* ]]
}

@test "settle-held: a failed comment settles nothing and fails" {
  echo 1 >"$STUB/gh.rc"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 thr-7 "why"
  [ "$status" -eq 1 ]
  ! grep -q '^settle' "$STUB/order.txt"
  [[ "$stderr" == *"settle-held: FAILED comment"* ]]
}

@test "settle-held: a failed settle exits 3 with the note already on the issue" {
  echo 2 >"$STUB/settle.rc"
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 thr-7 "why"
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"settle-held: FAILED settle"* ]]
}

@test "settle-held: needs an owner/repo#N, a thread id and a note" {
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 thr-7
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" widgets#7 thr-7 "why"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$SCRIPT" acme/widgets#7 thr-7 "   "
  [ "$status" -eq 2 ]
}
