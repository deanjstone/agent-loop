#!/usr/bin/env bats
#
# scripts/worker/opencode-pr-guard.sh: test output counts only from the PR body or a trusted author's comment.

load test_helper.bash

setup() {
  setup_fake_home
  ROOT="$(repo_root)"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$STUB"
  export STUB
  cat >"$STUB/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") echo '{"additions":3,"deletions":1,"changedFiles":1,"body":"Refs #7"}' ;;
  "issue view") cat "$STUB/issue.json" ;;
esac
SH
  chmod +x "$STUB/gh"
  export GH_BIN="$STUB/gh"
}

teardown() { teardown_fake_home; }

evidence_by() {
  jq -nc --arg login "$1" '{comments: [{body: "14 passed", author: {login: $login}}]}' >"$STUB/issue.json"
}

guard() {
  run bash "$ROOT/scripts/worker/opencode-pr-guard.sh" https://github.com/deanjstone/argus/pull/1 deanjstone/argus#7
}

@test "test output in a trusted author's comment passes" {
  evidence_by deanjstone
  guard
  [ "$status" -eq 0 ]
}

@test "test output only in an untrusted commenter's text is refused" {
  evidence_by mallory
  guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"no test output"* ]]
}
